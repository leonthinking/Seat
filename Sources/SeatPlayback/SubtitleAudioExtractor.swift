import CMPV
import Darwin
import Foundation

/// A short, independent decode of the selected original audio track. It never
/// changes the playing handle's volume, speed, position or output device.
public enum SubtitleAudioExtractor {
    public static let sampleRate = 16_000

    /// Signed little-endian 16-bit mono PCM, without a header. The last segment
    /// can be shorter than requested, including empty at the end of the file.
    public static func samples(from url: URL, audioTrackID: Int, start: Double, duration: Double) async throws -> Data {
        try Task.checkCancellation()
        guard (1...8190).contains(audioTrackID) else { throw LocalPlaybackError.invalidTrack }
        guard start.isFinite, start >= 0, start < 1_000_000_000,
              duration.isFinite, (1 / Double(sampleRate)...30).contains(duration) else {
            throw LocalPlaybackError.invalidTime
        }
        try validate(url)
        guard seat_mpv_available() != 0 else { throw LocalPlaybackError.unavailable }
        let byteLimit = Int(duration * Double(sampleRate)) * MemoryLayout<Int16>.size
        let data = try await capturePCM(limit: byteLimit) { path in
            try await decode(url: url, audioTrackID: audioTrackID, start: start, duration: duration, path: path)
        }
        try Task.checkCancellation()
        return data
    }

    // Only accept the original-file route minted by PlaybackRelayServer.map.
    // Never forward an upstream server URL, credentials, or a manifest to mpv.
    static func validate(_ url: URL) throws {
        if url.isFileURL {
            var info = stat()
            guard (url.host ?? "").isEmpty, url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil, url.path.hasPrefix("/"),
                  !url.path.utf8.contains(0), lstat(url.path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { throw LocalPlaybackError.invalidURL }
        } else {
            guard let port = url.port, (1...65535).contains(port),
                  url.absoluteString.wholeMatch(of: #/http:\/\/127\.0\.0\.1:[0-9]{1,5}\/[0-9a-f]{64}\/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\.bin/#) != nil
            else { throw LocalPlaybackError.invalidURL }
        }
    }

    private static func decode(url: URL, audioTrackID: Int, start: Double, duration: Double, path: String) async throws {
        var error: Int32 = 0
        guard let handle = seat_mpv_create(&error) else { throw LocalPlaybackError.unavailable }
        defer { seat_mpv_destroy(handle) }
        // HTTP 200 may ignore a Range seek. Trim by source time, then insert
        // silence for any delayed first packet or gaps within this window.
        // first_pts=0 is relative to the segment, independent of input rate.
        let filter = "atrim=start=\(start):end=\(start + duration),asetpts=PTS-\(start)/TB,"
            + "aresample=\(sampleRate):async=1:first_pts=0,asetpts=PTS+\(start)/TB"
        // Many MKVs only index the video. An audio-only seek can follow the
        // initial AAC packet's cue and scan from byte zero for every segment.
        // Keep the indexed video stream selected for seeks but only decode
        // keyframes on one thread, with no display or playback clock. Require
        // the named audio pad so video alone cannot mask a missing audio track.
        let seeking = start > 0
        let options = [
            ("config", "no"), ("load-scripts", "no"), ("ytdl", "no"),
            ("autoload-files", "no"), ("sub-auto", "no"), ("audio-file-auto", "no"),
            ("access-references", "no"), ("load-unsafe-playlists", "no"),
            ("demuxer-lavf-o", "protocol_whitelist=[none]"),
            ("terminal", "no"), ("msg-level", "all=no"), ("input-default-bindings", "no"),
            ("input-media-keys", "no"), ("input-vo-keyboard", "no"), ("osc", "no"),
            ("vid", seeking ? "auto" : "no"), ("vo", "null"), ("sid", "no"), ("audio-display", "no"),
            ("untimed", "yes"), ("initial-audio-sync", "no"),
            ("vd-lavc-skipframe", "nonkey"), ("vd-lavc-threads", "1"),
            ("aid", seeking ? "no" : String(audioTrackID)), ("ao", "pcm"), ("ao-pcm-file", path),
            ("ao-pcm-waveheader", "no"), ("audio-format", "s16"), ("audio-channels", "mono"),
            ("audio-samplerate", String(sampleRate)),
            // Start demuxing just before the requested time. Some containers
            // otherwise drop the first packet crossing a segment boundary.
            ("hr-seek", "yes"), ("hr-seek-demuxer-offset", "0.5"),
            ("start", String(start)), ("length", String(duration)), ("idle", "yes"),
            seeking ? ("lavfi-complex", "[aid\(audioTrackID)]\(filter)[ao]") : ("af", "lavfi=[\(filter)]"),
            ("network-timeout", "10"), ("cache", "no"), ("demuxer-max-bytes", "4MiB"),
            ("demuxer-max-back-bytes", "0")
        ]
        for (name, value) in options {
            guard seat_mpv_option(handle, name, value) >= 0 else { throw LocalPlaybackError.unavailable }
        }
        guard seat_mpv_initialize(handle) >= 0 else { throw LocalPlaybackError.unavailable }
        try Task.checkCancellation()
        let location = url.isFileURL ? url.path : url.absoluteString
        guard seat_mpv_command(handle, "loadfile", location, "replace", nil) >= 0 else {
            throw LocalPlaybackError.unavailable
        }
        let deadline = ContinuousClock.now + .seconds(30)
        var started = false
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw LocalPlaybackError.timeout }
            let event = seat_mpv_poll(handle)
            switch event.kind {
            case 0: try await Task.sleep(for: .milliseconds(10))
            case 2: return // END_FILE, normal EOF or requested length
            case 5: started = true // PLAYBACK_RESTART
            case 3 where event.error == -16:
                // mpv also reports MPV_ERROR_NOTHING_TO_PLAY when a valid
                // selected track has no packets within this time interval.
                if started { return }
                throw LocalPlaybackError.invalidTrack
            case 3, 4, 6: throw LocalPlaybackError.decodingFailed(event.error)
            default: break
            }
        }
    }

    /// The PCM output driver accepts a path. Use a private FIFO so audio stays
    /// in memory and the bounded reader can drain the decoder through shutdown.
    private static func capturePCM(limit: Int, produce: (String) async throws -> Void) async throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatPCM-" + UUID().uuidString)
        guard mkdir(directory.path, 0o700) == 0 else { throw LocalPlaybackError.unavailable }
        defer { rmdir(directory.path) }
        let path = directory.appendingPathComponent("audio.pcm").path
        guard mkfifo(path, 0o600) == 0 else { throw LocalPlaybackError.unavailable }
        defer { unlink(path) }
        let reader = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard reader >= 0 else { throw LocalPlaybackError.unavailable }
        defer { close(reader) }
        guard fcntl(reader, F_SETFL, 0) == 0 else { throw LocalPlaybackError.unavailable }

        // Hold the write side open before the decoder starts. Its last close
        // signals EOF even if the load fails or is cancelled before opening it.
        let writer = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        guard writer >= 0 else { throw LocalPlaybackError.unavailable }
        async let data = readPCM(reader, limit: limit)
        do {
            defer { close(writer) }
            try await produce(path)
        }
        return try await data
    }

    private static func readPCM(_ reader: Int32, limit: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            // Blocking FIFO reads must not occupy Swift's cooperative executor.
            DispatchQueue.global(qos: .utility).async {
                var data = Data(capacity: limit)
                var buffer = [UInt8](repeating: 0, count: 16_384)
                while true {
                    let count = Darwin.read(reader, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count >= 0 else { return continuation.resume(throwing: LocalPlaybackError.unavailable) }
                    if count == 0 { return continuation.resume(returning: data) }
                    data.append(contentsOf: buffer.prefix(min(count, limit - data.count)))
                }
            }
        }
    }
}
