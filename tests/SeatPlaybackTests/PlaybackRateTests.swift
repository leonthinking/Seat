import AppKit
import AVFoundation
import XCTest
@testable import SeatPlayback

/// Observe only a renderer belonging to this in-process fixture. No hardware
/// route is changed and no notification is posted outside the test process.
private final class TestAudioRenderer: @unchecked Sendable {
    private let lock = NSLock()
    private weak var renderer: AVSampleBufferAudioRenderer?
    private var token: NSObjectProtocol?

    init() {
        token = NotificationCenter.default.addObserver(
            forName: AVSampleBufferRenderSynchronizer.rateDidChangeNotification, object: nil, queue: nil
        ) { [weak self] event in
            guard let self, let owner = event.object as? AVSampleBufferRenderSynchronizer,
                  let audio = owner.renderers.compactMap({ $0 as? AVSampleBufferAudioRenderer }).first else { return }
            self.lock.withLock { self.renderer = audio }
        }
    }

    func current() -> AVSampleBufferAudioRenderer? { lock.withLock { renderer } }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}

// Exercise the same AppKit notification without sleeping or locking the Mac.
private final class PlaybackVisibilityWindow: NSWindow {
    var showsVideo = false {
        didSet {
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }
    override var occlusionState: NSWindow.OcclusionState { showsVideo ? [.visible] : [] }
}

@MainActor
final class PlaybackRateTests: XCTestCase {
    private func outputFixture(longGOP: Bool = false) throws -> URL {
        _ = NSApplication.shared
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        addTeardownBlock { try? FileManager.default.removeItem(at: movie) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let size = longGOP ? "320x180" : "160x90"
        let keyframes = longGOP ? ["-g", "1200", "-force_key_frames", "0,2,18"] : ["-g", "60"]
        process.arguments = ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
                             "testsrc2=size=\(size):rate=60", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                             "-t", "22", "-c:v", "libx264", "-preset", "ultrafast"] + keyframes +
                            ["-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", movie.path]
        try runFixtureProcess(process)
        XCTAssertEqual(process.terminationStatus, 0)
        return movie
    }

    private func waitForLiveOutput(_ engine: LocalPlaybackEngine) async throws {
        // Observe at least one complete two-second device queue before
        // triggering an output restart, separate from decoder startup.
        let start = engine.snapshot.seconds
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.snapshot.seconds < start + 2.5 || engine.snapshot.statistics == nil {
            guard ContinuousClock.now < deadline else { throw LocalPlaybackError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(engine.snapshot.paused || engine.snapshot.buffering || engine.snapshot.seeking)
        XCTAssertEqual(engine.snapshot.audioOutput, "avfoundation")
    }

    // Keep the main thread occupied past libmpv's presentation deadline.
    // Count completed renders before yielding back to the event loop, so a
    // burst of late updates can never make this assertion pass.
    private func checkRenderingWhileBusy(_ engine: LocalPlaybackEngine,
                                          file: StaticString = #filePath, line: UInt = #line) {
        let firstSwap = engine.completedWindowSwaps
        let started = ProcessInfo.processInfo.systemUptime
        let first = engine.renderedFrameCount
        Thread.sleep(forTimeInterval: 0.34)
        let delivered = engine.renderedFrameCount - first
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let swaps = engine.completedWindowSwaps - firstSwap
        print("Rendered \(delivered) frames while the main thread was occupied at line \(line)")
        XCTAssertGreaterThanOrEqual(delivered, 15,
                                    "Video delivery waited for the UI thread. Elapsed \(elapsed)s, swaps \(swaps), attached \(engine.videoView.window != nil), visible \(engine.videoView.window?.occlusionState.contains(.visible) ?? false), \(playbackEvidence(engine.snapshot))",
                                    file: file, line: line)
    }

    func testVideoKeepsRenderingWhileMainThreadIsBusyWithAndWithoutWindow() async throws {
        let movie = try outputFixture()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0, muted: true)
        try await engine.load(url: movie, startSeconds: 1)
        engine.play()
        try await waitForLiveOutput(engine)
        checkRenderingWhileBusy(engine)

        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 320, height: 180),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = engine.videoView
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertIdentical(engine.videoView.window, window)
        checkRenderingWhileBusy(engine)
        window.setContentSize(NSSize(width: 480, height: 270))
        try await Task.sleep(for: .milliseconds(250))
        checkRenderingWhileBusy(engine)
        window.contentView = nil
        try await Task.sleep(for: .milliseconds(250))
        checkRenderingWhileBusy(engine)
        XCTAssertNil(engine.snapshot.failure)
        XCTAssertFalse(engine.snapshot.buffering || engine.snapshot.seeking)
    }

    func testOcclusionKeepsRenderingOffscreenAndRestoresThePausedWindow() async throws {
        let movie = try outputFixture()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        let view = try XCTUnwrap(engine.videoView as? NSOpenGLView)
        let window = PlaybackVisibilityWindow(contentRect: NSRect(x: 40, y: 40, width: 320, height: 180),
                                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.orderFrontRegardless()
        XCTAssertEqual(engine.completedWindowSwaps, 0)
        window.showsVideo = true
        engine.setVolume(0, muted: true)
        try await engine.load(url: movie, startSeconds: 1)
        engine.play()
        try await waitForLiveOutput(engine)
        XCTAssertGreaterThan(engine.completedWindowSwaps, 0)
        window.showsVideo = false
        let hidden = engine.completedWindowSwaps
        window.setContentSize(NSSize(width: 480, height: 270))
        view.reshape()
        checkRenderingWhileBusy(engine)
        XCTAssertEqual(engine.completedWindowSwaps, hidden, "Resizing a covered window must not resume swaps")
        engine.pause()
        try await engine.seek(to: 9)
        let paused = try engine.captureFrameEvidence()
        XCTAssertGreaterThan(paused.nonBlackPixelCount, 1000)
        XCTAssertEqual(engine.completedWindowSwaps, hidden)
        window.showsVideo = true
        let deadline = ContinuousClock.now + .seconds(1)
        while engine.completedWindowSwaps == hidden, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(engine.completedWindowSwaps, hidden, "A paused decoder may never send a new frame")
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(try engine.captureFrameEvidence().sampleSHA256, paused.sampleSHA256)
        window.contentView = nil
        let detached = engine.completedWindowSwaps
        window.showsVideo = false
        window.showsVideo = true
        engine.play()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(engine.completedWindowSwaps, detached)
    }

    func testFrameDeliverySurvivesCapturePictureInPictureExitAndCloseWithPendingWork() async throws {
        let movie = try outputFixture()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0, muted: true)
        try await engine.load(url: movie, startSeconds: 1)
        engine.play()
        try await waitForLiveOutput(engine)
        let before = try engine.captureFrameEvidence()
        for _ in 0..<6 {
            let image = try engine.captureFrameImage()
            XCTAssertEqual(image.width, 160)
            XCTAssertEqual(image.height, 90)
            try await Task.sleep(for: .milliseconds(30))
        }
        let after = try engine.captureFrameEvidence()
        XCTAssertGreaterThan(after.nonBlackPixelCount, 1000)
        XCTAssertNotEqual(before.sampleSHA256, after.sampleSHA256)

        // AVKit can stop before accepting a pending frame. An unattached
        // view has no draw(_:) to restart the normal renderer on PiP exit.
        var requested = 0
        engine.onPictureInPictureFrame = { requested += 1 }
        let deadline = ContinuousClock.now + .seconds(2)
        while requested == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(requested, 0)
        engine.onPictureInPictureFrame = nil
        checkRenderingWhileBusy(engine)
        engine.pause()
        try await engine.seek(to: 9)
        XCTAssertTrue(engine.snapshot.paused)
        let paused = try engine.captureFrameEvidence()
        XCTAssertGreaterThan(paused.nonBlackPixelCount, 1000)
        try await Task.sleep(for: .milliseconds(120))
        let still = engine.renderedFrameCount
        XCTAssertEqual(try engine.captureFrameEvidence().sampleSHA256, paused.sampleSHA256)
        XCTAssertEqual(engine.renderedFrameCount, still, "A screenshot is not a new video frame")

        engine.play()
        try await Task.sleep(for: .milliseconds(250))
        var lateChanges = 0
        engine.onChange = { lateChanges += 1 }
        checkRenderingWhileBusy(engine)
        engine.shutdown()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(lateChanges, 0)
        XCTAssertEqual(engine.renderedFrameCount, 0)
        XCTAssertThrowsError(try engine.captureFrameImage())
    }

    func testUnavailableAudioClockIsNotReportedAsPlaybackAtZero() async throws {
        _ = NSApplication.shared
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        // Poll repeatedly so an asynchronous property failure is delivered.
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(35))
            XCTAssertNil(engine.snapshot.audioPTS)
        }
    }

    func testAudioOutputRestartDoesNotSkipQueuedMediaOrAdvanceTheMovieClock() async throws {
        let movie = try outputFixture()
        let output = TestAudioRenderer()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0, muted: true)
        try await engine.load(url: movie, startSeconds: 1)
        engine.play()
        try await waitForLiveOutput(engine)
        for name in [Notification.Name.AVSampleBufferAudioRendererOutputConfigurationDidChange,
                     .AVSampleBufferAudioRendererWasFlushedAutomatically] {
            let renderer = try XCTUnwrap(output.current())
            let start = ProcessInfo.processInfo.systemUptime
            let position = engine.snapshot.seconds
            let before = engine.renderedFrameCount
            var peakLead = 0.0
            var earliestAudio = position
            engine.onChange = { [weak engine] in
                guard let state = engine?.snapshot else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                if let audio = state.audioPTS { earliestAudio = min(earliestAudio, audio) }
                peakLead = max(peakLead, max(state.seconds, state.audioPTS ?? 0) - position - elapsed)
            }
            NotificationCenter.default.post(name: name, object: renderer)
            try await Task.sleep(for: .milliseconds(1500))
            engine.onChange = nil
            let state = engine.snapshot
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertLessThan(peakLead, 0.35, "A queued timestamp escaped to the playback UI")
            XCTAssertGreaterThan(earliestAudio, position - 0.15, "An unavailable timestamp must not appear as zero")
            XCTAssertEqual(state.seconds - position, elapsed, accuracy: 0.35)
            XCTAssertEqual(try XCTUnwrap(state.audioPTS), state.seconds, accuracy: 0.15)
            XCTAssertGreaterThan(Double(engine.renderedFrameCount - before) / elapsed, 45)
            XCTAssertLessThan(try XCTUnwrap(state.statistics?.outputDrops), 10)
            XCTAssertFalse(state.paused || state.seeking || state.buffering || state.ended)
            XCTAssertNil(state.failure)
            XCTAssertEqual(engine.pendingTrackCommandCount, 0)
        }
    }

    func testUnrelatedRendererAndUserSeekTakePrecedenceOverClockRecovery() async throws {
        let movie = try outputFixture()
        // Opening another renderer can itself change hardware latency. Do
        // that before playback so the only test stimulus is its notification.
        let other = AVSampleBufferAudioRenderer()
        let output = TestAudioRenderer()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0, muted: true)
        try await engine.load(url: movie)
        try await engine.adjust(.audioDelay, to: -1)
        try await engine.seek(to: 2)
        engine.play()
        try await waitForLiveOutput(engine)
        let renderer = try XCTUnwrap(output.current())
        let initial = engine.snapshot
        XCTAssertGreaterThan(try XCTUnwrap(initial.audioPTS) - initial.seconds, 0.5)
        var lostPosition = false
        engine.onChange = { [weak engine] in
            guard let state = engine?.snapshot else { return }
            if state.seeking || state.statistics == nil { lostPosition = true }
        }
        NotificationCenter.default.post(name: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: other)
        try await Task.sleep(for: .milliseconds(600))
        engine.onChange = nil
        XCTAssertFalse(lostPosition, "Another window and a deliberate audio offset must not trigger a seek")
        XCTAssertGreaterThan(engine.snapshot.seconds, initial.seconds + 0.4)
        NotificationCenter.default.post(name: .AVSampleBufferAudioRendererOutputConfigurationDidChange, object: renderer)
        engine.pause()
        try await engine.seek(to: 12)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(engine.snapshot.seconds, 12, accuracy: 0.15)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertFalse(engine.snapshot.seeking)
        XCTAssertNil(engine.snapshot.failure)
        XCTAssertEqual(engine.pendingTrackCommandCount, 0)
    }

    private func playbackEvidence(_ s: LocalPlaybackSnapshot) -> String {
        "videoPTS=\(s.seconds), audioPTS=\(String(describing: s.audioPTS)), drops=\(String(describing: s.statistics?.outputDrops)), decoderDrops=\(String(describing: s.statistics?.decoderDrops)), paused=\(s.paused), buffering=\(s.buffering), seeking=\(s.seeking), failure=\(String(describing: s.failure))"
    }

    func testFlushDuringPauseOnlyResyncsARealJumpAfterResume() async throws {
        let movie = try outputFixture()
        let other = AVSampleBufferAudioRenderer()
        let output = TestAudioRenderer()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0, muted: true)
        try await engine.load(url: movie)
        engine.play()
        try await waitForLiveOutput(engine)
        let renderer = try XCTUnwrap(output.current())
        for target in [other, renderer] {
            engine.pause()
            try await Task.sleep(for: .milliseconds(250))
            let position = engine.snapshot.seconds
            let beforePauseFlush = engine.snapshot
            var resetCount = 0
            var lastDrops = beforePauseFlush.statistics?.outputDrops
            var peakLead = 0.0
            var sawReset = false
            var resume: TimeInterval?
            engine.onChange = { [weak engine] in
                guard let state = engine?.snapshot else { return }
                let elapsed = resume.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
                peakLead = max(peakLead, state.seconds - position - elapsed)
                if state.seeking || state.statistics == nil { sawReset = true }
                let drops = state.statistics?.outputDrops
                if let lastDrops, drops == nil || (drops ?? lastDrops) < lastDrops { resetCount += 1 }
                lastDrops = drops
            }
            NotificationCenter.default.post(name: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: target)
            // Pausing can outlast the normal notification window.
            try await Task.sleep(for: .milliseconds(1200))
            XCTAssertTrue(engine.snapshot.paused)
            XCTAssertEqual(engine.snapshot.seconds, position, accuracy: 0.05)
            XCTAssertFalse(sawReset)
            let beforeResume = engine.snapshot
            let start = ProcessInfo.processInfo.systemUptime
            resume = start
            engine.play()
            try await Task.sleep(for: .milliseconds(1600))
            engine.onChange = nil
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let state = engine.snapshot
            if target === other { XCTAssertFalse(sawReset) }
            XCTAssertLessThan(peakLead, 0.35)
            XCTAssertEqual(state.seconds - position, elapsed, accuracy: 0.35)
            XCTAssertEqual(try XCTUnwrap(state.audioPTS), state.seconds, accuracy: 0.15)
            XCTAssertLessThan(try XCTUnwrap(state.statistics?.outputDrops), 10,
                              "Flush own renderer=\(target === renderer), elapsed=\(elapsed), peakLead=\(peakLead), sawReset=\(sawReset), observed counter resets=\(resetCount); before flush [\(playbackEvidence(beforePauseFlush))]; before resume [\(playbackEvidence(beforeResume))]; after resume [\(playbackEvidence(state))]")
            XCTAssertFalse(state.paused || state.seeking || state.buffering || state.ended)
            XCTAssertNil(state.failure)
        }
    }

    func testDrainedAudioQueueDoesNotSkipVideoOnCacheResume() async throws {
        let movie = try outputFixture()
        let data = try Data(contentsOf: movie)
        let relay = try PlaybackPreviewRelay(.interrupt(data, afterBytes: data.count / 4))
        defer { relay.stop() }
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0, muted: true)
        try await engine.load(url: relay.url, inputByteCount: { relay.sentMediaBytes })
        engine.play()
        let deadline = ContinuousClock.now + .seconds(10)
        while (!engine.snapshot.buffering || engine.snapshot.seconds < 1) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(engine.snapshot.buffering)
        let anchor = engine.snapshot.seconds
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(engine.snapshot.seconds, anchor, accuracy: 0.1)
        XCTAssertEqual(engine.snapshot.statistics?.inputBytesPerSecond, 0)
        let start = ProcessInfo.processInfo.systemUptime
        let firstFrame = engine.renderedFrameCount
        let beforeResume = engine.snapshot
        var resetCount = 0
        var lastDrops = beforeResume.statistics?.outputDrops
        engine.onChange = { [weak engine] in
            guard let state = engine?.snapshot else { return }
            let drops = state.statistics?.outputDrops
            if let lastDrops, drops == nil || (drops ?? lastDrops) < lastDrops { resetCount += 1 }
            lastDrops = drops
        }
        defer { engine.onChange = nil }
        relay.resumeInput()
        try await Task.sleep(for: .seconds(2))
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let state = engine.snapshot
        XCTAssertEqual(state.seconds - anchor, elapsed, accuracy: 0.45)
        XCTAssertEqual(try XCTUnwrap(state.audioPTS), state.seconds, accuracy: 0.15)
        XCTAssertGreaterThan(Double(engine.renderedFrameCount - firstFrame) / elapsed, 40)
        XCTAssertLessThan(try XCTUnwrap(state.statistics?.outputDrops), 10,
                          "Cache resume elapsed=\(elapsed), frames=\(engine.renderedFrameCount-firstFrame), observed counter resets=\(resetCount); before [\(playbackEvidence(beforeResume))]; after [\(playbackEvidence(state))]")
        XCTAssertFalse(state.paused || state.buffering || state.seeking)
        XCTAssertNil(state.failure)
    }

    func testCacheResumeWithinOpenGOPKeepsTheOriginalRequestAndClock() async throws {
        try await exerciseOpenGOPRecovery(interruptWithUserSeek: false)
    }

    func testUserSeekSupersedesOpenGOPRecoveryAndClearsPreroll() async throws {
        try await exerciseOpenGOPRecovery(interruptWithUserSeek: true)
    }

    private func exerciseOpenGOPRecovery(interruptWithUserSeek: Bool) async throws {
        let data = try Data(contentsOf: outputFixture(longGOP: true))
        // The frame at 2s closes the first GOP. Both the interruption and
        // the partial refill end before the next keyframe at 18s.
        let relay = try PlaybackPreviewRelay(.interrupt(data, afterBytes: data.count / 3))
        defer { relay.stop() }
        let output = TestAudioRenderer()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0, muted: true)
        try await engine.load(url: relay.url, inputByteCount: { relay.sentMediaBytes })
        engine.play()
        let deadline = ContinuousClock.now + .seconds(12)
        while (!engine.snapshot.buffering || engine.snapshot.seconds < 2) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(engine.snapshot.buffering)
        let anchor = engine.snapshot.seconds
        XCTAssertGreaterThan(anchor, 2)
        let initialRequests = relay.requests
        let renderer = try XCTUnwrap(output.current())
        NotificationCenter.default.post(name: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(engine.snapshot.seconds, anchor, accuracy: 0.1)
        let window = try XCTUnwrap(engine.snapshot.statistics?.recoveryWindow)
        XCTAssertLessThan(window.end, anchor)
        XCTAssertGreaterThan(window.preroll(to: anchor), 0)
        XCTAssertFalse(initialRequests.isEmpty)
        var sawReset = false
        let firstFrame = engine.renderedFrameCount
        let start = ProcessInfo.processInfo.systemUptime
        relay.supplyMore(data.count / 4)
        // Keep the reader moving so a blocking network read cannot hide a
        // low-level seek. Never serve the entire file during this check.
        for _ in 0..<100 {
            relay.supplyMore(data.count / 1000)
            try await Task.sleep(for: .milliseconds(20))
            sawReset = sawReset || engine.snapshot.seeking
            if interruptWithUserSeek && sawReset { break }
        }
        let state = engine.snapshot
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertTrue(sawReset)
        XCTAssertEqual(relay.requests, initialRequests, "Recovery fetched data already in the demuxer")
        if !interruptWithUserSeek {
            XCTAssertEqual(state.seconds - anchor, elapsed, accuracy: 0.45)
            XCTAssertEqual(try XCTUnwrap(state.audioPTS), state.seconds, accuracy: 0.15)
            XCTAssertGreaterThan(Double(engine.renderedFrameCount - firstFrame) / elapsed, 40)
            XCTAssertLessThan(try XCTUnwrap(state.statistics?.outputDrops), 10)
            XCTAssertFalse(state.paused || state.seeking || state.buffering || state.ended)
            XCTAssertEqual(engine.appliedSeekPreroll, 0)
        }
        engine.pause()
        relay.resumeInput()
        try await engine.seek(to: 19)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(engine.snapshot.seconds, 19, accuracy: 0.1)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertFalse(engine.snapshot.seeking)
        XCTAssertEqual(engine.appliedSeekPreroll, 0)
        XCTAssertEqual(engine.pendingTrackCommandCount, 0)
        XCTAssertNil(engine.snapshot.failure)
    }

    func testRateValidationRejectsNonFiniteAndOutOfRangeValues() throws {
        for rate in [Double.nan, .infinity, -.infinity, 0, 0.4999, 2.0001, -1] {
            XCTAssertThrowsError(try PlaybackRate.validate(rate)) { error in
                XCTAssertEqual(error as? LocalPlaybackError, .invalidPlaybackRate)
            }
        }
        for rate in PlaybackRate.presets + [0.6, 1.37] { try PlaybackRate.validate(rate) }
        XCTAssertEqual(PlaybackRate.presets, [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2])
    }

    func testRateAcknowledgementIsActualAndClosedEngineRejectsMutation() async throws {
        _ = NSApplication.shared
        let engine = try LocalPlaybackEngine()
        XCTAssertEqual(engine.snapshot.playbackRate, 1)
        for rate in PlaybackRate.presets {
            try await engine.setPlaybackRate(rate)
            XCTAssertEqual(engine.snapshot.playbackRate, rate)
            XCTAssertTrue(engine.snapshot.audioPitchCorrectionEnabled)
            XCTAssertTrue(engine.snapshot.paused)
        }
        do { try await engine.setPlaybackRate(.nan); XCTFail("Accepted invalid rate") }
        catch { XCTAssertEqual(error as? LocalPlaybackError, .invalidPlaybackRate) }
        XCTAssertEqual(engine.snapshot.playbackRate, 2)
        engine.shutdown()
        do { try await engine.setPlaybackRate(1); XCTFail("Accepted speed change after shutdown") }
        catch { XCTAssertEqual(error as? LocalPlaybackError, .closed) }
    }

    func testRatePreservesPauseSeekAndReloadAndActuallyChangesMediaClock() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("motion.mkv")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "30", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", movie.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try runFixtureProcess(process)
        XCTAssertEqual(process.terminationStatus, 0)
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0)
        try await engine.load(url: movie, startSeconds: 1)
        let paused = engine.snapshot.seconds
        try await engine.setPlaybackRate(2)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, paused, accuracy: 0.1)
        try await engine.seek(to: 2)
        XCTAssertEqual(engine.snapshot.playbackRate, 2)
        XCTAssertTrue(engine.snapshot.paused)
        engine.play()
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.snapshot.seconds < 2.5, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let baseline = engine.snapshot.seconds
        let audioStart = try XCTUnwrap(engine.snapshot.audioPTS)
        let started = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(1500))
        engine.pause()
        let elapsed = started.duration(to: .now).components
        let wall = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        XCTAssertEqual((engine.snapshot.seconds - baseline) / wall, 2, accuracy: 0.2)
        XCTAssertGreaterThan(try XCTUnwrap(engine.snapshot.audioPTS) - audioStart, 2.3)
        XCTAssertTrue(engine.snapshot.audioPitchCorrectionEnabled)
        try await engine.load(url: movie, startSeconds: 1)
        XCTAssertEqual(engine.snapshot.playbackRate, 2)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, 1, accuracy: 0.15)
        // Anchor the elapsed-time bound while paused: seconds is a polled
        // snapshot, so sampling it during playback can predate the wall clock.
        let resumedBaseline = engine.snapshot.seconds
        let resumedClockStarted = ContinuousClock.now
        engine.play()
        let liveDeadline = ContinuousClock.now + .seconds(5)
        while engine.snapshot.seconds < 1.3, ContinuousClock.now < liveDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertGreaterThanOrEqual(engine.snapshot.seconds, 1.3, "Speed must change during active playback")
        let beforeLiveChange = engine.snapshot.seconds
        // The output queue can change audio-pts before the speed command
        // returns, then pull the video clock forward several frames later.
        var furthestClock = beforeLiveChange
        engine.onChange = { [weak engine] in
            guard let state = engine?.snapshot else { return }
            furthestClock = max(furthestClock, state.seconds, state.audioPTS ?? 0)
        }
        try await engine.setPlaybackRate(0.5)
        engine.onChange = nil
        let liveElapsed = resumedClockStarted.duration(to: .now).components
        let liveWall = Double(liveElapsed.seconds) + Double(liveElapsed.attoseconds) / 1e18
        XCTAssertFalse(engine.snapshot.paused, "Changing speed during playback must not pause")
        XCTAssertGreaterThanOrEqual(engine.snapshot.seconds - beforeLiveChange, -0.1)
        XCTAssertLessThanOrEqual(engine.snapshot.seconds - resumedBaseline, 2 * liveWall + 0.15)
        XCTAssertLessThanOrEqual(furthestClock - resumedBaseline, 2 * liveWall + 0.15)
        XCTAssertEqual(engine.snapshot.playbackRate, 0.5)
        let slowBaseline = engine.snapshot.seconds
        let slowStart = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(600))
        let slowElapsed = slowStart.duration(to: .now).components
        let slowWall = Double(slowElapsed.seconds) + Double(slowElapsed.attoseconds) / 1e18
        XCTAssertEqual(engine.snapshot.seconds - slowBaseline, slowWall * 0.5, accuracy: 0.15)
        XCTAssertEqual(try XCTUnwrap(engine.snapshot.audioPTS), engine.snapshot.seconds, accuracy: 0.15)
        engine.pause()

        // A user seek supersedes any internal reset of the old output queue.
        let speedingUp = Task { try await engine.setPlaybackRate(2) }
        await Task.yield()
        try await engine.seek(to: 27.15)
        try await speedingUp.value
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, 27.15, accuracy: 0.15)
        engine.play()
        try await Task.sleep(for: .milliseconds(150))
        let nearEnd = engine.snapshot.seconds
        var stoppedEarly = false
        engine.onChange = { [weak engine] in
            guard let state = engine?.snapshot else { return }
            stoppedEarly = stoppedEarly || state.paused || state.ended
        }
        try await engine.setPlaybackRate(0.5)
        try await Task.sleep(for: .milliseconds(400))
        engine.onChange = nil
        XCTAssertFalse(stoppedEarly, "Slowing down near EOF must not report completion")
        XCTAssertGreaterThan(engine.snapshot.seconds, nearEnd)
        XCTAssertLessThan(engine.snapshot.seconds, 29)
        engine.pause()
        let replacing = Task { try await engine.setPlaybackRate(1.5) }
        await Task.yield()
        try await engine.load(url: movie, startSeconds: 1)
        do { try await replacing.value }
        catch { XCTAssertEqual(error as? LocalPlaybackError, .superseded) }
        XCTAssertEqual(engine.pendingTrackCommandCount, 0)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertNil(engine.snapshot.failure)
        try await engine.setPlaybackRate(1.25)
        XCTAssertEqual(engine.snapshot.playbackRate, 1.25)
        engine.shutdown()
        let replacement = try LocalPlaybackEngine()
        defer { replacement.shutdown() }
        replacement.setVolume(0)
        try await replacement.load(url: movie, startSeconds: 1)
        XCTAssertEqual(replacement.snapshot.playbackRate, 1)
    }

    func testCancellationAndShutdownSettleRateCommandsBeforeNextMutation() async throws {
        _ = NSApplication.shared
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        let preCancelled = Task { try await engine.setPlaybackRate(2) }
        preCancelled.cancel()
        do { try await preCancelled.value; XCTFail("Pre-cancelled speed change was accepted") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(engine.snapshot.playbackRate, 1)

        let changing = Task { try await engine.setPlaybackRate(1.5) }
        await Task.yield()
        changing.cancel()
        do { try await changing.value } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(engine.pendingTrackCommandCount, 0)
        try await engine.setPlaybackRate(1)
        XCTAssertEqual(engine.snapshot.playbackRate, 1)

        let closing = Task { try await engine.setPlaybackRate(2) }
        await Task.yield()
        engine.shutdown()
        do { try await closing.value } catch { XCTAssertEqual(error as? LocalPlaybackError, .closed) }
        XCTAssertEqual(engine.pendingTrackCommandCount, 0)
        XCTAssertNil(engine.snapshot.failure)
    }

    private func runFixtureProcess(_ process: Process) throws {
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + 30) == .success else {
            process.terminate()
            throw LocalPlaybackError.timeout
        }
    }
}
