import AppKit
import XCTest
@testable import SeatPlayback

final class PlaybackCacheTests: XCTestCase {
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

    @MainActor
    func testNetworkUnderrunExtendsActualReadAheadAndRecoveryKeepsPlaying() async throws {
        _ = NSApplication.shared
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: movie) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi",
                             "-i", "testsrc2=size=320x180:rate=25", "-t", "50", "-c:v", "libx264",
                             "-preset", "ultrafast", "-g", "25", "-movflags", "+faststart", movie.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let media = try Data(contentsOf: movie)
        let relay = try PlaybackPreviewRelay(.interrupt(media, afterBytes: media.count / 14))
        defer { relay.stop() }
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        try await engine.load(url: relay.url)
        engine.play()
        let stallDeadline = ContinuousClock.now + .seconds(10)
        while engine.snapshot.statistics?.extended != true && ContinuousClock.now < stallDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let stalled = engine.snapshot
        relay.resumeInput()
        XCTAssertGreaterThan(stalled.seconds, 0.5)
        XCTAssertTrue(stalled.buffering)
        XCTAssertTrue(stalled.statistics?.extended == true)
        let deadline = ContinuousClock.now + .seconds(6)
        while (engine.snapshot.seconds < stalled.seconds + 0.5 || (engine.snapshot.statistics?.bufferedSeconds ?? 0) <= 32)
                && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(engine.snapshot.failure)
        XCTAssertFalse(engine.snapshot.buffering)
        XCTAssertGreaterThan(engine.snapshot.seconds, stalled.seconds + 0.4)
        XCTAssertGreaterThan(try XCTUnwrap(engine.snapshot.statistics?.bufferedSeconds), 32)
        try await engine.load(url: movie)
        let restart = ContinuousClock.now + .seconds(3)
        while engine.snapshot.statistics == nil && ContinuousClock.now < restart {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(engine.snapshot.statistics?.extended, false)
    }

    @MainActor
    func testRealDecoderExpandsForwardBufferReportsActualLimitsAndResetsOnSeek() async throws {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi",
                             "-i", "testsrc2=size=320x180:rate=25", "-t", "36", "-c:v", "libx264",
                             "-preset", "ultrafast", "-g", "25", "-b:v", "24M", "-maxrate", "24M",
                             "-bufsize", "2M", "-x264-params", "nal-hrd=cbr", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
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
