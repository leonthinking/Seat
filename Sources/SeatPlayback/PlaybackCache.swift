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
        self = normalized
    }
}

/// All fields come from the current decoder, never from an address or a server log.
public struct PlaybackStatistics: Equatable, Sendable {
    public let bufferedSeconds: Double?
    public let forwardBytes: Double?
    public let capacityBytes: Double?
    public let inputBytesPerSecond: Double?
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
        inputBytesPerSecond = measurement(sample.input_bytes_per_second)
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
    var seconds: Double
    var memoryLimited: Bool
    var extended: Bool
    var bytes: Int64 { Int64(mebibytes) * 1_048_576 }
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
                       averageBitrate: Double?, packetBitrate: Double?, now: TimeInterval) -> PlaybackCachePlan {
        let smart = settings.mode == .smart
        if !smart || !settings.extendOnStalls { extendedUntil = -.infinity }
        let extend = now < extendedUntil && pressure == .normal
        let rate = PlaybackRate.allowedRange.contains(speed) ? speed : 1
        let seconds = (extend ? 60.0 : 30.0) * rate
        let range = PlaybackCacheSettings.range
        let requested: Int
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
        }
        let ceiling = pressure == .critical ? 64 : pressure == .warning ? 128 : range.upperBound
        // Manual sizes use mpv's normal time ceiling, so bytes govern read-ahead.
        return PlaybackCachePlan(mebibytes: min(requested, ceiling), seconds: smart ? seconds : 3_600_000,
                                 memoryLimited: requested > ceiling, extended: extend)
    }
}
