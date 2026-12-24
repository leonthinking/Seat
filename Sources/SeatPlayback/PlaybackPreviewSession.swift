import CMPV
import CoreGraphics
import Foundation

public struct PlaybackPreviewFrame: Sendable {
    public let image: CGImage
    public let seconds: Double
    let selectedAudioTrack: String?
    let audioOutput: String?
}

/// One paused decoder per source. Creation, polling, rendering and teardown all
/// happen on the same private queue, never on the player's or AppKit's thread.
public final class PlaybackPreviewSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Seat.PlaybackPreview", qos: .utility)
    private let worker: PlaybackPreviewWorker

    public init(url: URL) throws {
        guard seat_mpv_available() != 0 else { throw LocalPlaybackError.unavailable }
        try SubtitleAudioExtractor.validate(url)
        worker = PlaybackPreviewWorker(url: url)
    }

    public func frame(at seconds: Double) async throws -> PlaybackPreviewFrame {
        try Task.checkCancellation()
        guard seconds.isFinite, (0 ..< 1_000_000_000).contains(seconds) else { throw LocalPlaybackError.invalidTime }
        let cancellation = PlaybackPreviewCancellation()
        let frame = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [worker] in
                    continuation.resume(with: Result { try worker.frame(at: seconds, cancellation: cancellation) })
                }
            }
        } onCancel: { cancellation.cancel() }
        try Task.checkCancellation()
        return frame
    }

    /// Let the UI keep its small image cache without keeping a video decoder
    /// allocated while the timeline is idle.
    public func releaseDecoder() {
        queue.async { [worker] in worker.close() }
    }

    deinit { releaseDecoder() }
}

private final class PlaybackPreviewCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
}

private final class PlaybackPreviewWorker: @unchecked Sendable {
    private let url: URL
    private var input: PlaybackPreviewInput?
    private var handle: OpaquePointer?
    private var exhaustedTarget: Double?
    private var hasCompletedSeek = false
    private var useLavf = false
    private static let width = Int(SEAT_MPV_PREVIEW_WIDTH)
    private static let height = Int(SEAT_MPV_PREVIEW_HEIGHT)

    init(url: URL) { self.url = url }

    func close() {
        input?.cancel()
        if let handle { seat_mpv_destroy(handle) }
        handle = nil
        input = nil
    }

    func frame(at seconds: Double, cancellation: PlaybackPreviewCancellation) throws -> PlaybackPreviewFrame {
        try cancellation.check()
        guard seconds != exhaustedTarget else { throw LocalPlaybackError.noVideoFrame }
        do {
            if let handle {
                input?.beginFrame()
                try check(seat_mpv_command(handle, "seek", String(seconds), "absolute+exact", nil))
            } else {
                try open(at: seconds)
            }
            guard let handle else { throw LocalPlaybackError.unavailable }
            let result = try capture(handle, at: seconds, cancellation: cancellation)
            if seconds > 0 { hasCompletedSeek = true }
            exhaustedTarget = nil
            return result
        } catch {
            if input?.exhaustedBudget == true {
                exhaustedTarget = seconds
                // The native Matroska demuxer can discard a sparse index and
                // scan the entire prefix. If no seek has ever completed, try
                // libavformat on the next distinct request only. Never replay
                // this failed request or spend its byte allowance twice.
                // Once libavformat has successfully used that index, a later
                // expensive GOP must not switch back to the known-bad reader.
                if !hasCompletedSeek { useLavf = true }
            }
            // A cancelled seek can still deliver a restart event. Discard that
            // engine before the next request, including its live network read.
            close()
            try cancellation.check()
            throw error
        }
    }

    private func open(at seconds: Double) throws {
        let source = try PlaybackPreviewInput(url: url)
        input = source
        source.beginFrame()
        var error: Int32 = 0
        guard let handle = seat_mpv_create(&error) else { throw LocalPlaybackError.unavailable }
        self.handle = handle
        var options = [
            ("config", "no"), ("load-scripts", "no"), ("ytdl", "no"),
            ("autoload-files", "no"), ("sub-auto", "no"), ("audio-file-auto", "no"),
            ("access-references", "no"), ("load-unsafe-playlists", "no"),
            ("demuxer-lavf-o", "protocol_whitelist=[none]"),
            ("terminal", "no"), ("msg-level", "all=no"), ("input-default-bindings", "no"),
            ("input-media-keys", "no"), ("input-vo-keyboard", "no"), ("osc", "no"), ("osd-level", "0"),
            ("vo", "libmpv"), ("aid", "no"), ("sid", "no"), ("audio-display", "no"),
            ("ao", "null"), ("mute", "yes"), ("pause", "yes"), ("idle", "yes"), ("keep-open", "yes"),
            ("vd-lavc-threads", "1"), ("hwdec", "videotoolbox-copy"), ("hwdec-software-fallback", "yes"),
            ("cache", "no"), ("demuxer-thread", "no"), ("demuxer-readahead-secs", "0"),
            ("demuxer-max-bytes", "1MiB"), ("demuxer-max-back-bytes", "0"),
            ("hr-seek", "yes")
        ]
        // An explicit seek to zero can trigger a full index reconstruction.
        if seconds > 0 { options.append(("start", String(seconds))) }
        if useLavf { options.append(("demuxer", "lavf")) }
        for (key, value) in options { try check(seat_mpv_option(handle, key, value)) }
        try check(seat_mpv_initialize(handle))
        try check(seat_mpv_preview_create(handle, source.stream))
        try check(seat_mpv_command(handle, "loadfile", "seatpreview://source", "replace", nil))
    }

    private func check(_ status: Int32) throws {
        if status < 0 { throw LocalPlaybackError.decodingFailed(status) }
    }

    private func capture(_ handle: OpaquePointer, at seconds: Double,
                         cancellation: PlaybackPreviewCancellation) throws -> PlaybackPreviewFrame {
        let deadline = ContinuousClock.now + .seconds(3)
        var restarted = false
        var pixels = Data(count: Self.width * Self.height * 4)
        while true {
            try cancellation.check()
            guard ContinuousClock.now < deadline else { throw LocalPlaybackError.timeout }
            try input?.checkRead()
            let event = seat_mpv_poll(handle)
            switch event.kind {
            case 2, 3, 4, 6: throw LocalPlaybackError.decodingFailed(event.error)
            case 5: restarted = true
            case 0: break
            default: continue
            }
            var position = 0.0, width = 0.0
            let ready = restarted && seat_mpv_double(handle, "time-pos", &position) >= 0
                && abs(position - seconds) <= 0.5 && seat_mpv_double(handle, "video-params/w", &width) >= 0 && width > 0
            if seat_mpv_render_update(handle) != 0 || ready {
                try pixels.withUnsafeMutableBytes { try check(seat_mpv_preview_render(handle, $0.baseAddress, $0.count)) }
            }
            if ready {
                guard let provider = CGDataProvider(data: pixels as CFData),
                      let image = CGImage(width: Self.width, height: Self.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                          bytesPerRow: Self.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                else { throw LocalPlaybackError.noVideoFrame }
                let frame = PlaybackPreviewFrame(image: image, seconds: position,
                                                 selectedAudioTrack: string(handle, "aid"), audioOutput: string(handle, "current-ao"))
                // An I/O failure can look like EOF with time-pos set to the
                // requested target even though the rendered pixels are stale.
                try cancellation.check()
                try input?.checkRead()
                return frame
            }
            Thread.sleep(forTimeInterval: 0.004)
        }
    }

    private func string(_ handle: OpaquePointer, _ name: String) -> String? {
        guard let value = seat_mpv_string(handle, name) else { return nil }
        defer { seat_mpv_free_string(value) }
        return String(cString: value)
    }
}
