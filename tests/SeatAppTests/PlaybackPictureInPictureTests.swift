import AVKit
import SeatCore
import SeatPlayback
import XCTest
@testable import SeatApp

@MainActor
final class PlaybackPictureInPictureTests: XCTestCase {
    func testRenderSizePreservesAspectAndBoundsMemoryForBadMetadata() {
        for aspect: Double? in [16.0 / 9, 9.0 / 16, 1, 2.39, 1.0 / 16, 16, nil, 0, .nan, .infinity, -1] {
            for requested in [CMVideoDimensions(width: 0, height: 0), .init(width: 500, height: 300),
                              .init(width: .max, height: .max), .init(width: .min, height: .min)] {
                let size = PictureInPictureFrames.target(aspect: aspect, requested: requested)
                XCTAssertTrue((2...1_280).contains(size.width) && (2...1_280).contains(size.height))
                XCTAssertLessThanOrEqual(size.width * size.height, 1_280 * 720)
                XCTAssertEqual(size.width % 2, 0)
                XCTAssertEqual(size.height % 2, 0)
                let ratio = aspect.flatMap { (1.0 / 16...16).contains($0) ? $0 : nil } ?? 16.0 / 9
                XCTAssertEqual(Double(size.width) / Double(size.height), ratio, accuracy: 0.02)
            }
        }
    }

    func testPoolBoundsOutstandingSamplesAndRecreatesFormatAfterResize() throws {
        var frames = PictureInPictureFrames()
        let small = PictureInPictureFrames.Size(width: 320, height: 180)
        XCTAssertThrowsError(try frames.next(size: .init(width: Int.max, height: Int.max)))
        var hold: [CVPixelBuffer] = []
        for _ in 0..<PictureInPictureFrames.capacity {
            hold.append(try XCTUnwrap(frames.next(size: small)))
        }
        XCTAssertNil(try frames.next(size: small))
        hold.removeAll()
        let timestamp = CMTime(seconds: 15, preferredTimescale: 600)
        for size in [small, .init(width: 360, height: 640)] {
            let buffer = try XCTUnwrap(frames.next(size: size))
            let sample = try frames.sample(buffer: buffer, time: timestamp)
            XCTAssertTrue(sample.isValid)
            XCTAssertEqual(sample.presentationTimeStamp, timestamp)
            XCTAssertEqual(sample.sampleAttachments[0][.displayImmediately] as? Bool, true)
            let format = try XCTUnwrap(sample.formatDescription)
            XCTAssertEqual(Int(format.dimensions.width), size.width)
            XCTAssertEqual(Int(format.dimensions.height), size.height)
        }
    }

    #if !SEATSIX_SYSTEM_PLAYER
    func testFailedContinuationRestoresMinimizedPlayerButCancellationLeavesItClosed() throws {
        final class PlayerWindow: NSWindow {
            var minimized = true
            var restores = 0
            override var isMiniaturized: Bool { minimized }
            override func deminiaturize(_ sender: Any?) {
                restores += 1
                minimized = false
            }
        }
        _ = NSApplication.shared
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"a","Type":"Episode"}"#.utf8))
        let connection = ServerConnection(kind: .emby, name: "Local", baseURL: URL(string: "https://example.test")!,
                                          serverID: "s", userID: "u", username: "user")
        let client = MediaServerClient(connection: connection, token: "", deviceID: "test")
        let owner = NativePlaybackController(item: item, connection: connection, client: client) { _, _ in true }
        let window = PlayerWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 202),
                                  styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        let engine = try LocalPlaybackEngine()
        window.contentView = engine.videoView
        defer { window.contentView = nil; engine.shutdown() }
        PlaybackPictureInPicture(owner: owner, engine: engine).stop()
        XCTAssertEqual(window.restores, 0, "User cancellation must not reopen the player")
        PlaybackPictureInPicture(owner: owner, engine: engine).finishContinuation()
        XCTAssertEqual(window.restores, 1, "Recovery or error messaging must be visible inline")
        PlaybackPictureInPicture(owner: owner, engine: engine).finishContinuation()
        XCTAssertEqual(window.restores, 1)
    }

    func testPauseDuringAutomaticLookupSurvivesReturningInlineButNotManualReplacement() async throws {
        let episodes = try JSONDecoder().decode([MediaItem].self, from: Data(#"""
        [{"Id":"a","Type":"Episode","Name":"A","SeriesId":"s","IndexNumber":1,"ParentIndexNumber":1},
         {"Id":"b","Type":"Episode","Name":"B","SeriesId":"s","IndexNumber":2,"ParentIndexNumber":1}]
        """#.utf8))
        let connection = ServerConnection(kind: .emby, name: "Local", baseURL: URL(string: "https://example.test")!,
                                          serverID: "s", userID: "u", username: "user")
        let client = MediaServerClient(connection: connection, token: "", deviceID: "test")
        var gate = PlaybackCompletionGate()
        XCTAssertTrue(gate.beginNaturalEnd(started: true, stopped: false, failed: false))
        let old = NativePlaybackController(item: episodes[0], connection: connection, client: client,
                                            completionGate: gate) { _, _ in true }
        old.episodeSequence = EpisodeSequence(seriesID: "s", episodes: episodes)
        await old.stop(naturalEnd: true)
        old.setPlaybackRequested(false)
        let movie = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/two-audio-tracks.mkv")
        for manual in [false, true] {
            if manual { old.cancelAutomaticContinuation() }
            let next = NativePlaybackController(item: episodes[1], connection: connection, client: client) { _, _ in true }
            next.inheritPictureInPicture(from: old)
            let engine = try LocalPlaybackEngine()
            engine.setVolume(0)
            try await engine.load(url: movie)
            await next.restorePreferences(engine: engine, mediaSourceID: "second")
            next.preparing = false
            next.resumeAutomatically()
            XCTAssertEqual(engine.snapshot.paused, !manual)
            next.setPlaybackRequested(true)
            XCTAssertFalse(engine.snapshot.paused)
            await next.stop()
        }
    }

    func testPictureFramesStayUprightAndAdvanceWithoutAnInlineWindow() async throws {
        _ = NSApplication.shared
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".y4m")
        let width = 160, height = 96
        var video = Data("YUV4MPEG2 W160 H96 F12:1 Ip A1:1 C420jpeg\n".utf8)
        // Red top, blue bottom. Verify color channel order and image origin.
        var frame = Data("FRAME\n".utf8)
        for (size, top, bottom): (Int, UInt8, UInt8) in [(width * height, 81, 41),
            (width * height / 4, 90, 240), (width * height / 4, 240, 110)] {
            frame.append(Data(repeating: top, count: size / 2))
            frame.append(Data(repeating: bottom, count: size / 2))
        }
        for _ in 0..<18 { video.append(frame) }
        var green = Data("FRAME\n".utf8)
        green.append(Data(repeating: 145, count: width * height))
        green.append(Data(repeating: 54, count: width * height / 4))
        green.append(Data(repeating: 34, count: width * height / 4))
        for _ in 18..<72 { video.append(green) }
        try video.write(to: movie)
        defer { try? FileManager.default.removeItem(at: movie) }
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        var frames = PictureInPictureFrames()
        let size = PictureInPictureFrames.Size(width: 320, height: 192)
        let first = try XCTUnwrap(frames.next(size: size))
        XCTAssertThrowsError(try engine.renderPictureInPictureFrame(in: first))
        try await engine.load(url: movie)
        XCTAssertNil(engine.videoView.window)
        XCTAssertTrue(engine.snapshot.paused)
        try engine.renderPictureInPictureFrame(in: first)
        try checkPixels(first)
        var received = 0
        engine.onPictureInPictureFrame = { [weak engine] in
            guard let engine, let next = try? frames.next(size: size),
                  (try? engine.renderPictureInPictureFrame(in: next)) != nil else { return }
            received += 1
        }
        engine.play()
        let deadline = ContinuousClock.now + .seconds(4)
        while received < 4 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertGreaterThanOrEqual(received, 4)
        engine.pause()
        XCTAssertGreaterThan(engine.snapshot.seconds, 0)
        var presented: CVPixelBuffer?
        engine.onPictureInPictureFrame = { [weak engine] in
            guard let engine, engine.snapshot.paused, !engine.snapshot.seeking, engine.snapshot.seconds >= 1.9,
                  let buffer = try? frames.next(size: size),
                  (try? engine.renderPictureInPictureFrame(in: buffer)) != nil else { return }
            presented = buffer
        }
        try await engine.seek(to: 2)
        XCTAssertTrue(engine.snapshot.paused)
        let second = try XCTUnwrap(presented, "The acknowledged paused seek must present its new frame without playing")
        XCTAssertEqual(CVPixelBufferLockBaseAddress(second, .readOnly), kCVReturnSuccess)
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(second)).assumingMemoryBound(to: UInt8.self)
        let point = CVPixelBufferGetBytesPerRow(second) * 72 + 100 * 4
        XCTAssertGreaterThan(pixels[point + 1], 220)
        XCTAssertLessThan(pixels[point + 2], 30)
        CVPixelBufferUnlockBaseAddress(second, .readOnly)
        // Enqueued surfaces must be independent, even after a seek or shutdown.
        engine.shutdown()
        XCTAssertNil(engine.onPictureInPictureFrame)
        XCTAssertThrowsError(try engine.renderPictureInPictureFrame(in: second))
        try checkPixels(first)
    }

    private func checkPixels(_ buffer: CVPixelBuffer) throws {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let top = 48 * stride + 160 * 4, bottom = 144 * stride + 160 * 4
        XCTAssertGreaterThan(bytes[top + 2], 220)
        XCTAssertLessThan(bytes[top], 30)
        XCTAssertGreaterThan(bytes[bottom], 220)
        XCTAssertLessThan(bytes[bottom + 2], 30)
    }
    #endif
}
