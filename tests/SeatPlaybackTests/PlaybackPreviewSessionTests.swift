import Darwin
import Network
import XCTest
@testable import SeatPlayback

final class PlaybackPreviewSessionTests: XCTestCase {
    private var movie: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/two-audio-tracks.mkv")
    }

    // A real seekable video, not a row of precomputed thumbnails. No external
    // process is needed to generate the red, green and blue sections.
    private func movieData(sectionSeconds: Int = 2) -> Data {
        var data = Data("YUV4MPEG2 W160 H90 F8:1 Ip A1:1 C420jpeg\n".utf8)
        for (y, u, v): (UInt8, UInt8, UInt8) in [(81, 90, 240), (145, 54, 34), (41, 240, 110)] {
            var frame = Data("FRAME\n".utf8)
            frame.append(Data(repeating: y, count: 160 * 90))
            frame.append(Data(repeating: u, count: 80 * 45))
            frame.append(Data(repeating: v, count: 80 * 45))
            for _ in 0 ..< 8 * sectionSeconds { data.append(frame) }
        }
        return data
    }

    private func assertColor(_ frame: PlaybackPreviewFrame, channel: Int, seconds: Double,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(frame.seconds, seconds, accuracy: 0.13, file: file, line: line)
        let image = frame.image
        XCTAssertEqual(image.width, 288, file: file, line: line)
        XCTAssertEqual(image.height, 162, file: file, line: line)
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        let center = image.bytesPerRow * (image.height / 2) + (image.width / 2) * 4
        for i in 0 ..< 3 {
            XCTAssertEqual(Int(data[center + i]), i == channel ? 255 : 0, accuracy: 15, file: file, line: line)
        }
    }

    func testRealFramesFollowForwardAndBackwardSeeksAndReopenAfterIdle() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".y4m")
        try movieData().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = try PlaybackPreviewSession(url: file)
        for seconds in [0.5, 2.5, 4.5, 1.5, 0, 5.75] {
            let frame = try await session.frame(at: seconds)
            try assertColor(frame, channel: Int(seconds / 2), seconds: seconds)
        }
        session.releaseDecoder()
        let reopened = try await session.frame(at: 3)
        try assertColor(reopened, channel: 1, seconds: 3)
    }

    func testTwoAudioTracksRemainUnselectedWithNoAudioOutput() async throws {
        let session = try PlaybackPreviewSession(url: movie)
        for seconds in [1.0, 9.5, 3.25] {
            let frame = try await session.frame(at: seconds)
            XCTAssertEqual(frame.seconds, seconds, accuracy: 0.15)
            XCTAssertEqual(frame.selectedAudioTrack, "no")
            XCTAssertNil(frame.audioOutput)
        }
    }

    func testRejectsUnsafeAddressesBadTimesAndDisguisedReferences() async throws {
        let route = "http://127.0.0.1:3333/" + String(repeating: "a", count: 64) + "/" + UUID().uuidString.lowercased()
        for raw in ["https://example.com/movie", route + ".m3u8", route + ".bin?api_key=private",
                    "http://127.0.0.1:4444/video", "file:///dev/zero", "file://host/etc/test"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try PlaybackPreviewSession(url: url)) { error in
                XCTAssertEqual(error as? LocalPlaybackError, .invalidURL)
                XCTAssertFalse(error.localizedDescription.contains("private"))
            }
        }
        let session = try PlaybackPreviewSession(url: movie)
        for seconds in [Double.nan, .infinity, -.infinity, -0.01, 1_000_000_000] {
            do { _ = try await session.frame(at: seconds); XCTFail("Invalid target was accepted") }
            catch { XCTAssertEqual(error as? LocalPlaybackError, .invalidTime) }
        }
        let playlist = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
        try "#EXTM3U\n#EXTINF:12,Movie\n\(movie.absoluteString)\n".write(to: playlist, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: playlist) }
        let restricted = try PlaybackPreviewSession(url: playlist)
        do { _ = try await restricted.frame(at: 1); XCTFail("Playlist followed an external reference") }
        catch { XCTAssertTrue(error is LocalPlaybackError) }
    }

    func testLateRelaySeekUsesBoundedRangesAndNeverReadsTheWholePrefix() async throws {
        let data = movieData(sectionSeconds: 20)
        let server = try PlaybackPreviewRelay(.ranges(data))
        defer { server.stop() }
        let session = try PlaybackPreviewSession(url: server.url)
        let frame = try await session.frame(at: 52.5)
        try assertColor(frame, channel: 2, seconds: 52.5)
        let ranges = server.requests
        XCTAssertFalse(ranges.isEmpty)
        XCTAssertEqual(server.previewGETs, ranges.count, "Each bounded loopback GET must identify itself as a preview")
        XCTAssertTrue(ranges.allSatisfy { $0.count <= PlaybackPreviewInput.blockBytes })
        XCTAssertTrue(ranges.contains { $0.lowerBound > data.count * 7 / 10 })
        XCTAssertLessThan(ranges.reduce(0) { $0 + $1.count }, data.count / 2)
        let previous = try await session.frame(at: 21)
        try assertColor(previous, channel: 1, seconds: 21)
    }

    // Test-only encoding, matching the CI-installed ffmpeg used by the audio
    // extractor fixtures. Fixed CBR makes the requested interframes genuinely
    // unreachable within a cold 8 MiB read, even though the picture is simple.
    private func longGOP(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mkv")
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        generator.arguments = [
            "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
            "color=red:size=160x90:rate=24,drawbox=w=iw:h=ih:t=fill:c=lime:enable='gte(t,5)',"
                + "drawbox=w=iw:h=ih:t=fill:c=blue:enable='gte(t,8)',drawbox=w=iw:h=ih:t=fill:c=white:enable='gte(t,10)'",
            "-t", String(seconds), "-c:v", "libx264", "-preset", "ultrafast", "-g", "240",
            "-b:v", "16M", "-minrate", "16M", "-maxrate", "16M", "-bufsize", "16M",
            "-x264-params", "nal-hrd=cbr:scenecut=0", url.path
        ]
        try generator.run()
        generator.waitUntilExit()
        guard generator.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: url)
            throw LocalPlaybackError.unavailable
        }
        return url
    }

    func testLongGOPBudgetFailureNeverReturnsAnEarlierPictureAndNextIndexedSeekRecovers() async throws {
        let file = try longGOP(seconds: 31.5)
        defer { try? FileManager.default.removeItem(at: file) }
        let local = try PlaybackPreviewSession(url: file)
        let blue = try await local.frame(at: 9)
        let green = try await local.frame(at: 7)
        try assertColor(blue, channel: 2, seconds: 9)
        try assertColor(green, channel: 1, seconds: 7)
        local.releaseDecoder()

        let server = try PlaybackPreviewRelay(.ranges(Data(contentsOf: file, options: .alwaysMapped)))
        defer { server.stop() }
        let session = try PlaybackPreviewSession(url: server.url)
        for seconds in [9.0, 7.0] {
            let before = server.requests.count
            let started = ContinuousClock.now
            do {
                _ = try await session.frame(at: seconds)
                XCTFail("An earlier red frame must not be accepted at the requested time")
            } catch { XCTAssertEqual(error as? LocalPlaybackError, .noVideoFrame) }
            XCTAssertLessThan(started.duration(to: .now), .seconds(2.5))
            let ranges = server.requests
            XCTAssertEqual(ranges.dropFirst(before).reduce(0) { $0 + $1.count }, PlaybackPreviewInput.frameBudget)
            do { _ = try await session.frame(at: seconds); XCTFail("A failed position was cached as a picture") }
            catch { XCTAssertEqual(error as? LocalPlaybackError, .noVideoFrame) }
            XCTAssertEqual(server.requests.count, ranges.count, "Do not re-download an exhausted position")
        }
        let before = server.requests.count
        let recovered = try await session.frame(at: 11)
        XCTAssertEqual(recovered.seconds, 11, accuracy: 0.1)
        let image = recovered.image
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        let center = image.bytesPerRow * (image.height / 2) + (image.width / 2) * 4
        XCTAssertTrue(data[center ..< center + 3].allSatisfy { $0 > 225 }, "The new GOP is white")
        XCTAssertTrue(server.requests.dropFirst(before).contains { $0.lowerBound > 18_000_000 })
        XCTAssertEqual(server.previewGETs, server.requests.count)
    }

    func testSparseIndexStartsWithoutScanningAndReusesTheSameSourceBlocks() async throws {
        let file = try longGOP(seconds: 13)
        defer { try? FileManager.default.removeItem(at: file) }
        let server = try PlaybackPreviewRelay(.ranges(Data(contentsOf: file, options: .alwaysMapped)))
        defer { server.stop() }
        let session = try PlaybackPreviewSession(url: server.url)
        let opening = try await session.frame(at: 0)
        try assertColor(opening, channel: 0, seconds: 0)
        XCTAssertLessThan(server.requests.reduce(0) { $0 + $1.count }, 2 * 1024 * 1024)
        // Some mpv versions rebuild indexes with only two cues. Their first
        // seek can hit the cap. The next distinct seek must use the cues.
        do {
            let first = try await session.frame(at: 1)
            try assertColor(first, channel: 0, seconds: 1)
        } catch { XCTAssertEqual(error as? LocalPlaybackError, .noVideoFrame) }
        let prior = server.requests.count
        let second = try await session.frame(at: 2.5)
        try assertColor(second, channel: 0, seconds: 2.5)
        XCTAssertLessThanOrEqual(server.requests.dropFirst(prior).reduce(0) { $0 + $1.count }, PlaybackPreviewInput.frameBudget)
        let warmed = server.requests.count
        let rewind = try await session.frame(at: 1.5)
        try assertColor(rewind, channel: 0, seconds: 1.5)
        XCTAssertEqual(server.requests.count, warmed, "The earlier bytes of this GOP are already in memory")
        // A later long GOP can still exceed the budget after a successful
        // fallback. Never discard the reader that can use the sparse cues.
        do {
            let target = try await session.frame(at: 9)
            try assertColor(target, channel: 2, seconds: 9)
        } catch {
            XCTAssertEqual(error as? LocalPlaybackError, .noVideoFrame)
            let failed = server.requests.count
            do { _ = try await session.frame(at: 9); XCTFail("Repeated an exhausted position") }
            catch { XCTAssertEqual(error as? LocalPlaybackError, .noVideoFrame) }
            XCTAssertEqual(server.requests.count, failed)
        }
        for seconds in [2.0, 3.0] {
            let recovered = try await session.frame(at: seconds)
            try assertColor(recovered, channel: 0, seconds: seconds)
        }
    }

    func testRelayReadBudgetStopsUnindexedSequentialReads() throws {
        let bytes = Data(repeating: 0x41, count: PlaybackPreviewInput.frameBudget * 2)
        let server = try PlaybackPreviewRelay(.ranges(bytes))
        defer { server.stop() }
        let source = try PlaybackPreviewInput(url: server.url)
        defer { source.cancel() }
        let stream = source.stream
        var buffer = [CChar](repeating: 0, count: PlaybackPreviewInput.blockBytes)
        source.beginFrame()
        var read = 0
        for _ in 0 ..< (PlaybackPreviewInput.frameBudget / buffer.count + 1) {
            let count = stream.read(stream.context, &buffer, UInt64(PlaybackPreviewInput.blockBytes))
            if count < 0 { break }
            read += Int(count)
        }
        XCTAssertEqual(read, PlaybackPreviewInput.frameBudget)
        XCTAssertTrue(source.exhaustedBudget)
        XCTAssertThrowsError(try source.checkRead())
        source.beginFrame()
        XCTAssertThrowsError(try source.checkRead(), "A new budget cannot revive a failed stream")
        XCTAssertEqual(stream.read(stream.context, &buffer, 1), -1)
        XCTAssertEqual(server.requests.reduce(0) { $0 + $1.count }, PlaybackPreviewInput.frameBudget)
    }

    func testIgnoredRangeAndRedirectAreRejectedBeforeReadingAnUnboundedBody() async throws {
        let canary = try PlaybackPreviewRelay(.ranges(movieData()))
        defer { canary.stop() }
        for mode in [PlaybackPreviewRelay.Mode.ignoreRange, .redirect(canary.url)] {
            let server = try PlaybackPreviewRelay(mode)
            defer { server.stop() }
            let session = try PlaybackPreviewSession(url: server.url)
            let start = ContinuousClock.now
            do { _ = try await session.frame(at: 3); XCTFail("Untrusted range response supplied a frame") }
            catch { XCTAssertTrue(error is LocalPlaybackError) }
            XCTAssertEqual(server.requests.count, 1)
            XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        }
        XCTAssertTrue(canary.requests.isEmpty)
    }

    func testCancelInterruptsStalledRelayAndDropsTheCancelledDecoder() async throws {
        let server = try PlaybackPreviewRelay(.stallOnce(movieData()))
        defer { server.stop() }
        let session = try PlaybackPreviewSession(url: server.url)
        let task = Task { try await session.frame(at: 1) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(2)
        while server.requests.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(server.requests.count, 1)
        let start = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled decode produced a frame") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(start.duration(to: .now), .seconds(1.5))
        let replacement = try await session.frame(at: 4.25)
        try assertColor(replacement, channel: 2, seconds: 4.25)
    }

    func testStalledRelayTimesOutWithoutAFrame() async throws {
        let server = try PlaybackPreviewRelay(.stallOnce(movieData()))
        defer { server.stop() }
        let session = try PlaybackPreviewSession(url: server.url)
        let start = ContinuousClock.now
        do { _ = try await session.frame(at: 1); XCTFail("A stalled input produced a frame") }
        catch { XCTAssertTrue(error is LocalPlaybackError) }
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertLessThan(start.duration(to: .now), .seconds(5))
    }
}

/// Loopback-only transport fixture. It never resolves or contacts a server.
final class PlaybackPreviewRelay: @unchecked Sendable {
    enum Mode { case ranges(Data), stallOnce(Data), ignoreRange, redirect(URL), interrupt(Data, afterBytes: Int) }
    private let queue = DispatchQueue(label: "Seat.PlaybackPreviewTests")
    private let listener: NWListener
    private let mode: Mode
    private var observed: [ClosedRange<Int>] = []
    private var markedGETs = 0
    var previewGETs: Int { queue.sync { markedGETs } }
    private var clients = [NWConnection]()
    private var tails = [(NWConnection, Data)]()
    private var sent: UInt64 = 0
    var sentMediaBytes: UInt64 { queue.sync { sent } }
    private var resumed = false
    private(set) var url: URL!
    var requests: [ClosedRange<Int>] { queue.sync { observed } }

    init(_ mode: Mode) throws {
        self.mode = mode
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state { case .ready, .failed: ready.signal(); default: break }
        }
        listener.newConnectionHandler = { [weak self] client in
            guard let self else { client.cancel(); return }
            self.clients.append(client)
            client.start(queue: self.queue)
            self.receive(client, prefix: Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port, port.rawValue != 0 else {
            listener.cancel()
            throw LocalPlaybackError.unavailable
        }
        let path = String(repeating: "a", count: 64) + "/" + UUID().uuidString.lowercased() + ".bin"
        url = URL(string: "http://127.0.0.1:\(port.rawValue)/\(path)")!
    }

    func stop() {
        queue.sync { listener.cancel(); clients.forEach { $0.cancel() }; clients.removeAll(); tails.removeAll() }
    }

    // Refill part of the existing request without exposing the next keyframe.
    func supplyMore(_ bytes: Int) {
        queue.sync {
            for (client, tail) in tails {
                let part = tail.prefix(bytes)
                sent += UInt64(part.count)
                client.send(content: part, completion: .contentProcessed { _ in })
            }
            tails = tails.map { ($0.0, $0.1.dropFirst(bytes)) }
        }
    }

    func resumeInput() {
        queue.sync {
            resumed = true
            for (client, tail) in tails {
                sent += UInt64(tail.count)
                client.send(content: tail, completion: .contentProcessed { _ in client.cancel() })
            }
            tails.removeAll()
        }
    }

    private func receive(_ client: NWConnection, prefix: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, prefix.count < 8192 else { client.cancel(); return }
            let request = prefix + data
            let header = String(decoding: request, as: UTF8.self).lowercased()
            guard header.contains("\r\n\r\n") else { self.receive(client, prefix: request); return }
            if case let .interrupt(body, afterBytes) = self.mode {
                // Main playback uses open-ended ranges. Leave the connection
                // alive while the client drains the prefix, then resume it.
                let start = header.firstMatch(of: #/range: bytes=([0-9]+)-/#).flatMap { Int($0.1) } ?? 0
                guard start < body.count else { client.cancel(); return }
                self.observed.append(start ... body.count - 1)
                let response = "HTTP/1.1 206 Partial Content\r\nAccept-Ranges: bytes\r\n"
                    + "Content-Range: bytes \(start)-\(body.count - 1)/\(body.count)\r\n"
                    + "Content-Length: \(body.count - start)\r\nConnection: close\r\n\r\n"
                let end = self.resumed ? body.count : min(body.count, max(start, afterBytes))
                self.sent += UInt64(end - start)
                client.send(content: Data(response.utf8) + body[start..<end], completion: .contentProcessed { error in
                    if error != nil || end == body.count { client.cancel() }
                })
                if end < body.count { self.tails.append((client, body[end...])) }
                return
            }
            guard let match = header.firstMatch(of: #/range: bytes=([0-9]+)-([0-9]+)/#),
                  let start = Int(match.1), let end = Int(match.2), start <= end else { client.cancel(); return }
            let fields = header.components(separatedBy: "\r\n")
            if header.hasPrefix("get /"), fields.filter({ $0 == "x-seat-preview: 1" }).count == 1 {
                self.markedGETs += 1
            }
            self.observed.append(start ... end)
            let response: Data
            switch self.mode {
            case .interrupt: return
            case .stallOnce where self.observed.count == 1: return
            case .ignoreRange:
                // Supply enough body for URLSession's MIME sniff, then leave the
                // connection open. A body-accumulating implementation will time out.
                response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 4000000000\r\n\r\n".utf8)
                    + Data(repeating: 0, count: 2048)
            case .redirect(let target):
                response = Data("HTTP/1.1 302 Found\r\nLocation: \(target.absoluteString)\r\nContent-Length: 0\r\n\r\n".utf8)
            case .ranges(let body), .stallOnce(let body):
                guard start < body.count else { client.cancel(); return }
                let last = min(end, body.count - 1)
                let header = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(last)/\(body.count)\r\n"
                    + "Content-Length: \(last - start + 1)\r\nConnection: close\r\n\r\n"
                response = Data(header.utf8) + body[start ... last]
            }
            client.send(content: response, completion: .contentProcessed { _ in
                if case .ignoreRange = self.mode { return }
                client.cancel()
            })
        }
    }
}
