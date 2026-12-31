import AppKit
import XCTest
@testable import SeatPlayback

final class PlaybackCacheTests: XCTestCase {
    func testStartupScalesByConsumptionAndAvoidsWaitingOnHealthyOrPrimedStreams() throws {
        func make(_ speed: Double = 1) throws -> PlaybackStartupBuffer {
            try XCTUnwrap(PlaybackStartupBuffer(bitrate: 8_000_000, speed: speed, remaining: 900))
        }
        var fast = try make()
        XCTAssertEqual(fast.decide(elapsed: 0, ahead: 0, bytes: 0, capacity: 64e6), .measure)
        XCTAssertEqual(fast.decide(elapsed: 0.5, ahead: 0.2, bytes: 700_000, capacity: 64e6), .play)
        var primed = try make()
        XCTAssertEqual(primed.decide(elapsed: 0, ahead: 2, bytes: 200_000, capacity: 64e6), .play)
        var normal = try make()
        var double = try make(2)
        for t in [0.0, 0.5, 1.0] {
            let expected: PlaybackStartupBuffer.Decision = t == 1 ? .prebuffer : .measure
            XCTAssertEqual(normal.decide(elapsed: t, ahead: t, bytes: t * 1e6, capacity: 64e6), expected)
            XCTAssertEqual(double.decide(elapsed: t, ahead: t, bytes: t * 1e6, capacity: 64e6), expected)
        }
        XCTAssertEqual(normal.decide(elapsed: 2, ahead: 2, bytes: 2e6, capacity: 64e6), .play)
        XCTAssertEqual(double.decide(elapsed: 2, ahead: 2, bytes: 2e6, capacity: 64e6), .prebuffer)
        XCTAssertEqual(double.decide(elapsed: 3, ahead: 12, bytes: 3e6, capacity: 64e6), .play)

        var weak = try make()
        XCTAssertEqual(weak.decide(elapsed: 0, ahead: 0, bytes: 0, capacity: 64e6), .measure)
        XCTAssertEqual(weak.decide(elapsed: 1, ahead: 0, bytes: 900_000, capacity: 64e6), .prebuffer)
        XCTAssertEqual(weak.decide(elapsed: 2, ahead: 4.3, bytes: 1.8e6, capacity: 64e6), .prebuffer)
        XCTAssertEqual(weak.decide(elapsed: 3, ahead: 4.5, bytes: 2.7e6, capacity: 64e6), .play)
    }

    func testStartupHasBoundedWaitForStaleMissingAndDiscontinuousPackets() throws {
        for bad in [nil, 0, -1, .nan, .infinity] as [Double?] {
            XCTAssertNil(PlaybackStartupBuffer(bitrate: bad, speed: 1, remaining: 120))
            XCTAssertNil(PlaybackStartupBuffer(bitrate: 24e6, speed: 1, remaining: bad))
        }
        XCTAssertNil(PlaybackStartupBuffer(bitrate: 24e6, speed: 2, remaining: 24))
        XCTAssertNil(PlaybackStartupBuffer(bitrate: 24e6, speed: .nan, remaining: 120))
        var policy = try XCTUnwrap(PlaybackStartupBuffer(bitrate: 24e6, speed: 1, remaining: 900))
        XCTAssertEqual(policy.decide(elapsed: 0, ahead: 0, bytes: 1e6, capacity: 64e6), .measure)
        for bad in [nil, -1, .nan, .infinity] as [Double?] {
            var missing = policy
            XCTAssertEqual(missing.decide(elapsed: 1, ahead: bad, bytes: 2e6, capacity: 64e6), .play)
            XCTAssertEqual(missing.decide(elapsed: 1, ahead: 0, bytes: bad, capacity: 64e6), .play)
            XCTAssertEqual(missing.decide(elapsed: 1, ahead: 0, bytes: 2e6, capacity: bad), .play)
        }
        var stalled = policy
        XCTAssertEqual(stalled.decide(elapsed: 1.5, ahead: 0, bytes: 1e6, capacity: 64e6), .play)
        var reset = policy
        XCTAssertEqual(reset.decide(elapsed: 1, ahead: 0, bytes: 999_999, capacity: 64e6), .play)
        var full = policy
        XCTAssertEqual(full.decide(elapsed: 1, ahead: 0, bytes: 1.95e6, capacity: 2e6), .play)
        for t in 1...11 {
            XCTAssertEqual(policy.decide(elapsed: Double(t), ahead: 0,
                                         bytes: Double(t + 1) * 1e6, capacity: 64e6), .prebuffer)
        }
        XCTAssertEqual(policy.decide(elapsed: 12, ahead: 0, bytes: 13e6, capacity: 64e6), .play)
    }

    func testRecoveryUsesOnlyTheIndexedPartOfOneBufferedWindow() {
        let window = PlaybackRecoveryWindow(start: 1, end: 8.95, cacheEnd: 15)
        for target in [9.001, 9.5, 11.75, 15] {
            let start = target - window.preroll(to: target)
            XCTAssertGreaterThan(start, window.start)
            XCTAssertLessThan(start, window.end)
        }
        for target in [0, 1, 8.95, 15.01, .infinity, .nan] {
            XCTAssertEqual(window.preroll(to: target), 0)
        }
        for invalid in [PlaybackRecoveryWindow(start: -1, end: -1, cacheEnd: -1),
                        .init(start: 1, end: 1, cacheEnd: 10),
                        .init(start: 5, end: 2, cacheEnd: 10),
                        .init(start: 1, end: .nan, cacheEnd: 10),
                        .init(start: 1, end: 2, cacheEnd: .infinity)] {
            XCTAssertEqual(invalid.preroll(to: 9), 0)
        }
        let distant = PlaybackRecoveryWindow(start: 0, end: 1, cacheEnd: 30)
        XCTAssertEqual(distant.preroll(to: 20), 0)
    }

    func testPlaybackReadRateUsesRealTimeAndExpiresWithoutAnotherPacket() {
        var rate = PlaybackInputRate()
        rate.sample(at: 10) { 4_000_000 }
        XCTAssertNil(rate.value)
        rate.sample(at: 10.02) { XCTFail("Do not sample on every frame"); return 4_000_000 }
        rate.sample(at: 10.5) { 7_000_000 }
        XCTAssertEqual(rate.value, 6_000_000)
        rate.sample(at: 11) { 7_000_000 }
        XCTAssertEqual(rate.value, 0)
        rate.sample(at: 20) { 7_000_000 }
        XCTAssertEqual(rate.value, 0)
        rate.sample(at: 20.5) { 10_000_000 }
        XCTAssertEqual(rate.value, 6_000_000)
        rate.sample(at: 21) { 25 }
        XCTAssertNil(rate.value, "A reset counter must not wrap into a huge speed")
        rate.sample(at: 5) { 30 }
        XCTAssertNil(rate.value)
        rate.sample(at: 6) { 40 }
        XCTAssertEqual(rate.value, 10)
    }

    func testSmartCacheTargetsPlaybackTimeAndBoundsMissingOrExtremeInputs() {
        var policy = PlaybackCachePolicy()
        func plan(_ bps: Double?, _ speed: Double = 1, packet: Double? = nil) -> PlaybackCachePlan {
            policy.plan(settings: .init(), speed: speed, pressure: .normal, averageBitrate: bps,
                        packetBitrate: packet, now: 0)
        }
        XCTAssertEqual(plan(nil).mebibytes, 64)
        XCTAssertEqual(plan(.nan, .infinity, packet: -.infinity).mebibytes, 64)
        XCTAssertEqual(plan(8e6).mebibytes, 64)
        XCTAssertEqual(plan(80e6).mebibytes, 288)
        XCTAssertEqual(plan(80e6, 0.5).seconds, 15)
        XCTAssertEqual(plan(80e6, 0.5).mebibytes, 160)
        XCTAssertEqual(plan(80e6, 2).seconds, 60)
        XCTAssertEqual(plan(80e6, 2).mebibytes, 512)
        XCTAssertEqual(plan(.greatestFiniteMagnitude, 2).mebibytes, 512)
        XCTAssertEqual(plan(nil, packet: 80e6).mebibytes, 288)
        XCTAssertEqual(plan(nil, packet: 0).mebibytes, 288)
        XCTAssertEqual(plan(8e6, packet: 100e6).mebibytes, 64)
    }

    func testSmartAudioRecoveryReserveIsBoundedAndDoesNotReduceReadAhead() {
        var policy = PlaybackCachePolicy()
        var settings = PlaybackCacheSettings()
        func plan(_ bps: Double?, _ pressure: PlaybackCachePolicy.Pressure = .normal,
                  resync: Bool = true) -> PlaybackCachePlan {
            policy.plan(settings: settings, speed: 1, pressure: pressure, averageBitrate: bps,
                        packetBitrate: nil, now: 100, canResyncAudio: resync)
        }
        XCTAssertEqual(plan(nil).backMebibytes, 16)
        XCTAssertEqual(plan(8e6).backMebibytes, 16)
        XCTAssertEqual(plan(28e6, resync: false).backMebibytes, 16)
        XCTAssertEqual(plan(28e6).mebibytes, 128)
        XCTAssertEqual(plan(28e6).backMebibytes, 32)
        XCTAssertEqual(plan(110e6).backMebibytes, 64)
        XCTAssertEqual(plan(.greatestFiniteMagnitude).backMebibytes, 64)
        policy.recordStall(at: 90)
        XCTAssertTrue(plan(28e6).extended)
        XCTAssertEqual(plan(28e6).backMebibytes, 32)
        XCTAssertEqual(plan(28e6, .warning).backMebibytes, 16)
        XCTAssertEqual(plan(28e6, .critical).backMebibytes, 16)
        for mode in [PlaybackCacheSettings.Mode.economy, .custom, .large] {
            settings.mode = mode
            XCTAssertEqual(plan(28e6).backMebibytes, 16)
        }
    }

    func testStallBoostExpiresAndPressureOverridesBothSmartAndManualBudgets() {
        var policy = PlaybackCachePolicy()
        var settings = PlaybackCacheSettings()
        func plan(_ now: Double, _ pressure: PlaybackCachePolicy.Pressure = .normal) -> PlaybackCachePlan {
            policy.plan(settings: settings, speed: 1.5, pressure: pressure, averageBitrate: 32e6,
                        packetBitrate: nil, now: now)
        }
        XCTAssertEqual(plan(0).seconds, 45)
        policy.recordStall(at: 10)
        XCTAssertEqual(plan(11).seconds, 90)
        XCTAssertEqual(plan(11).mebibytes, 352)
        XCTAssertEqual(plan(12, .warning).mebibytes, 128)
        XCTAssertTrue(plan(12, .warning).memoryLimited)
        XCTAssertFalse(plan(13, .critical).extended)
        XCTAssertEqual(plan(13, .critical).mebibytes, 64)
        XCTAssertTrue(plan(129).extended)
        XCTAssertEqual(plan(130).seconds, 45)
        policy.recordStall(at: 135)
        settings.extendOnStalls = false
        XCTAssertFalse(plan(140).extended)
        settings.extendOnStalls = true
        XCTAssertFalse(plan(141).extended)
        settings.mode = .large
        XCTAssertEqual(plan(142).mebibytes, 512)
        XCTAssertEqual(plan(143, .critical).mebibytes, 64)
        settings.mode = .economy
        XCTAssertEqual(plan(144).mebibytes, 64)
        settings.mode = .custom
        settings.customMiB = 192
        XCTAssertEqual(plan(145).mebibytes, 192)
        settings.customMiB = Int.max
        XCTAssertEqual(plan(146).mebibytes, 256)
    }

    private func streamingFixture() throws -> URL {
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        addTeardownBlock { try? FileManager.default.removeItem(at: movie) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi",
                             "-i", "testsrc2=size=320x180:rate=25", "-t", "50", "-c:v", "libx264",
                             "-preset", "ultrafast", "-g", "25", "-movflags", "+faststart", movie.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return movie
    }

    @MainActor
    func testStartupBypassesFixedLimitsOptOutPressureAndUnmeteredPlayback() async throws {
        _ = NSApplication.shared
        let movie = try streamingFixture()
        let media = try Data(contentsOf: movie)
        let relay = try PlaybackPreviewRelay(.interrupt(media, afterBytes: media.count / 14))
        defer { relay.stop() }
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        func expectBypass() async throws {
            try await engine.waitForStartupBuffer(estimatedBitrate: 8e6, shouldContinue: {
                XCTFail("An ineligible source should not enter the startup loop")
                return false
            }, onWaiting: { XCTFail("Unexpected startup wait") })
            XCTAssertTrue(engine.snapshot.paused)
        }
        try await engine.load(url: movie)
        try await expectBypass()
        try await engine.load(url: relay.url, inputByteCount: { relay.sentMediaBytes })
        for mode in PlaybackCacheSettings.Mode.allCases {
            var settings = PlaybackCacheSettings()
            settings.mode = mode
            settings.adaptiveStartup = mode != .smart
            engine.updateCacheSettings(settings)
            try await expectBypass()
        }
        engine.updateCacheSettings(.init())
        engine.updateMemoryPressure(.warning)
        try await expectBypass()
        engine.updateMemoryPressure(.critical)
        try await expectBypass()
    }

    @MainActor
    func testNetworkUnderrunExtendsActualReadAheadAndRecoveryKeepsPlaying() async throws {
        _ = NSApplication.shared
        let movie = try streamingFixture()
        let media = try Data(contentsOf: movie)
        let relay = try PlaybackPreviewRelay(.interrupt(media, afterBytes: media.count / 14))
        defer { relay.stop() }
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        try await engine.load(url: relay.url, inputByteCount: { relay.sentMediaBytes })
        engine.play()
        let stallDeadline = ContinuousClock.now + .seconds(10)
        while engine.snapshot.statistics?.extended != true && ContinuousClock.now < stallDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let stalled = engine.snapshot
        XCTAssertGreaterThan(stalled.seconds, 0.5)
        XCTAssertTrue(stalled.buffering)
        XCTAssertTrue(stalled.statistics?.extended == true)
        XCTAssertEqual(stalled.statistics?.inputBytesPerSecond, 0)
        XCTAssertEqual(stalled.inputBytesPerSecond, 0)
        relay.resumeInput()
        let deadline = ContinuousClock.now + .seconds(6)
        var recoveredRate = false
        while (!recoveredRate || engine.snapshot.seconds < stalled.seconds + 0.5 || (engine.snapshot.statistics?.bufferedSeconds ?? 0) <= 32)
                && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
            if let speed = engine.snapshot.statistics?.inputBytesPerSecond, speed > 0 {
                XCTAssertEqual(speed, engine.snapshot.inputBytesPerSecond)
                recoveredRate = true
            }
        }
        XCTAssertTrue(recoveredRate)
        XCTAssertNil(engine.snapshot.failure)
        XCTAssertFalse(engine.snapshot.buffering)
        XCTAssertGreaterThan(engine.snapshot.seconds, stalled.seconds + 0.4)
        XCTAssertGreaterThan(try XCTUnwrap(engine.snapshot.statistics?.bufferedSeconds), 32)
        try await engine.load(url: movie)
        XCTAssertEqual(engine.snapshot.inputBytesPerSecond, 0)
        let restart = ContinuousClock.now + .seconds(3)
        while engine.snapshot.statistics == nil && ContinuousClock.now < restart {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(engine.snapshot.statistics?.extended, false)
    }

    private func constantBitrateFixture(withAudio: Bool) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let audio = withAudio ? ["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-c:a", "aac"] : []
        process.arguments = ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi",
                             "-i", "testsrc2=size=320x180:rate=25"] + audio +
                            ["-t", withAudio ? "8" : "36", "-c:v", "libx264",
                             "-preset", "ultrafast", "-g", "25", "-b:v", "24M", "-maxrate", "24M",
                             "-bufsize", "2M", "-x264-params", "nal-hrd=cbr", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return file
    }

    @MainActor
    func testDecoderConfirmsAudioRecoveryReserveAndReleasesItUnderPressure() async throws {
        _ = NSApplication.shared
        let file = try constantBitrateFixture(withAudio: true)
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0, muted: true)
        try await engine.load(url: file)
        engine.play()
        func expectLimits(_ forward: Double, _ back: Double) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                if let stats = engine.snapshot.statistics, stats.capacityBytes == forward * 1_048_576,
                   stats.backCapacityBytes == back * 1_048_576 { return }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail("Missing readback from decoder. Last sample \(String(describing: engine.snapshot.statistics))")
        }
        try await expectLimits(96, 24)
        engine.pause()
        engine.updateMemoryPressure(.warning)
        try await expectLimits(96, 16)
        engine.updateMemoryPressure(.normal)
        try await expectLimits(96, 24)
        var fixed = PlaybackCacheSettings()
        fixed.mode = .economy
        engine.updateCacheSettings(fixed)
        try await expectLimits(64, 16)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertNil(engine.snapshot.failure)
    }

    @MainActor
    func testRealDecoderExpandsForwardBufferReportsActualLimitsAndResetsOnSeek() async throws {
        _ = NSApplication.shared
        let file = try constantBitrateFixture(withAudio: false)
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        let mib = 1_048_576.0
        func waitFor(_ condition: (PlaybackStatistics) -> Bool) async throws -> PlaybackStatistics {
            let deadline = ContinuousClock.now + .seconds(6)
            while ContinuousClock.now < deadline {
                if let stats = engine.snapshot.statistics, condition(stats) { return stats }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail("Missing live sample. Last values \(String(describing: engine.snapshot.statistics))")
            throw LocalPlaybackError.timeout
        }
        try await engine.load(url: file)
        // A full, paused demuxer rechecks the new limit on the next actual
        // packet read. A settings change must never force a seek or unpause.
        _ = try await waitFor { $0.capacityBytes == 96 * mib }
        XCTAssertTrue(engine.snapshot.paused)
        engine.play()
        let filled = try await waitFor {
            $0.capacityBytes == 96 * mib && ($0.forwardBytes ?? 0) > 64 * mib && ($0.bufferedSeconds ?? 0) >= 29
        }
        XCTAssertLessThan(try XCTUnwrap(filled.bufferedSeconds), 33)
        XCTAssertEqual(try XCTUnwrap(filled.mediaBitsPerSecond), 24e6, accuracy: 2e6)
        XCTAssertNil(engine.snapshot.audioPTS, "A video-only source has no audio clock")
        XCTAssertNotNil(filled.inputBytesPerSecond)
        XCTAssertEqual(filled.decoderDrops, 0)
        XCTAssertEqual(filled.outputDrops, 0)
        try await engine.setPlaybackRate(2)
        _ = try await waitFor { $0.capacityBytes == 192 * mib && $0.reachedEnd }
        engine.pause()
        let pausedPosition = engine.snapshot.seconds
        engine.updateMemoryPressure(.critical)
        _ = try await waitFor { $0.capacityBytes == 64 * mib && $0.memoryLimited }
        engine.updateMemoryPressure(.normal)
        var custom = PlaybackCacheSettings()
        custom.mode = .custom
        custom.customMiB = 160
        engine.updateCacheSettings(custom)
        _ = try await waitFor { $0.capacityBytes == 160 * mib && !$0.memoryLimited }
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, pausedPosition, accuracy: 0.2)
        try await engine.seek(to: 31)
        XCTAssertNil(engine.snapshot.statistics)
        _ = try await waitFor { ($0.bufferedSeconds ?? 99) < 6 && $0.reachedEnd }
        engine.play()
        _ = try await waitFor { ($0.bufferedSeconds ?? 99) < 4 && !$0.isAverageBitrate }
        engine.pause()
        XCTAssertFalse(engine.snapshot.statistics?.extended ?? true)
        XCTAssertNil(engine.snapshot.failure)
        // Compare the two budgets on the same CBR stream before consuming
        // any packets. Each fresh load must use only the current settings.
        try await engine.setPlaybackRate(1)
        var economy = PlaybackCacheSettings()
        economy.mode = .economy
        engine.updateCacheSettings(economy)
        try await engine.load(url: file, estimatedBitrate: 24e6)
        let baseline = try await waitFor {
            $0.capacityBytes == 64 * mib && ($0.forwardBytes ?? 0) >= 63 * mib && $0.idle
        }
        let baselineSeconds = try XCTUnwrap(baseline.bufferedSeconds)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertTrue((20...24).contains(baselineSeconds))
        engine.updateCacheSettings(.init())
        try await engine.load(url: file, estimatedBitrate: 24e6)
        let smart = try await waitFor {
            $0.capacityBytes == 96 * mib && ($0.forwardBytes ?? 0) > 64 * mib && $0.idle
        }
        let smartSeconds = try XCTUnwrap(smart.bufferedSeconds)
        print(String(format: "24 Mbps read-ahead in seconds, 64 MiB %.2f, smart %.2f", baselineSeconds, smartSeconds))
        XCTAssertGreaterThan(smartSeconds - baselineSeconds, 6)
        XCTAssertTrue(engine.snapshot.paused)
        engine.shutdown()
        XCTAssertNil(engine.snapshot.statistics)
    }
}
