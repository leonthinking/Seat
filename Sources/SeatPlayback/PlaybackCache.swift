import CMPV
import Foundation

/// Forward packet cache only. The back buffer and decoded frames are separate.
public struct PlaybackCacheSettings: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case smart, economy, large, custom
    }

    public static let range = 64...512
    public var mode: Mode = .smart
    public var customMiB = 256
    public var extendOnStalls = true
    public var adaptiveStartup = true

    public init() {}

    public var normalized: Self {
        var result = self
        if !Self.range.contains(customMiB) { result.customMiB = Self().customMiB }
        return result
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? values.decode(Mode.self, forKey: .mode)) ?? mode
        customMiB = (try? values.decode(Int.self, forKey: .customMiB)) ?? customMiB
        extendOnStalls = (try? values.decode(Bool.self, forKey: .extendOnStalls)) ?? extendOnStalls
        adaptiveStartup = (try? values.decode(Bool.self, forKey: .adaptiveStartup)) ?? adaptiveStartup
        self = normalized
    }
}

/// One decision per fresh demux sample, while the playback clock is still
/// paused at its final starting position. No probes or additional requests.
struct PlaybackStartupBuffer {
    enum Decision { case measure, prebuffer, play }
    static let maximumWait: TimeInterval = 12
    static let progressTimeout: TimeInterval = 1.5
    private let speed: Double
    private let demand: Double
    private var baseline: (time: Double, bytes: Double)?
    private var lastGrowth: (time: Double, bytes: Double)?

    init?(bitrate: Double?, speed: Double, remaining: Double?) {
        guard let bitrate, bitrate.isFinite, bitrate > 0, PlaybackRate.allowedRange.contains(speed),
              let remaining, remaining.isFinite, remaining / speed > Self.maximumWait else { return nil }
        self.speed = speed
        demand = bitrate / 8 * speed
        guard demand.isFinite, demand > 0 else { return nil }
    }

    mutating func decide(elapsed: TimeInterval, ahead: Double?, bytes: Double?, capacity: Double?) -> Decision {
        guard elapsed.isFinite, elapsed >= 0, elapsed < Self.maximumWait,
              let ahead, ahead.isFinite, ahead >= 0, let bytes, bytes.isFinite, bytes >= 0,
              let capacity, capacity.isFinite, bytes < capacity * 0.95 else { return .play }
        let runway = ahead / speed
        guard let baseline, let previous = lastGrowth else {
            // An already primed stream should start without a sampling delay.
            guard runway < 2 else { return .play }
            self.baseline = (elapsed, bytes)
            lastGrowth = self.baseline
            return .measure
        }
        guard elapsed >= previous.time, bytes >= previous.bytes else { return .play }
        if bytes > previous.bytes { lastGrowth = (elapsed, bytes) }
        guard elapsed - previous.time < Self.progressTimeout else { return .play }
        let span = elapsed - baseline.time
        guard span >= 0.4 else { return runway >= 2 ? .play : .measure }
        // During pause, packet growth measures what the decoder receives.
        // The upstream relay may read in bursts or already have data queued.
        let supply = (bytes - baseline.bytes) / span / demand
        if supply >= 1.2 { return .play }
        // Cover two seconds of jitter plus the estimated shortfall over
        // the next 24 seconds. Long-run bandwidth deficits cannot be cached away.
        let target = min(6, 2 + max(0, 1 - supply) * 24)
        if runway >= target { return .play }
        return span >= 0.8 && bytes > baseline.bytes ? .prebuffer : .measure
    }
}

/// Sample actual payload on a monotonic clock, independent of the decoder's
/// demux loop. A blocked read must still produce a fresh zero.
struct PlaybackInputRate {
    private var previous: (bytes: UInt64, time: TimeInterval)?
    private(set) var value: Double?

    mutating func sample(at now: TimeInterval, read: () -> UInt64) {
        guard now.isFinite else { self = Self(); return }
        if let previous, now >= previous.time, now - previous.time < 0.4 { return }
        let bytes = read()
        defer { previous = (bytes, now) }
        guard let previous, bytes >= previous.bytes, now > previous.time else { value = nil; return }
        value = Double(bytes - previous.bytes) / (now - previous.time)
    }
}

/// A demuxer can already have packets beyond its last *seekable* GOP.
/// Change only the demux start for an exact recovery, never the target PTS.
struct PlaybackRecoveryWindow: Equatable, Sendable {
    let start: Double
    let end: Double
    let cacheEnd: Double

    func preroll(to target: Double) -> Double {
        guard start.isFinite, end.isFinite, cacheEnd.isFinite, target.isFinite,
              0 <= start, start < end, end < target, target <= cacheEnd else { return 0 }
        // Land just inside the index despite timestamp rounding. Bound the
        // extra decode work for stale indexes and very sparse keyframes.
        let offset = target - end + min(0.01, (end - start) / 2)
        return offset <= 12 ? offset : 0
    }
}

/// Fields come from the current decoder and its playback relay.
public struct PlaybackStatistics: Equatable, Sendable {
    public let bufferedSeconds: Double?
    public let forwardBytes: Double?
    public let capacityBytes: Double?
    let backCapacityBytes: Double?
    let recoveryWindow: PlaybackRecoveryWindow
    public internal(set) var inputBytesPerSecond: Double?
    public let mediaBitsPerSecond: Double?
    public let isAverageBitrate: Bool
    public let decoderDrops: Int?
    public let outputDrops: Int?
    public let idle: Bool
    public let reachedEnd: Bool
    public let memoryLimited: Bool
    public let extended: Bool

    init(_ sample: seat_mpv_statistics, averageBitrate: Double?, plan: PlaybackCachePlan) {
        func measurement(_ value: Double) -> Double? { value.isFinite && value >= 0 ? value : nil }
        bufferedSeconds = measurement(sample.buffered_seconds)
        forwardBytes = measurement(sample.forward_bytes)
        capacityBytes = sample.max_bytes > 0 ? measurement(sample.max_bytes) : nil
        backCapacityBytes = measurement(sample.max_back_bytes)
        recoveryWindow = PlaybackRecoveryWindow(start: sample.seekable_start, end: sample.seekable_end,
                                                cacheEnd: sample.cache_end)
        inputBytesPerSecond = sample.eof != 0 ? 0 : measurement(sample.input_bytes_per_second)
        if let video = measurement(sample.video_bps), video > 0 {
            mediaBitsPerSecond = video + (measurement(sample.audio_bps) ?? 0)
            isAverageBitrate = false
        } else {
            mediaBitsPerSecond = averageBitrate
            isAverageBitrate = true
        }
        decoderDrops = measurement(sample.decoder_drops).flatMap(Int.init(exactly:))
        outputDrops = measurement(sample.output_drops).flatMap(Int.init(exactly:))
        idle = sample.idle != 0
        reachedEnd = sample.eof != 0
        memoryLimited = plan.memoryLimited
        extended = plan.extended
    }
}

struct PlaybackCachePlan: Equatable {
    var mebibytes: Int
    var backMebibytes: Int
    var seconds: Double
    var memoryLimited: Bool
    var extended: Bool
    var bytes: Int64 { Int64(mebibytes) * 1_048_576 }
    var backBytes: Int64 { Int64(backMebibytes) * 1_048_576 }
}

struct PlaybackCachePolicy {
    enum Pressure { case normal, warning, critical }
    private var recentBitrate: Double?
    private var extendedUntil = -Double.infinity

    mutating func recordStall(at now: TimeInterval) {
        extendedUntil = now + 120
    }

    // Only use media data to estimate consumption. A fast network can fill a
    // low-bitrate film's entire buffer in a burst, then correctly read nothing.
    mutating func plan(settings: PlaybackCacheSettings, speed: Double, pressure: Pressure,
                       averageBitrate: Double?, packetBitrate: Double?, now: TimeInterval,
                       canResyncAudio: Bool = false) -> PlaybackCachePlan {
        let smart = settings.mode == .smart
        if !smart || !settings.extendOnStalls { extendedUntil = -.infinity }
        let extend = now < extendedUntil && pressure == .normal
        let rate = PlaybackRate.allowedRange.contains(speed) ? speed : 1
        let seconds = (extend ? 60.0 : 30.0) * rate
        let range = PlaybackCacheSettings.range
        let requested: Int
        var back = 16
        switch settings.mode {
        case .economy: requested = range.lowerBound
        case .large: requested = range.upperBound
        case .custom: requested = settings.normalized.customMiB
        case .smart:
            // Prefer the stable full-file average. For streams without a
            // reported length, smooth keyframe samples and round up in steps.
            if let bps = packetBitrate, bps.isFinite, bps > 0 {
                recentBitrate = (recentBitrate ?? bps) * 0.8 + bps * 0.2
            }
            let bps = averageBitrate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? recentBitrate
            let mib = (bps ?? 0) / 8 / 1_048_576 * seconds
            let bounded = min(Double(range.upperBound), max(Double(range.lowerBound), mib))
            requested = Int(ceil(bounded / 32)) * 32
            if canResyncAudio && pressure == .normal {
                // Keep compressed packets for the preceding keyframe and
                // queued audio. Allow a quarter of normal read-ahead, in
                // 8 MiB steps, independent of any temporary forward boost.
                let reserve = mib / (extend ? 8 : 4)
                back = Int(ceil(min(64, max(16, reserve)) / 8)) * 8
            }
        }
        let ceiling = pressure == .critical ? 64 : pressure == .warning ? 128 : range.upperBound
        // Manual sizes use mpv's normal time ceiling, so bytes govern read-ahead.
        return PlaybackCachePlan(mebibytes: min(requested, ceiling), backMebibytes: back,
                                 seconds: smart ? seconds : 3_600_000,
                                 memoryLimited: requested > ceiling, extended: extend)
    }
}
