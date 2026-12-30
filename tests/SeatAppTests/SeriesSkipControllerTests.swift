import AppKit
import XCTest
import SeatCore
import SeatPlayback
@testable import SeatApp

@MainActor
final class SeriesSkipControllerTests: XCTestCase {
    private func controller(type: String = "Episode", save: @escaping (Int64, Bool) -> Bool = { _, _ in true }) throws -> NativePlaybackController {
        let item = try JSONDecoder().decode(MediaItem.self, from: Data("{\"Id\":\"e1\",\"Name\":\"Test\",\"Type\":\"\(type)\",\"SeriesId\":\"show\"}".utf8))
        let connection = ServerConnection(kind: .emby, name: "test", baseURL: URL(string: "https://example.test")!, serverID: "s", userID: "u", username: "test")
        return NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "test"), save: save)
    }

    func testSettingsPublishOnlyAfterDurableSaveAndMoviesCannotUseSeriesSettings() async throws {
        var saved = SeriesSkipSettings(introSeconds: 90, outroSeconds: 60)
        var fail = true
        let access = SeriesPlaybackPreferencesAccess(load: { saved }, save: { value in
            if fail { throw ApplicationPersistenceError.saveFailed }
            saved = value
        })
        let owner = try controller(); owner.configureSeriesSkip(access)
        XCTAssertEqual(owner.seriesSkipSettings, saved)
        XCTAssertFalse(owner.canConfigureSeriesSkip)
        owner.preparing = false
        XCTAssertFalse(owner.saveSeriesSkipSettings(.init(introSeconds: 100, outroSeconds: 40)))
        XCTAssertEqual(owner.seriesSkipSettings, saved)
        XCTAssertTrue(owner.seriesSkipMessage?.contains("未能保存") == true)
        fail = false
        XCTAssertTrue(owner.saveSeriesSkipSettings(.init(introSeconds: 100, outroSeconds: 40)))
        XCTAssertEqual(saved.introSeconds, 100)
        XCTAssertFalse(owner.saveSeriesSkipSettings(.init(introSeconds: -1)))
        XCTAssertEqual(owner.seriesSkipSettings, saved)
        let fresh = try controller(); fresh.configureSeriesSkip(access)
        XCTAssertEqual(fresh.seriesSkipSettings, saved)
        let movie = try controller(type: "Movie"); movie.configureSeriesSkip(access); movie.preparing = false
        XCTAssertFalse(movie.canConfigureSeriesSkip)
        XCTAssertEqual(movie.seriesSkipSettings, .init())
        await owner.stop(); await fresh.stop(); await movie.stop()
    }

    func testInitialIntroSkipPreservesLaterResumeAndManualRewind() async throws {
        _ = NSApplication.shared
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        for start in [0.0, 4.0] {
            let owner = try controller()
            owner.configureSeriesSkip(.init(load: { .init(introSeconds: 2, outroSeconds: 3) }, save: { _ in }))
            let engine = try LocalPlaybackEngine(); engine.setVolume(0)
            try await engine.load(url: movie, startSeconds: start)
            await owner.restorePreferences(engine: engine, mediaSourceID: "source")
            try await owner.applyInitialSeriesSkip(engine: engine)
            XCTAssertNil(owner.seekFeedback)
            XCTAssertEqual(engine.snapshot.seconds, max(start, 2), accuracy: 0.15)
            XCTAssertTrue(engine.snapshot.paused)
            owner.preparing = false
            engine.onChange = { [weak owner] in owner?.sample() }
            await owner.seek(to: 0.5)
            engine.play()
            try await waitUntil { engine.snapshot.seconds > 0.8 }
            engine.pause()
            XCTAssertLessThan(engine.snapshot.seconds, 2, "An intentional rewind must not be skipped again")
            await owner.stop()
        }
    }

    func testOutroWaitsForPlaybackThenReachesRealEOFExactlyOnceAndSavesObservedPosition() async throws {
        _ = NSApplication.shared
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var writes: [Int64] = []
        let owner = try controller { ticks, _ in writes.append(ticks); return true }
        owner.configureSeriesSkip(.init(load: { .init(introSeconds: 2, outroSeconds: 3) }, save: { _ in }))
        let engine = try LocalPlaybackEngine(); engine.setVolume(0)
        try await engine.load(url: movie)
        await owner.restorePreferences(engine: engine, mediaSourceID: "source")
        try await owner.applyInitialSeriesSkip(engine: engine)
        owner.preparing = false
        engine.onChange = { [weak owner] in owner?.sample() }
        var completions = 0
        var stoppedItems: [MediaItem] = []
        owner.onPlaybackStopped = { [weak owner] item in
            XCTAssertEqual(owner?.stopping, false)
            stoppedItems.append(item)
        }
        owner.onNaturalCompletion = { _ in completions += 1 }
        engine.play()
        try await waitUntil { !writes.isEmpty }
        engine.pause()
        await owner.seek(to: 9.2)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(owner.isActive)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, 9.2, accuracy: 0.15)
        XCTAssertEqual(completions, 0, "Paused or seeked frames cannot finish an episode")
        XCTAssertTrue(stoppedItems.isEmpty)
        owner.togglePause()
        try await waitUntil(timeout: 5) { completions == 1 }
        XCTAssertTrue(engine.snapshot.ended, "Decoder EOF, not a synthetic completion, must drive handoff")
        XCTAssertFalse(owner.isActive)
        let last = try XCTUnwrap(writes.last)
        XCTAssertEqual(Double(last) / 10_000_000, engine.snapshot.seconds, accuracy: 0.00001)
        XCTAssertGreaterThan(Double(last) / 10_000_000, 11.4)
        await owner.completeNaturally()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(stoppedItems, [owner.item])
    }

    func testManualStopNearOutroDoesNotCallCompletion() async throws {
        _ = NSApplication.shared
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var savedProgress = false
        let owner = try controller { _, _ in savedProgress = true; return true }
        owner.configureSeriesSkip(.init(load: { .init(outroSeconds: 3) }, save: { _ in }))
        let engine = try LocalPlaybackEngine(); engine.setVolume(0)
        try await engine.load(url: movie)
        await owner.restorePreferences(engine: engine, mediaSourceID: "source")
        owner.preparing = false
        engine.onChange = { [weak owner] in owner?.sample() }
        var completions = 0
        var stoppedItems: [MediaItem] = []
        owner.onPlaybackStopped = { stoppedItems.append($0) }
        owner.onNaturalCompletion = { _ in completions += 1 }
        engine.play()
        try await waitUntil { savedProgress && engine.snapshot.seconds > 0.2 }
        engine.pause()
        await owner.seek(to: 9.2)
        owner.togglePause()
        await owner.stop()
        await owner.stop()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(stoppedItems, [owner.item])
        XCTAssertFalse(owner.canAutomaticallyContinue)
    }

    func testSeekFeedbackExtendsOnlyTheLatestWindowAndTracksSignedDistance() {
        let start = ContinuousClock.now
        var feedback: PlaybackSeekFeedback?
        func tap(_ delta: Double, at ms: Int, _ label: String, line: UInt = #line) {
            feedback = PlaybackSeekFeedback(delta: delta, previous: feedback,
                                            now: start.advanced(by: .milliseconds(ms)))
            XCTAssertEqual(feedback?.label, label, line: line)
        }
        tap(10, at: 0, "+10")
        tap(10, at: 799, "+20")
        tap(-10, at: 1598, "+10")
        tap(-10, at: 1600, "0")
        tap(-10, at: 1700, "−10")
        tap(60, at: 2500, "+60")
        tap(-5, at: 2650, "+55")
        tap(-0.5, at: 3500, "−0.5")
    }

    func testSeekFeedbackClampsBothEdgesAndClearsOnFailureAndClose() async throws {
        _ = NSApplication.shared
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = try controller()
        let engine = try LocalPlaybackEngine()
        try await engine.load(url: movie)
        await owner.restorePreferences(engine: engine, mediaSourceID: "fixture")
        owner.preparing = false
        owner.sample()
        owner.requestSeek(to: 2)
        owner.requestSeek(.backward)
        XCTAssertEqual(owner.manualSeekTarget, 0)
        XCTAssertEqual(owner.seekFeedback?.label, "−2")
        let firstDeadline = try XCTUnwrap(owner.seekFeedback?.deadline)
        owner.requestSeek(.backward)
        XCTAssertEqual(owner.seekFeedback?.deadline, firstDeadline, "Blocked steps cannot keep feedback alive")
        owner.requestSeek(.forward)
        XCTAssertEqual(owner.seekFeedback?.label, "+8")
        owner.requestSeek(.forward)
        let limit = try XCTUnwrap(engine.snapshot.duration) - 0.5
        XCTAssertEqual(owner.manualSeekTarget, limit)
        XCTAssertEqual(try XCTUnwrap(owner.seekFeedback?.seconds), limit - 2, accuracy: 1e-6)
        let lastDeadline = try XCTUnwrap(owner.seekFeedback?.deadline)
        owner.requestSeek(.forward)
        XCTAssertEqual(owner.seekFeedback?.deadline, lastDeadline)
        try await waitUntil { owner.manualSeekTarget == nil }
        XCTAssertEqual(try XCTUnwrap(owner.seekFeedback?.seconds), limit - 2, accuracy: 1e-6)
        owner.requestSeek(.backward)
        XCTAssertEqual(try XCTUnwrap(owner.seekFeedback?.seconds), limit - 12, accuracy: 1e-6)
        // Fail the latest request before its asynchronous engine call starts.
        engine.shutdown()
        try await waitUntil { owner.errorMessage != nil }
        XCTAssertNil(owner.seekFeedback)
        await owner.stop()
        XCTAssertNil(owner.manualSeekTarget)
    }

    func testRapidSeeksAccumulateFromLastRequestAndNewestAbsoluteSeekWins() async throws {
        _ = NSApplication.shared
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = try controller()
        let engine = try LocalPlaybackEngine()
        try await engine.load(url: movie)
        await owner.restorePreferences(engine: engine, mediaSourceID: "source")
        owner.preparing = false
        var preferences = ApplicationPreferences()
        preferences.seekForwardSeconds = 5
        preferences.seekBackwardSeconds = 5
        owner.updateInterfacePreferences(preferences)
        engine.onChange = { [weak owner] in owner?.sample() }
        owner.sample()
        XCTAssertTrue(owner.canSeek)
        let slider = PlaybackSeekSlider()
        slider.maxValue = 12
        slider.preferences = preferences
        slider.pendingPosition = { owner.manualSeekTarget }
        slider.seek = { owner.requestSeek(to: $0) }
        slider.seekStep = { owner.requestSeek($0) }
        owner.requestSeek(to: 1)
        owner.requestSeek(.forward)
        // The NSSlider can still show an older sample when a focused key press arrives.
        slider.doubleValue = 0
        XCTAssertTrue(slider.accessibilityPerformIncrement())
        XCTAssertEqual(owner.manualSeekTarget, 11)
        XCTAssertEqual(owner.seekFeedback?.label, "+10")
        try await waitUntil { owner.manualSeekTarget == nil }
        XCTAssertEqual(owner.seekFeedback?.label, "+10", "Decoder completion does not end a burst")
        XCTAssertEqual(engine.snapshot.seconds, 11, accuracy: 0.15)

        // Replace a request after mpv starts processing it, before its async
        // seek acknowledgement. The stale completion must not fail playback.
        var replaced = false
        engine.onChange = { [weak owner] in
            guard let owner else { return }
            owner.sample()
            if !replaced, owner.manualSeekTarget == 3 {
                replaced = true
                owner.requestSeek(.backward)
                XCTAssertEqual(owner.seekFeedback?.label, "−3")
                owner.requestSeek(to: 7)
                XCTAssertNil(owner.seekFeedback)
            }
        }
        owner.requestSeek(to: 3)
        try await waitUntil { replaced && owner.manualSeekTarget == nil }
        XCTAssertEqual(engine.snapshot.seconds, 7, accuracy: 0.15)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertTrue(owner.isActive)
        XCTAssertNil(owner.errorMessage)

        owner.requestSeek(to: 9)
        owner.requestSeek(.backward)
        XCTAssertNotNil(owner.seekFeedback)
        let selection = owner.beginEpisodeSwitch()
        XCTAssertNil(owner.seekFeedback)
        owner.requestSeek(to: 10)
        XCTAssertNil(owner.manualSeekTarget)
        XCTAssertFalse(owner.canSeek)
        await owner.stop(forEpisodeSwitch: selection)
        await owner.seek(to: 2)
        XCTAssertNil(owner.manualSeekTarget)
        XCTAssertNil(owner.errorMessage)
    }

    func testManualRewindDuringAutomaticOutroKeepsPlayingAtTheChosenPosition() async throws {
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = try controller()
        owner.configureSeriesSkip(.init(load: { .init(outroSeconds: 3) }, save: { _ in }))
        let engine = try LocalPlaybackEngine()
        engine.setVolume(0)
        try await engine.load(url: movie)
        await owner.restorePreferences(engine: engine, mediaSourceID: "source")
        owner.preparing = false
        var interruptOutro = false
        var rewound = false
        engine.onChange = { [weak owner] in
            guard let owner else { return }
            owner.sample()
            if interruptOutro, engine.snapshot.paused, engine.snapshot.seconds > 9 {
                interruptOutro = false
                Task {
                    // The automatic outro pauses before its seek. Intervene at that
                    // exact boundary, as a click on a chapter/timeline could do.
                    XCTAssertNil(owner.seekFeedback)
                    owner.requestSeek(to: 3)
                    rewound = true
                }
            }
        }
        engine.play()
        try await waitUntil { engine.snapshot.seconds > 0.3 }
        engine.pause()
        await owner.seek(to: 9.2)
        interruptOutro = true
        owner.togglePause()
        try await waitUntil { rewound && owner.manualSeekTarget == nil && (3..<5).contains(engine.snapshot.seconds) }
        XCTAssertFalse(engine.snapshot.paused)
        XCTAssertNil(owner.seriesSkipMessage)
        XCTAssertNil(owner.errorMessage)
        XCTAssertTrue(owner.isActive)
        await owner.stop()
    }

    func testPicturePauseDuringOutroCancelsItsPendingResumeEvenWhenAlreadyPaused() async throws {
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = try controller()
        owner.configureSeriesSkip(.init(load: { .init(outroSeconds: 3) }, save: { _ in }))
        let engine = try LocalPlaybackEngine()
        engine.setVolume(0)
        try await engine.load(url: movie)
        await owner.restorePreferences(engine: engine, mediaSourceID: "source")
        owner.preparing = false
        var intervene = false
        var requestedPause = false
        engine.onChange = { [weak owner] in
            guard let owner else { return }
            owner.sample()
            if intervene, engine.snapshot.paused, engine.snapshot.seconds > 9 {
                intervene = false
                Task {
                    owner.setPlaybackRequested(false)
                    requestedPause = true
                }
            }
        }
        engine.play()
        try await waitUntil { engine.snapshot.seconds > 0.3 }
        engine.pause()
        await owner.seek(to: 9.2)
        intervene = true
        owner.togglePause()
        try await waitUntil { requestedPause }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertTrue(owner.isActive)
        XCTAssertNil(owner.seriesSkipMessage)
        XCTAssertNil(owner.errorMessage)
        await owner.stop()
    }

    func testPictureSkipsRegisterSynchronouslyAndRespectLaterTimelineInput() async throws {
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = try controller()
        let engine = try LocalPlaybackEngine()
        engine.setVolume(0)
        try await engine.load(url: movie, startSeconds: 1)
        await owner.restorePreferences(engine: engine, mediaSourceID: "source")
        owner.preparing = false
        owner.sample()
        XCTAssertNil(owner.requestPictureSeek(by: .nan))
        let first = try XCTUnwrap(owner.requestPictureSeek(by: 3))
        let second = try XCTUnwrap(owner.requestPictureSeek(by: 3))
        XCTAssertEqual(try XCTUnwrap(owner.manualSeekTarget), 7, accuracy: 0.1)
        owner.requestSeek(to: 4)
        await first.value
        await second.value
        try await waitUntil { owner.manualSeekTarget == nil }
        XCTAssertEqual(engine.snapshot.seconds, 4, accuracy: 0.15)
        XCTAssertTrue(engine.snapshot.paused)
        await owner.stop()
        XCTAssertNil(owner.requestPictureSeek(by: -3))
    }

    func testManualSeekBetweenLocalEOFSampleAndCompletionKeepsCurrentEpisode() async throws {
        let (directory, movie) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = try controller()
        let engine = try LocalPlaybackEngine()
        engine.setVolume(0)
        try await engine.load(url: movie, startSeconds: 10.7)
        await owner.restorePreferences(engine: engine, mediaSourceID: "source")
        owner.preparing = false
        var intercepted = false
        var completions = 0
        owner.onNaturalCompletion = { _ in completions += 1 }
        engine.onChange = { [weak owner] in
            guard let owner else { return }
            owner.sample()
            if engine.snapshot.ended, !intercepted {
                // sample() already queued natural completion. A real seek arrives before
                // the main actor yields and authorizes this episode to finish.
                intercepted = true
                owner.requestSeek(to: 2)
            }
        }
        engine.play()
        try await waitUntil(timeout: 4) { intercepted && owner.manualSeekTarget == nil }
        XCTAssertTrue(owner.isActive)
        XCTAssertEqual(engine.snapshot.seconds, 2, accuracy: 0.2)
        XCTAssertFalse(engine.snapshot.ended)
        XCTAssertEqual(completions, 0)
        await owner.stop()
    }

    func testUnknownDurationRejectsAbsoluteAndRelativeSeeks() async throws {
        let owner = try controller()
        let engine = try LocalPlaybackEngine()
        await owner.restorePreferences(engine: engine, mediaSourceID: "source")
        owner.preparing = false
        XCTAssertEqual(owner.durationSeconds, 0)
        XCTAssertFalse(owner.canSeek)
        owner.requestSeek(.forward)
        XCTAssertNil(owner.seekFeedback)
        await owner.seek(to: 30)
        XCTAssertNil(owner.manualSeekTarget)
        XCTAssertNil(owner.errorMessage, "An unknown duration must never send a seek to zero to the decoder")
        await owner.stop()
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    private func fixture() throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let movie = directory.appendingPathComponent("episode.mkv")
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=navy:size=320x180:rate=24", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "12", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", movie.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0); process.terminationHandler = { _ in done.signal() }
        try process.run()
        guard done.wait(timeout: .now() + 30) == .success else { process.terminate(); throw LocalPlaybackError.timeout }
        guard process.terminationStatus == 0 else { throw LocalPlaybackError.noVideoFrame }
        return (directory, movie)
    }
}
