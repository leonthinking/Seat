import Darwin
import XCTest
@testable import SeatPlayback

final class SubtitleAudioExtractorTests: XCTestCase {
    private var movie: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/two-audio-tracks.mkv")
    }

    func testSeekAndTrackSelectionProduceBoundedRawMonoPCM() async throws {
        // The synthetic two-track fixture starts silent. Each subsequent second
        // starts with an 80 ms burst at 480 Hz on aid 1 and 960 Hz on aid 2.
        let silence = try await SubtitleAudioExtractor.samples(from: movie, audioTrackID: 1, start: 0, duration: 0.5)
        XCTAssertEqual(silence.count, 16_000, accuracy: 32)
        XCTAssertFalse(silence.contains { $0 != 0 }, "The first half-second must contain only raw silence, no WAVE header")
        async let a = SubtitleAudioExtractor.samples(from: movie, audioTrackID: 1, start: 1.8, duration: 0.5)
        async let b = SubtitleAudioExtractor.samples(from: movie, audioTrackID: 2, start: 1.8, duration: 0.5)
        let (first, second) = try await (a, b)
        for (data, frequency) in [(first, 480.0), (second, 960.0)] {
            XCTAssertEqual(data.count, 16_000, accuracy: 32)
            XCTAssertLessThanOrEqual(data.count, 16_000)
            let pcm = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            let start = try XCTUnwrap(pcm.firstIndex { abs(Int($0)) > 100 })
            XCTAssertEqual(Double(start) / 16_000, 0.2, accuracy: 0.01)
            let tone = pcm.dropFirst(start).prefix(960)
            let crossings = zip(tone, tone.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
            XCTAssertEqual(Double(crossings) / 0.06, frequency, accuracy: 20)
        }
    }

    // Test-only fixtures. The extractor itself never starts a subprocess.
    private func makeMovie(_ format: String, arguments: [String]) throws -> URL {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(format)
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        generator.arguments = ["ffmpeg", "-v", "error"] + arguments + [file.path]
        try generator.run()
        generator.waitUntilExit()
        guard generator.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: file)
            throw LocalPlaybackError.unavailable
        }
        return file
    }

    func testDelayedAudioTrackStaysOnTheVideoTimeline() async throws {
        let file = try makeMovie("mkv", arguments: [
            "-f", "lavfi", "-i", "color=size=160x90:rate=6",
            "-itsoffset", "2", "-f", "lavfi", "-i", "sine=frequency=625:sample_rate=48000",
            "-c:v", "libx264", "-c:a", "flac", "-ac", "2", "-t", "5"
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        for start in [0.0, 1.8] {
            let data = try await SubtitleAudioExtractor.samples(from: file, audioTrackID: 1, start: start, duration: 3)
            let pcm = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            let first = try XCTUnwrap(pcm.firstIndex { abs(Int($0)) > 100 })
            XCTAssertEqual(start + Double(first) / 16_000, 2, accuracy: 0.01)
        }
        let intro = try await SubtitleAudioExtractor.samples(from: file, audioTrackID: 1, start: 0, duration: 1)
        XCTAssertFalse(intro.contains { $0 != 0 }, "Do not pull later speech into a silent opening")
    }

    func testShortTransportStreamWindowsWithoutAKeyframeStillProduceAudio() async throws {
        // A paused video seek can hit EOF without releasing its audio when
        // there is no video keyframe inside the requested time interval.
        let file = try makeMovie("ts", arguments: [
            "-f", "lavfi", "-i", "color=size=160x90:rate=24",
            "-f", "lavfi", "-i", "sine=frequency=625:sample_rate=44100",
            "-c:v", "libx264", "-g", "120", "-c:a", "aac", "-ac", "2", "-t", "43"
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        for (start, length) in [(1.8, 3.0), (41, 2), (42, 1)] {
            let data = try await SubtitleAudioExtractor.samples(from: file, audioTrackID: 1, start: start, duration: length)
            XCTAssertEqual(data.count, Int(length * 32_000), accuracy: 64)
            XCTAssertTrue(data.contains { $0 != 0 })
        }
        do {
            _ = try await SubtitleAudioExtractor.samples(from: file, audioTrackID: 2, start: 1.8, duration: 3)
            XCTFail("Video and a different audio track must not satisfy a missing audio input")
        } catch { XCTAssertTrue(error is LocalPlaybackError) }
    }

    func testLongClipDrainsPipeAndTailIsNeverPadded() async throws {
        let clip = try await SubtitleAudioExtractor.samples(from: movie, audioTrackID: 1, start: 0, duration: 30)
        XCTAssertEqual(clip.count, 12 * 32_000, accuracy: 1_024)
        let tail = try await SubtitleAudioExtractor.samples(from: movie, audioTrackID: 2, start: 11.65, duration: 3)
        XCTAssertEqual(tail.count, 11_200, accuracy: 64)
        let boundary = try await SubtitleAudioExtractor.samples(from: movie, audioTrackID: 1, start: 1, duration: 11)
        XCTAssertEqual(boundary.count, 11 * 32_000, accuracy: 32)
        let pastEnd = try await SubtitleAudioExtractor.samples(from: movie, audioTrackID: 1, start: 15, duration: 1)
        XCTAssertTrue(pastEnd.isEmpty)
    }

    func testOnlyLocalRegularFilesAndOpaqueOriginalFileRelayAreAllowed() throws {
        let route = "127.0.0.1:54321/" + String(repeating: "a", count: 64) + "/" + UUID().uuidString.lowercased()
        try SubtitleAudioExtractor.validate(movie)
        try SubtitleAudioExtractor.validate(URL(string: "http://\(route).bin")!)
        for raw in ["https://\(route).bin", "http://user@\(route).bin", "http://\(route).bin?token=private",
                    "http://\(route).bin#name", "http://\(route).m3u8", "http://127.0.0.1:54321/video.bin",
                    "http://\(route.replacingOccurrences(of: "127.0.0.1", with: "127.0.0.2")).bin",
                    "http://\(route.replacingOccurrences(of: "54321", with: "65536")).bin",
                    "file:///dev/zero", "file://remote/path", "file:///tmp/", "ytdl://video"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try SubtitleAudioExtractor.validate(url)) {
                XCTAssertEqual($0 as? LocalPlaybackError, .invalidURL)
            }
        }
    }

    func testInvalidClipBoundariesAndMissingTracksDoNotReturnOtherAudio() async throws {
        for (start, duration) in [(Double.nan, 1.0), (Double.infinity, 1), (-1, 1), (0, 0), (0, -1), (1, 30.01), (0, .nan)] {
            do {
                _ = try await SubtitleAudioExtractor.samples(from: movie, audioTrackID: 1, start: start, duration: duration)
                XCTFail("Invalid interval accepted")
            } catch { XCTAssertEqual(error as? LocalPlaybackError, .invalidTime) }
        }
        for track in [-1, 0, 3, Int.max] {
            do {
                _ = try await SubtitleAudioExtractor.samples(from: movie, audioTrackID: track, start: 0, duration: 1)
                XCTFail("Missing track unexpectedly decoded")
            } catch { XCTAssertEqual(error as? LocalPlaybackError, .invalidTrack) }
        }
    }

    func testDisguisedReferenceAndInvalidMediaCannotSupplyOtherAudio() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("bin")
        defer { try? FileManager.default.removeItem(at: file) }
        for contents in ["not a movie", "#EXTM3U\n#EXTINF:12,Fixture\n\(movie.absoluteString)\n"] {
            try contents.write(to: file, atomically: true, encoding: .utf8)
            do {
                _ = try await SubtitleAudioExtractor.samples(from: file, audioTrackID: 1, start: 0, duration: 2)
                XCTFail("A reference-only input must not yield audio")
            } catch { XCTAssertTrue(error is LocalPlaybackError) }
        }
    }

    private func makeRelay() throws -> (Int32, URL) {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        guard server >= 0 else { throw LocalPlaybackError.unavailable }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(address.sin_len)
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(server, $0, length) == 0 && listen(server, 2) == 0 && getsockname(server, $0, &length) == 0
            }
        }
        guard ready else { close(server); throw LocalPlaybackError.unavailable }
        let route = String(repeating: "a", count: 64) + "/" + UUID().uuidString.lowercased()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(address.sin_port.bigEndian)/\(route).bin"))
        return (server, url)
    }

    func testLateMKVSeekUsesVideoCuesWithoutReadingTheEntirePrefix() async throws {
        // AAC priming precedes the first video frame. The file has video-only
        // cues, one-second GOPs and a nonzero timeline origin. Only its final
        // 7.5 seconds contain a tone, so a wrong timestamp cannot pass silently.
        let file = try makeMovie("mkv", arguments: [
            "-f", "lavfi", "-i", "color=size=160x90:rate=6",
            "-f", "lavfi", "-i", "sine=frequency=625:sample_rate=44100",
            "-af", "volume=enable='lt(t,52.5)':volume=0", "-c:a", "aac", "-ac", "2",
            "-c:v", "libx264", "-g", "6", "-preset", "ultrafast", "-b:v", "1024k",
            "-minrate", "1024k", "-maxrate", "1024k", "-bufsize", "1024k", "-x264-params",
            "nal-hrd=cbr", "-output_ts_offset", "5", "-t", "60"
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        let media = try Data(contentsOf: file)
        let (server, url) = try makeRelay()
        defer { close(server) }
        let responder = Task {
            // A seek can open the new connection before closing the old one.
            await withTaskGroup(of: (Int, Int).self) { group in
                var request = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
                while !Task.isCancelled {
                    if poll(&request, 1, 0) > 0 {
                        let client = accept(server, nil, nil)
                        if client >= 0 { group.addTask { await Self.serveRange(media, client: client) } }
                    }
                    try? await Task.sleep(for: .milliseconds(1))
                }
                var offsets = [Int](), total = 0
                for await (offset, count) in group {
                    offsets.append(offset)
                    total += count
                }
                return (offsets, total)
            }
        }
        let result = await Task {
            try await SubtitleAudioExtractor.samples(from: url, audioTrackID: 1, start: 52, duration: 2)
        }.result
        responder.cancel()
        let (offsets, total) = await responder.value
        let clip = try result.get()
        XCTAssertEqual(clip.count, 64_000, accuracy: 64)
        let pcm = clip.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let first = try XCTUnwrap(pcm.firstIndex { abs(Int($0)) > 100 })
        XCTAssertEqual(Double(first) / 16_000, 0.5, accuracy: 0.04)
        XCTAssertTrue(offsets.contains { (media.count * 7 / 10 ... media.count * 9 / 10).contains($0) },
                      "No Range seek near the desired keyframe. Requested offsets \(offsets)")
        XCTAssertLessThan(total, media.count / 2, "Late extraction re-read the movie prefix")
    }

    private static func serveRange(_ media: Data, client: Int32) async -> (Int, Int) {
        defer { close(client) }
        var noPipe: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout.size(ofValue: noPipe)))
        guard fcntl(client, F_SETFL, O_NONBLOCK) == 0 else { return (0, 0) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var request = ""
        while !request.contains("\r\n\r\n") && request.utf8.count < 8192 && !Task.isCancelled {
            let count = read(client, &buffer, buffer.count)
            if count > 0 { request += String(decoding: buffer.prefix(count), as: UTF8.self) }
            else if count < 0 && errno == EAGAIN { try? await Task.sleep(for: .milliseconds(1)) }
            else { return (0, 0) }
        }
        let range = request.lowercased().firstMatch(of: #/range: bytes=([0-9]+)-/#)
        let offset = range.flatMap { Int($0.1) } ?? 0
        guard media.indices.contains(offset) else { return (offset, 0) }
        let status = range == nil ? "200 OK" : "206 Partial Content"
        var header = "HTTP/1.1 \(status)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n"
        if range != nil { header += "Content-Range: bytes \(offset)-\(media.count - 1)/\(media.count)\r\n" }
        header += "Content-Length: \(media.count - offset)\r\n\r\n"
        var response = Data(header.utf8)
        response.append(media[offset...])
        var sent = 0
        while sent < response.count && !Task.isCancelled {
            let count = response.withUnsafeBytes {
                send(client, $0.baseAddress!.advanced(by: sent), min($0.count - sent, 65_536), 0)
            }
            if count > 0 { sent += count }
            else if count == 0 || errno != EAGAIN { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return (offset, sent)
    }

    func testLoopbackRelayDecodesAndCancellationInterruptsAStalledRead() async throws {
        let (server, url) = try makeRelay()
        defer { close(server) }
        for stall in [false, true] {
            let task = Task { try await SubtitleAudioExtractor.samples(from: url, audioTrackID: 2, start: 1.8, duration: 0.5) }
            defer { task.cancel() }
            try await waitForData(server)
            let client = accept(server, nil, nil)
            guard client >= 0 else { return XCTFail("The decoding request was not accepted") }
            defer { close(client) }
            try await waitForData(client)
            var header = [UInt8](repeating: 0, count: 4096)
            guard read(client, &header, header.count) > 0 else { return XCTFail("Empty request") }
            if stall {
                let cancelled = ContinuousClock.now
                task.cancel()
                do { _ = try await task.value; XCTFail("Cancelled decode returned samples") }
                catch { XCTAssertTrue(error is CancellationError) }
                XCTAssertLessThan(cancelled.duration(to: .now), .seconds(2))
            } else {
                var noPipe: Int32 = 1
                _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout.size(ofValue: noPipe)))
                let media = try Data(contentsOf: movie)
                var response = Data("HTTP/1.1 200 OK\r\nContent-Length: \(media.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(media)
                let count = response.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
                XCTAssertEqual(count, response.count)
                shutdown(client, SHUT_WR)
                let data = try await task.value
                XCTAssertEqual(data.count, 16_000, accuracy: 64)
                let pcm = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                let start = try XCTUnwrap(pcm.firstIndex { abs(Int($0)) > 100 })
                XCTAssertEqual(Double(start) / 16_000, 0.2, accuracy: 0.01)
            }
        }
    }

    private func waitForData(_ fd: Int32) async throws {
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let deadline = ContinuousClock.now + .seconds(4)
        while poll(&poller, 1, 0) <= 0 {
            guard ContinuousClock.now < deadline else { throw LocalPlaybackError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard poller.revents & Int16(POLLIN) != 0 else { throw LocalPlaybackError.unavailable }
    }
}
