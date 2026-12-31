import AppKit
import CMPV
import CoreVideo
import CryptoKit
import Darwin
import OpenGL.GL3

public struct LocalPlaybackTrack: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case audio, subtitle }
    public let id: Int
    public let kind: Kind
    public let title: String?
    public let language: String?
    public let codec: String?
    public let isDefault: Bool
    public let isForced: Bool
    public let isExternal: Bool
    public let channelCount: Int?

    public init(id: Int, kind: Kind, title: String? = nil, language: String? = nil,
                codec: String? = nil, isDefault: Bool = false, isForced: Bool = false,
                isExternal: Bool = false, channelCount: Int? = nil) {
        self.id = id; self.kind = kind; self.title = title; self.language = language
        self.codec = codec; self.isDefault = isDefault; self.isForced = isForced
        self.isExternal = isExternal; self.channelCount = channelCount
    }
}

public struct LocalPlaybackSnapshot: Equatable, Sendable {
    public var seconds: Double = 0
    public var duration: Double?
    public var paused = true
    public var playbackRate: Double = 1
    public var audioPitchCorrectionEnabled = true
    public var buffering = false
    public var seeking = false
    public var loaded = false
    public var ended = false
    public var failure: String?
    /// Preserve mpv's numeric error for local diagnostics. Never parse the
    /// localized display string or record raw decoder output.
    public fileprivate(set) var playbackError: LocalPlaybackError? {
        didSet { failure = playbackError?.localizedDescription }
    }
    public var videoWidth = 0
    public var videoHeight = 0
    /// Display aspect after pixel-aspect correction, filters and video-output rotation.
    public var displayAspectRatio: Double?
    public var videoCodec: String?
    public var audioCodec: String?
    public var audioSampleRate: Int?
    public var audioChannels: Int?
    public var inputBytesPerSecond: Double = 0
    public fileprivate(set) var statistics: PlaybackStatistics?
    public var audioPTS: Double?
    public var audioOutput: String?
    public var hardwareDecoder: String?
    public var chapters: [LocalPlaybackChapter] = []
    public var audioTracks: [LocalPlaybackTrack] = []
    public var subtitleTracks: [LocalPlaybackTrack] = []
    public var selectedAudioTrackID: Int?
    public var selectedSubtitleTrackID: Int?
    /// Text evidence is unavailable for image-based PGS/VobSub subtitles.
    public var subtitleText: String?
    /// Published only after every style/timing command has been acknowledged.
    public var subtitlePresentation = SubtitlePresentation()
}

public struct LocalPlaybackChapter: Identifiable, Equatable, Sendable {
    public let id: Int
    public let title: String?
    public let start: Double
}

public struct DecodedFrameEvidence: Sendable {
    public let width: Int
    public let height: Int
    public let sampleWidth: Int
    public let sampleHeight: Int
    public let sampleSHA256: String
    public let nonBlackPixelCount: Int
}

public enum LocalPlaybackError: Error, LocalizedError, Equatable {
    case invalidURL, invalidTime, unavailable, closed, superseded, timeout, decodingFailed(Int32), noVideoFrame
    case invalidTrack, subtitleTrackConflict, trackOperationInProgress, invalidSubtitle, subtitleTooLarge, invalidPlaybackRate, playbackRateOperationInProgress
    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "本地解码器仅接受应用的本机中继或本地文件地址。"
        case .invalidTime: return "播放位置必须是有效的非负时间。"
        case .unavailable: return "本地播放引擎无法初始化。"
        case .closed: return "播放器已关闭。"
        case .superseded: return "播放操作已被新的操作替代。"
        case .timeout: return "媒体加载或跳转超时，请检查连接后重试。"
        case .decodingFailed(let code): return "本地解码失败（\(code)）。"
        case .noVideoFrame: return "尚未解码出视频画面。"
        case .subtitleTrackConflict: return "此轨正在用作次字幕，请先更改次字幕。"
        case .invalidTrack: return "所选音轨或字幕已不可用，请重新选择。"
        case .trackOperationInProgress: return "正在切换音轨或字幕，请稍后重试。"
        case .invalidSubtitle: return "请选择有效的本地 SRT、ASS、SSA 或 VTT 文本字幕文件。"
        case .subtitleTooLarge: return "字幕文件不能超过 10 MB，单次播放最多添加 32 个外挂字幕。"
        case .invalidPlaybackRate: return "播放速度必须介于 0.5 倍和 2 倍之间。"
        case .playbackRateOperationInProgress: return "正在调整播放速度，请稍后重试。"
        }
    }
}

// Owns the C objects independently of the engine/view so teardown always releases the
// renderer with its GL context current, before mpv itself is terminated.
private final class MPVResources {
    var handle: OpaquePointer?
    var renderer: PlaybackRenderer?
    var subtitleDirectory: URL?
    let context: NSOpenGLContext
    init(handle: OpaquePointer, context: NSOpenGLContext) { self.handle = handle; self.context = context }
    func close() {
        guard let handle else { return }
        renderer?.cancel()
        renderer = nil
        let gl = context.cglContextObj
        if let gl { CGLLockContext(gl) }
        context.makeCurrentContext()
        seat_mpv_render_destroy(handle)
        NSOpenGLContext.clearCurrentContext()
        if let gl { CGLUnlockContext(gl) }
        seat_mpv_destroy(handle)
        self.handle = nil
        if let subtitleDirectory { try? FileManager.default.removeItem(at: subtitleDirectory) }
        subtitleDirectory = nil
    }
    deinit { close() }
}

@MainActor
public final class LocalPlaybackEngine {
    public nonisolated static var isAvailable: Bool { seat_mpv_available() != 0 }
    public private(set) var snapshot = LocalPlaybackSnapshot()
    public var onChange: (() -> Void)?
    /// While AVKit owns presentation, deliver the same decoder's frame events
    /// even when AppKit stops drawing an occluded or minimized video surface.
    public var onPictureInPictureFrame: (() -> Void)? {
        didSet {
            resources.renderer?.setPictureInPicture(onPictureInPictureFrame != nil)
            if onPictureInPictureFrame == nil { surface.needsDisplay = true }
        }
    }
    public var videoView: NSView { surface }
    /// Successful renders after an mpv FRAME notification. Explicit screenshots
    /// and view redraws without a new frame do not increase this count.
    public var renderedFrameCount: UInt64 {
        resources.handle.map { seat_mpv_rendered_frame_count($0) } ?? 0
    }
    // Internal observability for lifecycle regression tests; never waits on mpv.
    var completedWindowSwaps: UInt64 { resources.renderer?.completedWindowSwaps ?? 0 }
    var pendingTrackCommandCount: Int {
        resources.handle.map { Int(seat_mpv_pending_track_commands($0)) } ?? 0
    }
    private let resources: MPVResources
    private let surface: MPVVideoView
    private var pollTask: Task<Void, Never>?
    private var cacheSettings = PlaybackCacheSettings()
    private var cachePolicy = PlaybackCachePolicy()
    private var memoryPressure: PlaybackCachePolicy.Pressure = .normal
    private var pressureSource: DispatchSourceMemoryPressure?
    private var nextStatisticsTime = 0.0
    private var lastStatisticsTime = 0.0
    private var acceptsStatistics = false
    private var inputByteCount: (@Sendable () -> UInt64)?
    private var inputRate = PlaybackInputRate()
    private var generation: UInt64 = 0
    private var seekGeneration: UInt64 = 0
    private var restarts: UInt64 = 0
    private var stopReplies: UInt64 = 0
    private var trackOperationInProgress = false
    private var subtitleBottomInset = 0.0
    private var appliedSubtitlePosition: Double? = MediaAdjustment.subtitlePosition.initial
    private var pendingSubtitlePosition: (command: UInt64, position: Double)?
    private var appliedMirrorFilter: String? = ""
    private var playbackRateOperationInProgress = false
    private var rateClockReset: UInt64?
    private let audioRestarts = AudioOutputRestarts()
    private var outputRestartAt: TimeInterval?
    private var lastTickTime = 0.0
    private var audioBeforeBuffering: Double?
    private var outputClockReset: UInt64?
    private(set) var appliedSeekPreroll = 0.0
    private var pendingSeekPreroll: (command: UInt64, seconds: Double)?
    private var resettingClock: Bool { rateClockReset == seekGeneration || outputClockReset == seekGeneration }
    private var loading = false
    private var externalSubtitleCount = 0
    private let subtitleReader: @Sendable (URL) throws -> Data

    public convenience init() throws {
        try self.init(subtitleReader: { url in try Self.validatedSubtitleData(url: url) })
    }

    init(subtitleReader: @escaping @Sendable (URL) throws -> Data) throws {
        self.subtitleReader = subtitleReader
        var error: Int32 = 0
        guard let handle = seat_mpv_create(&error) else { throw LocalPlaybackError.unavailable }
        let attributes: [NSOpenGLPixelFormatAttribute] = [UInt32(NSOpenGLPFAOpenGLProfile), UInt32(NSOpenGLProfileVersion3_2Core), UInt32(NSOpenGLPFADoubleBuffer), UInt32(NSOpenGLPFAAccelerated), UInt32(NSOpenGLPFAColorSize), 24, UInt32(NSOpenGLPFAAlphaSize), 8, 0]
        guard let format = NSOpenGLPixelFormat(attributes: attributes), let context = NSOpenGLContext(format: format, share: nil),
              let cgl = context.cglContextObj else {
            seat_mpv_destroy(handle); throw LocalPlaybackError.unavailable
        }
        resources = MPVResources(handle: handle, context: context)
        surface = MPVVideoView(frame: NSRect(x: 0, y: 0, width: 960, height: 540), pixelFormat: format)!
        surface.wantsBestResolutionOpenGLSurface = true
        surface.openGLContext = context
        surface.resources = resources
        // Disable all user-controlled code/config and all automatic external loading.
        let options = [
            ("config", "no"), ("load-scripts", "no"), ("ytdl", "no"),
            ("autoload-files", "no"), ("sub-auto", "no"), ("audio-file-auto", "no"),
            ("access-references", "no"), ("load-unsafe-playlists", "no"),
            ("terminal", "no"), ("msg-level", "all=no"), ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"), ("osc", "no"), ("osd-level", "0"),
            // Prefer importing the decoder's IOSurface. Retain the copy path
            // for systems where renderer interop cannot be initialized.
            ("vo", "libmpv"), ("hwdec", "videotoolbox,videotoolbox-copy"), ("hwdec-software-fallback", "yes"),
            // The release SDK otherwise opens CoreAudio first and can stall the
            // video clock at startup. Keep it available for devices where the
            // AVFoundation renderer cannot initialize.
            ("ao", "avfoundation,coreaudio"),
            ("pause", "yes"), ("idle", "yes"), ("keep-open", "yes"),
            ("speed", "1"), ("audio-pitch-correction", "yes"),
            ("hr-seek", "yes"), ("network-timeout", "20"), ("cache", "yes"),
            ("cache-on-disk", "no"), ("cache-secs", "30"), ("cache-pause-initial", "no"),
            ("demuxer-max-bytes", "64MiB"), ("demuxer-max-back-bytes", "16MiB"),
            ("demuxer-lavf-o", "protocol_whitelist=[file,http,tcp,crypto]")
        ]
        for (name, value) in options + SubtitlePresentation().mpvOptions {
            guard seat_mpv_option(handle, name, value) >= 0 else { resources.close(); throw LocalPlaybackError.unavailable }
        }
        guard seat_mpv_initialize(handle) >= 0 else { resources.close(); throw LocalPlaybackError.unavailable }
        context.makeCurrentContext()
        guard seat_mpv_render_create(handle) >= 0 else { resources.close(); throw LocalPlaybackError.unavailable }
        NSOpenGLContext.clearCurrentContext()
        resources.renderer = PlaybackRenderer(handle: handle, context: cgl) { [weak self] picture in
            self?.tick()
            if picture { self?.onPictureInPictureFrame?() }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressureSource = source
        source.setEventHandler { [weak self] in
            guard let self, let event = self.pressureSource?.data else { return }
            self.updateMemoryPressure(event.contains(.critical) ? .critical :
                                      event.contains(.warning) ? .warning : .normal)
        }
        source.activate()
        // A Swift task also runs in command-line probes and async XCTest, where
        // no AppKit run loop is pumping Foundation timers.
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.tick()
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            }
        }
    }

    deinit { pressureSource?.cancel(); pollTask?.cancel(); resources.close() }

    public func updateCacheSettings(_ settings: PlaybackCacheSettings) {
        guard cacheSettings != settings.normalized else { return }
        cacheSettings = settings.normalized
        nextStatisticsTime = 0
    }

    func updateMemoryPressure(_ pressure: PlaybackCachePolicy.Pressure) {
        memoryPressure = pressure
        nextStatisticsTime = 0
    }

    private func invalidateStatistics(keepInputRate: Bool = false) {
        // An old batch can finish after a seek or replacement. The bridge
        // refuses a second batch until every old reply has been consumed.
        acceptsStatistics = false
        snapshot.statistics = nil
        snapshot.inputBytesPerSecond = 0
        if !keepInputRate { inputRate = PlaybackInputRate() }
        nextStatisticsTime = 0
    }

    private func updateStatistics(_ handle: OpaquePointer) {
        guard acceptsStatistics, snapshot.loaded, !loading, !snapshot.seeking,
              !snapshot.ended, snapshot.failure == nil else { return }
        acceptsStatistics = false
        lastStatisticsTime = ProcessInfo.processInfo.systemUptime
        let sample = seat_mpv_last_statistics(handle)
        let average = snapshot.duration.flatMap { duration -> Double? in
            let bps = sample.file_bytes * 8 / duration
            return bps.isFinite && bps > 0 ? bps : nil
        }
        var packetRate: Double?
        if sample.video_bps > 0 {
            packetRate = sample.video_bps + max(0, sample.audio_bps)
        } else if sample.buffered_seconds >= 2, sample.forward_bytes > 0 {
            packetRate = sample.forward_bytes * 8 / sample.buffered_seconds
        }
        let plan = cachePolicy.plan(settings: cacheSettings, speed: snapshot.playbackRate, pressure: memoryPressure,
                                    averageBitrate: average, packetBitrate: packetRate,
                                    now: ProcessInfo.processInfo.systemUptime, canResyncAudio: canResyncAudio)
        if sample.max_bytes != Double(plan.bytes) || sample.max_back_bytes != Double(plan.backBytes)
            || abs(sample.max_seconds - plan.seconds) > 0.001 {
            seat_mpv_set_cache_limits(handle, plan.bytes, plan.backBytes, plan.seconds)
        }
        snapshot.statistics = PlaybackStatistics(sample, averageBitrate: average, plan: plan)
    }

    public static func validate(url: URL) throws {
        guard ["http", "file"].contains(url.scheme?.lowercased() ?? ""), [url.user, url.password].allSatisfy({ $0 == nil }),
              url.fragment == nil else { throw LocalPlaybackError.invalidURL }
        if url.isFileURL {
            guard (url.host == nil || url.host == "" || url.host == "localhost"), url.path.hasPrefix("/"), url.query == nil else { throw LocalPlaybackError.invalidURL }
        } else {
            guard url.host == "127.0.0.1", let port = url.port, (1...65535).contains(port) else { throw LocalPlaybackError.invalidURL }
        }
    }

    public static func boundedTime(_ seconds: Double, duration: Double?) throws -> Double {
        guard seconds.isFinite, seconds >= 0 else { throw LocalPlaybackError.invalidTime }
        guard let duration, duration.isFinite, duration > 0 else { return seconds }
        return min(seconds, max(0, duration - 0.05))
    }

    public func load(url: URL, startSeconds: Double = 0, estimatedBitrate: Double? = nil,
                     inputByteCount: (@Sendable () -> UInt64)? = nil) async throws {
        try Self.validate(url: url)
        _ = try Self.boundedTime(startSeconds, duration: nil)
        guard let handle = resources.handle else { throw LocalPlaybackError.closed }
        generation &+= 1
        seekGeneration &+= 1
        let operation = generation
        loading = true
        self.inputByteCount = inputByteCount
        invalidateStatistics()
        cachePolicy = PlaybackCachePolicy()
        defer {
            if operation == generation {
                loading = false
                updateSubtitlePosition()
            }
        }
        snapshot.playbackError = nil
        // sub-add is genuinely asynchronous and bound to this mpv handle. End
        // all old-file commands before a new file can receive tracks from them.
        seat_mpv_abort_track_commands(handle)
        try await wait(operation: operation) { seat_mpv_pending_track_commands(handle) == 0 }
        // A replacement can interrupt a formatting batch after some properties
        // changed. Reassert the last fully acknowledged set before loading the
        // new media so partially applied options cannot leak into it.
        if snapshot.loaded {
            let clear = seat_mpv_track_command(handle, "set", "secondary-sid", "no", nil)
            try await wait(operation: operation) { try self.trackCommandCompleted(clear) }
        }
        adjustments.removeValue(forKey: .secondarySubtitle)
        try await setSubtitlePresentation(snapshot.subtitlePresentation, operation: operation)
        let stoppedBefore = stopReplies
        try check(seat_mpv_command(handle, "stop", nil, nil, nil))
        // Wait for the old file to become idle before accepting FILE_LOADED events
        // for the next load. This also makes reusing an engine deterministic.
        try await wait(operation: operation) { self.stopReplies > stoppedBefore && self.flag("idle-active") }
        let presentation = snapshot.subtitlePresentation
        let playbackRate = snapshot.playbackRate
        // A full, paused demuxer does not read again until playback consumes
        // a packet. Seed its first read from this edition, then use measured
        // data to adjust the limits independently of the startup decision.
        let initial = cachePolicy.plan(settings: cacheSettings, speed: playbackRate, pressure: memoryPressure,
                                       averageBitrate: nil, packetBitrate: estimatedBitrate,
                                       now: ProcessInfo.processInfo.systemUptime)
        seat_mpv_set_cache_limits(handle, initial.bytes, initial.backBytes, initial.seconds)
        snapshot = LocalPlaybackSnapshot()
        // mpv options belong to the engine and survive replacing its media.
        snapshot.subtitlePresentation = presentation
        snapshot.playbackRate = playbackRate
        snapshot.buffering = true
        snapshot.seeking = true
        _ = seat_mpv_set_flag(handle, "pause", 1)
        let location = url.isFileURL ? url.path : url.absoluteString
        try check(seat_mpv_command(handle, "loadfile", location, "replace", nil))
        try await wait(operation: operation) { self.snapshot.loaded }
        try await seek(to: startSeconds)
        try ensureCurrent(operation)
        // mpv retains vf when replacing a file. Rebuild a retained mirror
        // only if the new decoder requires a different input format, or a
        // replacement interrupted the previous filter acknowledgement.
        if appliedMirrorFilter != "" {
            let (_, filter) = try adjustmentOption(.mirror, value: adjustments[.mirror] ?? 0)
            if filter != appliedMirrorFilter {
                appliedMirrorFilter = nil
                let command = seat_mpv_track_command(handle, "set", "vf", filter, nil)
                try await wait(operation: operation) { try self.trackCommandCompleted(command) }
                appliedMirrorFilter = filter
                try await seek(to: startSeconds)
                try ensureCurrent(operation)
            }
        }
        pause()
        snapshot.seeking = false
        onChange?()
    }

    /// Optional, only for a metered stream about to autoplay. The caller
    /// owns play/pause intent. This never changes the clock or resumes mpv.
    public func waitForStartupBuffer(estimatedBitrate: Double?, shouldContinue: () -> Bool,
                                     onWaiting: () -> Void) async throws {
        guard inputByteCount != nil, cacheSettings.mode == .smart, cacheSettings.adaptiveStartup, memoryPressure == .normal,
              var policy = PlaybackStartupBuffer(bitrate: estimatedBitrate, speed: snapshot.playbackRate,
                                                 remaining: snapshot.duration.map { $0 - snapshot.seconds })
        else { return }
        let operation = generation, position = seekGeneration
        let start = ProcessInfo.processInfo.systemUptime
        var observed = start
        var announced = false
        nextStatisticsTime = 0
        while shouldContinue() {
            try Task.checkCancellation()
            try ensureCurrent(operation)
            guard position == seekGeneration else { throw LocalPlaybackError.superseded }
            if let error = snapshot.playbackError { throw error }
            let now = ProcessInfo.processInfo.systemUptime
            guard cacheSettings.mode == .smart, cacheSettings.adaptiveStartup, memoryPressure == .normal,
                  snapshot.loaded, snapshot.paused, !snapshot.seeking, !snapshot.ended, !loading,
                  now - start < PlaybackStartupBuffer.maximumWait,
                  now - observed < PlaybackStartupBuffer.progressTimeout else { return }
            if let stats = snapshot.statistics, lastStatisticsTime > observed {
                observed = lastStatisticsTime
                if stats.reachedEnd || stats.idle { return }
                switch policy.decide(elapsed: observed - start, ahead: stats.bufferedSeconds,
                                     bytes: stats.forwardBytes, capacity: stats.capacityBytes) {
                case .play: return
                case .measure: break
                case .prebuffer:
                    if !announced { announced = true; onWaiting() }
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    public func play() { guard let handle = resources.handle, snapshot.loaded, snapshot.failure == nil else { return }; _ = seat_mpv_set_flag(handle, "pause", 0); tick() }
    public func pause() { guard let handle = resources.handle else { return }; _ = seat_mpv_set_flag(handle, "pause", 1); tick() }
    public func setVolume(_ volume: Double, muted: Bool = false) {
        guard let handle = resources.handle, volume.isFinite else { return }
        let gain = min(1, max(0, volume))
        seat_mpv_set_audio_level(handle, gain * 100, muted || gain == 0 ? 1 : 0)
    }

    // Observations from mpv, distinct from the requested controls.
    var observedSoftwareVolume: Double { number("volume") / 100 }

    var rendererMuted: Bool? {
        guard let handle = resources.handle else { return nil }
        var value: Int32 = 0
        guard seat_mpv_flag(handle, "ao-mute", &value) >= 0 else { return nil }
        return value != 0
    }

    /// Waits for the asynchronous mpv acknowledgement and its actual observed
    /// property without blocking rendering or toggling pause. Rate belongs to
    /// this engine, survives seek/reload, and starts at 1 for a new engine.
    public func setPlaybackRate(_ rate: Double) async throws {
        try Task.checkCancellation()
        try PlaybackRate.validate(rate)
        guard let handle = resources.handle else { throw LocalPlaybackError.closed }
        guard !loading, !playbackRateOperationInProgress else { throw LocalPlaybackError.playbackRateOperationInProgress }
        playbackRateOperationInProgress = true
        defer {
            rateClockReset = nil
            playbackRateOperationInProgress = false
        }
        let operation = generation
        // libmpv's AVFoundation output queues seconds of PCM at the old rate.
        // Reset that queue at the same position, without toggling pause.
        let anchor = rateChangeAnchor(for: rate)
        if anchor != nil { rateClockReset = seekGeneration }
        let command = seat_mpv_track_command(handle, "set", "speed", String(rate), nil)
        defer { if resources.handle == handle { seat_mpv_abort_track_command(handle, command) } }
        let completion = Task { @MainActor in
            try await self.wait(operation: operation) {
                try self.trackCommandCompleted(command) && abs(self.snapshot.playbackRate - rate) < 0.0001
            }
            // A newer seek or a replacement owns the clock. Never rewind it.
            if let anchor, self.rateClockReset == self.seekGeneration,
               !self.snapshot.ended, !self.flag("eof-reached") {
                self.rateClockReset = self.seekGeneration &+ 1
                do { try await self.seek(to: anchor) }
                catch LocalPlaybackError.superseded {
                    try self.ensureCurrent(operation)
                }
            }
            self.onChange?()
        }
        try await completion.value
        try Task.checkCancellation()
    }

    private var canResyncAudio: Bool {
        snapshot.audioOutput == "avfoundation" && snapshot.selectedAudioTrackID != nil &&
            flag("seekable") && !flag("partially-seekable")
    }

    private func rateChangeAnchor(for rate: Double) -> Double? {
        guard snapshot.loaded, !snapshot.seeking, !snapshot.ended, snapshot.failure == nil,
              snapshot.playbackRate != rate, canResyncAudio,
              let duration = snapshot.duration, duration - snapshot.seconds > 0.15 else { return nil }
        return snapshot.seconds
    }

    private func checkOutputClock(previous: LocalPlaybackSnapshot, afterSeek: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastTickTime
        defer { lastTickTime = now }
        guard !loading, !afterSeek, !resettingClock, !playbackRateOperationInProgress, !trackOperationInProgress,
              previous.loaded, !previous.seeking, !previous.ended,
              snapshot.loaded, !snapshot.seeking, !snapshot.ended, snapshot.failure == nil,
              snapshot.audioOutput == "avfoundation", snapshot.audioOutput == previous.audioOutput,
              snapshot.selectedAudioTrackID != nil, snapshot.selectedAudioTrackID == previous.selectedAudioTrackID,
              snapshot.playbackRate == previous.playbackRate else {
            outputRestartAt = nil
            audioBeforeBuffering = nil
            return
        }
        // While paused audio-pts can advance even on an intact output.
        // Keep only a hint, and check for an actual jump when video resumes.
        if snapshot.paused && !previous.paused { outputRestartAt = nil }
        if audioRestarts.latest > lastTickTime { outputRestartAt = now }
        if snapshot.paused {
            audioBeforeBuffering = nil
            return
        }
        if previous.paused && outputRestartAt != nil { outputRestartAt = now }
        if snapshot.buffering {
            if !previous.buffering { audioBeforeBuffering = previous.audioPTS }
            return
        }
        // Lost output latency looks like played audio to mpv. Restore the
        // decoder at the last presented video position before it drops frames
        // to catch up. After a cache pause, the audio queue can also drain
        // while the video clock is stopped.
        // Some output resets lose only a fraction of the device queue.
        let allowance = elapsed * snapshot.playbackRate + 0.25
        // Compare each clock to itself. A user-selected audio delay is not a jump.
        let audioStart = previous.buffering ? audioBeforeBuffering : previous.audioPTS
        audioBeforeBuffering = nil
        let audioJumped: Bool
        if !previous.paused, let audioStart, let audio = snapshot.audioPTS {
            audioJumped = audio - audioStart > allowance
        } else {
            audioJumped = false
        }
        let videoJumped = snapshot.seconds - previous.seconds > allowance
        let recentRestart = outputRestartAt.map { now - $0 < 1 } ?? false
        guard (recentRestart || previous.buffering), audioJumped || videoJumped,
              !flag("seeking"), flag("seekable"), !flag("partially-seekable"),
              let duration = snapshot.duration, duration - previous.seconds > 0.15 else { return }
        outputRestartAt = nil
        let anchor = previous.seconds
        // A cache pause can end in the middle of an unindexed GOP. An
        // ordinary exact seek there reopens the source at an older keyframe.
        let preroll = previous.buffering ? (snapshot.statistics?.recoveryWindow.preroll(to: anchor) ?? 0) : 0
        let epoch = seekGeneration
        outputClockReset = epoch
        // tick() also runs while seeking. Never recurse into it, and yield to
        // a new file, an explicit seek or a rate change from the user.
        Task { @MainActor [weak self] in
            guard let self, self.outputClockReset == epoch else { return }
            self.outputClockReset = nil
            guard self.seekGeneration == epoch, !self.playbackRateOperationInProgress,
                  !self.trackOperationInProgress, !self.snapshot.ended, self.snapshot.failure == nil else { return }
            self.outputClockReset = epoch &+ 1
            defer { if self.outputClockReset == epoch &+ 1 { self.outputClockReset = nil } }
            try? await self.seek(to: anchor, demuxPreroll: preroll)
        }
    }

    public func seek(to seconds: Double) async throws {
        try await seek(to: seconds, demuxPreroll: 0)
    }

    // hr-seek-demuxer-offset applies to the entire engine.
    // Serialize the writes (including restoration) across superseding seeks.
    // Never dispatch a seek until its own value has been acknowledged.
    private func prepareSeekPreroll(_ seconds: Double, handle: OpaquePointer) throws -> Bool {
        if let pending = pendingSeekPreroll {
            var error: Int32 = 0
            guard seat_mpv_track_command_result(handle, pending.command, &error) != 0 else { return false }
            pendingSeekPreroll = nil
            if error >= 0 {
                appliedSeekPreroll = pending.seconds
            } else if pending.seconds == seconds {
                // If the optional offset was rejected, still repair the clock
                // with the default exact seek. Never inherit a failed reset.
                if appliedSeekPreroll == 0 && seconds > 0 { return true }
                try check(error)
            }
        }
        guard appliedSeekPreroll != seconds else { return true }
        let command = seat_mpv_track_command(handle, "set", "hr-seek-demuxer-offset", String(seconds), nil)
        pendingSeekPreroll = (command, seconds)
        return false
    }

    private func seek(to seconds: Double, demuxPreroll: Double) async throws {
        guard let handle = resources.handle else { throw LocalPlaybackError.closed }
        let target = try Self.boundedTime(seconds, duration: snapshot.duration)
        guard snapshot.loaded else { throw LocalPlaybackError.noVideoFrame }
        seekGeneration &+= 1
        let seekOperation = seekGeneration
        let operation = generation
        defer {
            if seekGeneration == seekOperation {
                snapshot.seeking = false
                _ = try? prepareSeekPreroll(0, handle: handle)
            }
        }
        invalidateStatistics(keepInputRate: resettingClock)
        snapshot.seeking = true
        snapshot.ended = false
        if try !prepareSeekPreroll(demuxPreroll, handle: handle) {
            try await wait(operation: operation) {
                guard self.seekGeneration == seekOperation else { throw LocalPlaybackError.superseded }
                return try self.prepareSeekPreroll(demuxPreroll, handle: handle)
            }
        }
        let restart = restarts
        let command: UInt64?
        let start = ProcessInfo.processInfo.systemUptime
        let pausedAtStart = snapshot.paused
        if resettingClock {
            // A rejected internal re-sync must not mark the whole file as failed.
            command = seat_mpv_track_command(handle, "seek", String(target), "absolute+exact", nil)
        } else {
            command = nil
            try check(seat_mpv_command(handle, "seek", String(target), "absolute+exact", nil))
        }
        defer {
            if let command, resources.handle == handle { seat_mpv_abort_track_command(handle, command) }
        }
        try await wait(operation: operation) {
            guard self.seekGeneration == seekOperation else { throw LocalPlaybackError.superseded }
            if let command {
                guard try self.trackCommandCompleted(command) else { return false }
                if self.flag("eof-reached"), !self.flag("seeking") { return true }
            }
            guard self.restarts > restart, !self.flag("seeking") else { return false }
            let actual = self.number("time-pos", fallback: -.infinity)
            if abs(actual - target) <= 0.15 { return true }
            // While resetting a live output the decoder keeps playing. AppKit
            // can deliver the first post-restart sample several frames late.
            guard command != nil, !pausedAtStart || !self.snapshot.paused else { return false }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            return actual >= target && actual <= target + elapsed * self.snapshot.playbackRate + 0.15
        }
        guard seekGeneration == seekOperation else { throw LocalPlaybackError.superseded }
        snapshot.seeking = false
        // A seek away from EOF may drain the old end event before mpv restarts.
        // At acknowledgement the observed EOF flag belongs to the new position.
        tick(afterSeek: true)
        // mpv can signal the only paused frame while snapshot.seeking is
        // still true. Re-present it once the seek has been acknowledged.
        onPictureInPictureFrame?()
    }

    private func readChapters() -> [LocalPlaybackChapter] {
        guard let handle = resources.handle else { return [] }
        return (0..<seat_mpv_chapter_count(handle)).compactMap { index in
            var entry = seat_mpv_chapter()
            guard seat_mpv_chapter_at(handle, index, &entry) != 0,
                  entry.start.isFinite, entry.start >= 0 else { return nil }
            return LocalPlaybackChapter(id: Int(index), title: entry.title.map(String.init(cString:)), start: entry.start)
        }
    }

    public private(set) var adjustments: [MediaAdjustment: Double] = [:]

    /// Reserve the bottom fraction of the video surface while controls are visible.
    /// This is transient window geometry, independent of the user's subtitle settings.
    public func setSubtitleBottomInset(_ fraction: Double) {
        // Leave space for multi-line captions even during transient very small resizes.
        subtitleBottomInset = fraction.isFinite ? min(0.65, max(0, fraction)) : 0
        updateSubtitlePosition()
    }

    private func subtitlePosition(for preferred: Double) -> Double {
        guard subtitleBottomInset > 0, let id = snapshot.selectedSubtitleTrackID,
              let codec = snapshot.subtitleTracks.first(where: { $0.id == id })?.codec else { return preferred }
        // Never displace authored ASS/SSA positions, image subtitles or unknown formats.
        switch codec.lowercased() {
        case "subrip", "srt", "text", "mov_text", "webvtt", "vtt", "microdvd", "sami", "subviewer":
            return min(preferred, 100 * (1 - subtitleBottomInset))
        default:
            return preferred
        }
    }

    private func updateSubtitlePosition() {
        guard let handle = resources.handle else { return }
        // mpv can reorder asynchronous writes. Coalesce changes while one write
        // is outstanding and take the latest geometry on the next engine tick.
        if let pending = pendingSubtitlePosition {
            var error: Int32 = 0
            guard seat_mpv_track_command_result(handle, pending.command, &error) != 0 else { return }
            pendingSubtitlePosition = nil
            appliedSubtitlePosition = error >= 0 ? pending.position : nil
        }
        guard !loading, !trackOperationInProgress, snapshot.loaded else { return }
        let position = subtitlePosition(for: adjustments[.subtitlePosition] ?? MediaAdjustment.subtitlePosition.initial)
        guard position != appliedSubtitlePosition else { return }
        pendingSubtitlePosition = (seat_mpv_track_command(handle, "set", "sub-pos", String(position), nil), position)
    }

    private var canChangeTracks: Bool {
        // A layout-only write must not reject an immediate user selection or style change.
        guard !loading, !trackOperationInProgress else { return false }
        let count = pendingTrackCommandCount
        guard count > 0 else { return true }
        guard count == 1, let pending = pendingSubtitlePosition, let handle = resources.handle else { return false }
        var error: Int32 = 0
        return seat_mpv_track_command_result(handle, pending.command, &error) == 0
    }

    private func finishTrackOperation() {
        trackOperationInProgress = false
        updateSubtitlePosition()
    }

    // hflip/vflip operate on CPU pixels. Ask mpv for the underlying layout
    // only while mirroring, preserving Main 10 and avoiding a decoder restart.
    private func adjustmentOption(_ setting: MediaAdjustment, value: Double) throws -> (String, String) {
        let (property, argument) = try setting.option(value, previous: adjustments)
        guard setting == .mirror, !argument.isEmpty, let format = string("video-dec-params/hw-pixelformat") else {
            return (property, argument)
        }
        switch format {
        case "nv12", "p010", "p210", "p410", "uyvy422", "bgra":
            return (property, "format=fmt=\(format),\(argument)")
        default:
            return (property, argument)
        }
    }

    public func adjust(_ setting: MediaAdjustment, to value: Double) async throws {
        try Task.checkCancellation()
        guard let handle = resources.handle, snapshot.loaded else { throw LocalPlaybackError.noVideoFrame }
        guard canChangeTracks else { throw LocalPlaybackError.trackOperationInProgress }
        let (property, argument) = try adjustmentOption(setting, value: value)
        if setting == .secondarySubtitle, value != 0,
           !snapshot.subtitleTracks.contains(where: { $0.id == Int(value) && $0.id != snapshot.selectedSubtitleTrackID }) {
            throw LocalPlaybackError.invalidTrack
        }
        trackOperationInProgress = true
        defer { finishTrackOperation() }
        let operation = generation
        if setting == .subtitlePosition, pendingSubtitlePosition != nil {
            try await wait(operation: operation) { self.pendingSubtitlePosition == nil }
        }
        let position = setting == .subtitlePosition ? subtitlePosition(for: value) : nil
        // If media replacement interrupts this write, restore the last accepted
        // preference on the new file even when the old reply was discarded.
        if position != nil { appliedSubtitlePosition = nil }
        if setting == .mirror { appliedMirrorFilter = nil }
        let command = seat_mpv_track_command(handle, "set", property, position.map { String($0) } ?? argument, nil)
        // Finish tracking an already submitted engine command even if the panel closes.
        let acknowledgement = Task { @MainActor in
            try await self.wait(operation: operation) { try self.trackCommandCompleted(command) }
            if let position { self.appliedSubtitlePosition = position }
            if setting == .mirror { self.appliedMirrorFilter = argument }
            self.adjustments[setting] = value
            self.onChange?()
        }
        try await acknowledgement.value
    }

    public func selectAudioTrack(id: Int) async throws {
        try await selectTrack(id: id, kind: .audio)
    }

    public func selectSubtitleTrack(id: Int?) async throws {
        if let id, adjustments[.secondarySubtitle] == Double(id) { throw LocalPlaybackError.subtitleTrackConflict }
        try await selectTrack(id: id, kind: .subtitle)
    }

    /// Applies formatting without pausing, seeking, or reloading media. Once the
    /// bounded batch is submitted, wait for its acknowledgements even if its
    /// caller cancels so the snapshot describes the actual accepted settings.
    /// Closing/replacing media still interrupts it through the generation guard.
    public func applySubtitlePresentation(_ presentation: SubtitlePresentation) async throws {
        try Task.checkCancellation()
        guard resources.handle != nil else { throw LocalPlaybackError.closed }
        guard snapshot.loaded else { throw LocalPlaybackError.noVideoFrame }
        guard canChangeTracks else { throw LocalPlaybackError.trackOperationInProgress }
        trackOperationInProgress = true
        defer { finishTrackOperation() }
        let operation = generation
        let normalized = presentation.normalized
        let completion = Task { @MainActor in
            try await self.setSubtitlePresentation(normalized, operation: operation)
            self.snapshot.subtitlePresentation = normalized
            self.onChange?()
        }
        try await completion.value
        try Task.checkCancellation()
    }

    private func setSubtitlePresentation(_ presentation: SubtitlePresentation, operation: UInt64) async throws {
        try ensureCurrent(operation)
        guard let handle = resources.handle else { throw LocalPlaybackError.closed }
        let commands = presentation.mpvOptions.map { name, value in
            seat_mpv_track_command(handle, "set", name, value, nil)
        }
        try await wait(operation: operation) {
            var allCompleted = true
            for command in commands {
                if try !self.trackCommandCompleted(command) { allCompleted = false }
            }
            return allCompleted
        }
    }

    private func selectTrack(id: Int?, kind: LocalPlaybackTrack.Kind) async throws {
        guard let handle = resources.handle else { throw LocalPlaybackError.closed }
        guard snapshot.loaded else { throw LocalPlaybackError.noVideoFrame }
        guard canChangeTracks else { throw LocalPlaybackError.trackOperationInProgress }
        let tracks = kind == .audio ? snapshot.audioTracks : snapshot.subtitleTracks
        guard (kind == .subtitle && id == nil) || tracks.contains(where: { $0.id == id }) else { throw LocalPlaybackError.invalidTrack }
        trackOperationInProgress = true
        defer { finishTrackOperation() }
        let operation = generation
        let command = seat_mpv_track_command(handle, "set", kind == .audio ? "aid" : "sid", id.map(String.init) ?? "no", nil)
        defer { if resources.handle == handle { seat_mpv_abort_track_command(handle, command) } }
        try await wait(operation: operation) {
            try self.trackCommandCompleted(command)
                && (kind == .audio ? self.snapshot.selectedAudioTrackID : self.snapshot.selectedSubtitleTrackID) == id
        }
    }

    /// The caller must obtain user approval for the local file (for example via
    /// NSOpenPanel). Copy bounded, validated text into an engine-owned directory
    /// before handing it to mpv, so later file replacement cannot change content.
    @discardableResult
    public func addExternalSubtitle(url: URL, title: String? = nil) async throws -> LocalPlaybackTrack {
        guard let handle = resources.handle else { throw LocalPlaybackError.closed }
        guard snapshot.loaded else { throw LocalPlaybackError.noVideoFrame }
        guard canChangeTracks else { throw LocalPlaybackError.trackOperationInProgress }
        guard externalSubtitleCount < 32 else { throw LocalPlaybackError.subtitleTooLarge }
        trackOperationInProgress = true
        defer { finishTrackOperation() }
        let operation = generation
        let reader = subtitleReader
        // A local selection may live on SMB or another slow file provider.
        // Keep the actual read/validation off the rendering/UI actor. Await the
        // worker even when cancelled so callers retain security scope until its
        // descriptor is closed; do not pass cancelled results to mpv.
        let data = try await Task.detached(priority: .userInitiated) {
            try reader(url)
        }.value
        try Task.checkCancellation()
        try ensureCurrent(operation)
        if resources.subtitleDirectory == nil {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatSubtitles-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            resources.subtitleDirectory = directory
        }
        guard let directory = resources.subtitleDirectory else { throw LocalPlaybackError.invalidSubtitle }
        let copy = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension.lowercased())
        guard FileManager.default.createFile(atPath: copy.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw LocalPlaybackError.invalidSubtitle }
        externalSubtitleCount += 1
        let previous = Set(snapshot.subtitleTracks.map(\.id))
        let displayTitle = String((title ?? url.deletingPathExtension().lastPathComponent)
            .filter { character in character.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) } }.prefix(200))
        // Keep cancellable file opening separate from subtitle selection. In
        // mpv 0.41, cancelling sub-add(select) while it synchronously preloads
        // the new track can leave the cancelled demuxer spinning in preload.
        // auto adds without selecting; only a completed add may be selected.
        let command = seat_mpv_track_command(handle, "sub-add", copy.path, "auto", displayTitle)
        defer { if resources.handle == handle { seat_mpv_abort_track_command(handle, command) } }
        try await wait(operation: operation) {
            try self.trackCommandCompleted(command) && self.snapshot.subtitleTracks.contains {
                !previous.contains($0.id) && $0.isExternal
            }
        }
        guard let track = snapshot.subtitleTracks.first(where: { !previous.contains($0.id) && $0.isExternal }) else { throw LocalPlaybackError.invalidTrack }
        try ensureCurrent(operation)
        let selection = seat_mpv_track_command(handle, "set", "sid", String(track.id), nil)
        defer { if resources.handle == handle { seat_mpv_abort_track_command(handle, selection) } }
        try await wait(operation: operation) {
            try self.trackCommandCompleted(selection) && self.snapshot.selectedSubtitleTrackID == track.id
        }
        return track
    }

    nonisolated public static func validatedSubtitleData(url: URL) throws -> Data {
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host), [url.user, url.password].allSatisfy({ $0 == nil }),
              url.query == nil, url.fragment == nil,
              ["srt", "ass", "ssa", "vtt"].contains(url.pathExtension.lowercased()) else { throw LocalPlaybackError.invalidSubtitle }
        // Inspect the opened descriptor, not path metadata, to prevent a file
        // replacement race from turning an approved subtitle into a pipe/device.
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw LocalPlaybackError.invalidSubtitle }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_size > 0 else { throw LocalPlaybackError.invalidSubtitle }
        let limit = 10 * 1024 * 1024
        guard attributes.st_size <= limit else { throw LocalPlaybackError.subtitleTooLarge }
        let bytes = try file.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw LocalPlaybackError.subtitleTooLarge }
        var text = String(data: bytes, encoding: .utf8)
        if text == nil, bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff]) { text = String(data: bytes, encoding: .utf16) }
        guard var text else { throw LocalPlaybackError.invalidSubtitle }
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard !text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\t" }),
              !text.contains("#EXTM3U"), !text.contains("#EXT-X-"), !text.contains("ffconcat version"), !text.contains("[playlist]") else { throw LocalPlaybackError.invalidSubtitle }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCue = text.range(of: #"(?m)^\d{1,2}:\d{2}:\d{2}[,.]\d{3}\s+-->\s+\d{1,2}:\d{2}:\d{2}[,.]\d{3}"#, options: .regularExpression) != nil
        switch url.pathExtension.lowercased() {
        case "srt":
            guard trimmed.range(of: #"^\d+[ \t]*\n\d{1,2}:\d{2}:\d{2},\d{3}\s+-->"#, options: .regularExpression) != nil, hasCue else { throw LocalPlaybackError.invalidSubtitle }
        case "vtt":
            guard trimmed.hasPrefix("WEBVTT\n") || trimmed.hasPrefix("WEBVTT "),
                  hasCue || text.range(of: #"(?m)^\d{2}:\d{2}\.\d{3}\s+-->\s+\d{2}:\d{2}\.\d{3}"#, options: .regularExpression) != nil else { throw LocalPlaybackError.invalidSubtitle }
        default:
            guard trimmed.hasPrefix("[Script Info]"), text.contains("[Events]"), text.contains("Format:"),
                  text.range(of: #"(?m)^Dialogue:\s*[^\n]+"#, options: .regularExpression) != nil else { throw LocalPlaybackError.invalidSubtitle }
        }
        return Data(text.utf8)
    }

    private func trackCommandCompleted(_ identifier: UInt64) throws -> Bool {
        guard let handle = resources.handle else { throw LocalPlaybackError.closed }
        var error: Int32 = 0
        let complete = seat_mpv_track_command_result(handle, identifier, &error) != 0
        if complete { try check(error) }
        return complete
    }

    public func shutdown() {
        generation &+= 1
        seekGeneration &+= 1
        pressureSource?.cancel()
        pressureSource = nil
        inputByteCount = nil
        invalidateStatistics()
        pollTask?.cancel(); pollTask = nil
        onChange = nil
        onPictureInPictureFrame = nil
        resources.close()
        pendingSubtitlePosition = nil
        adjustments.removeAll()
        snapshot.loaded = false
        snapshot.displayAspectRatio = nil
        snapshot.paused = true
        snapshot.buffering = false
        snapshot.seeking = false
        snapshot.chapters = []
        snapshot.audioTracks = []
        snapshot.subtitleTracks = []
        snapshot.selectedAudioTrackID = nil
        snapshot.selectedSubtitleTrackID = nil
        snapshot.subtitleText = nil
    }

    public func captureFrameEvidence() throws -> DecodedFrameEvidence {
        let (width, height, bytes) = try capturePixels()
        let nonBlack = bytes.withUnsafeBytes { (pixels: UnsafeRawBufferPointer) in
            stride(from: 0, to: pixels.count, by: 4).reduce(0) { $0 + (max(pixels[$1], pixels[$1 + 1], pixels[$1 + 2]) > 8 ? 1 : 0) }
        }
        return DecodedFrameEvidence(width: snapshot.videoWidth, height: snapshot.videoHeight, sampleWidth: width, sampleHeight: height, sampleSHA256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), nonBlackPixelCount: nonBlack)
    }

    /// Render the active decoded frame into a small independent image without
    /// capturing another app or changing the visible video surface.
    public func thumbnailImage() throws -> NSImage {
        let image = try captureImage()
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// Render only mpv's current video and subtitle tracks. SwiftUI overlays
    /// and the window's backing scale are outside this offscreen framebuffer.
    public func captureFrameImage() throws -> CGImage {
        guard !loading, !snapshot.seeking, snapshot.failure == nil else { throw LocalPlaybackError.noVideoFrame }
        let rotation = number("video-out-params/rotate")
        let size = try Self.exportSize(width: snapshot.videoWidth, height: snapshot.videoHeight,
                                       aspect: snapshot.displayAspectRatio, rotated: rotation == 90 || rotation == 270)
        return try captureImage(size: size)
    }

    /// Draw directly into a caller-owned IOSurface. The frame contains mpv's
    /// video and native subtitle tracks, never the desktop or the player UI.
    public func renderPictureInPictureFrame(in buffer: CVPixelBuffer) throws {
        guard !loading, snapshot.loaded, !snapshot.seeking, snapshot.failure == nil,
              snapshot.videoWidth > 0, snapshot.videoHeight > 0,
              let handle = resources.handle else { throw LocalPlaybackError.noVideoFrame }
        try PictureInPictureSurface.draw(buffer, context: resources.context) { framebuffer, width, height in
            try check(seat_mpv_render(handle, framebuffer, width, height, 0))
        }
    }

    static func exportSize(width: Int, height: Int, aspect: Double?, rotated: Bool) throws -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { throw LocalPlaybackError.noVideoFrame }
        let w = Double(rotated ? height : width), h = Double(rotated ? width : height)
        // mpv already reports display aspect after rotation. Expand the shorter
        // sampling axis for anamorphic video to retain the original detail.
        let ratio = aspect.flatMap { (1.0 / 4096...4096).contains($0) ? $0 : nil } ?? w / h
        let targetWidth = max(w, h * ratio), targetHeight = max(h, w / ratio)
        // Bound both texture dimensions and the RGBA readback (at most 33.75 MiB).
        let pixels = 4096 * 2160
        let scale = min(1, 4096 / max(targetWidth, targetHeight), sqrt(Double(pixels) / (targetWidth * targetHeight)))
        let outputWidth = max(1, Int((targetWidth * scale).rounded()))
        let outputHeight = min(pixels / outputWidth, max(1, Int((targetHeight * scale).rounded())))
        return (outputWidth, outputHeight)
    }

    private func captureImage(size: (width: Int, height: Int)? = nil) throws -> CGImage {
        let (width, height, bytes) = try capturePixels(size: size)
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { throw LocalPlaybackError.noVideoFrame }
        return image
    }

    private func capturePixels(size: (width: Int, height: Int)? = nil) throws -> (Int, Int, Data) {
        guard snapshot.loaded, snapshot.videoWidth > 0, snapshot.videoHeight > 0, let handle = resources.handle else { throw LocalPlaybackError.noVideoFrame }
        let scale = min(1, 320 / Double(max(snapshot.videoWidth, snapshot.videoHeight)))
        let width = size?.width ?? max(1, Int((Double(snapshot.videoWidth) * scale).rounded()))
        let height = size?.height ?? max(1, Int((Double(snapshot.videoHeight) * scale).rounded()))
        let context = resources.context
        guard let cgl = context.cglContextObj, CGLLockContext(cgl) == kCGLNoError else {
            throw LocalPlaybackError.noVideoFrame
        }
        defer { CGLUnlockContext(cgl) }
        context.makeCurrentContext()
        defer { NSOpenGLContext.clearCurrentContext() }
        var framebuffer: GLuint = 0, texture: GLuint = 0
        glGenFramebuffers(1, &framebuffer)
        glGenTextures(1, &texture)
        defer { glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0); glDeleteFramebuffers(1, &framebuffer); glDeleteTextures(1, &texture) }
        glBindTexture(GLenum(GL_TEXTURE_2D), texture)
        glTexImage2D(GLenum(GL_TEXTURE_2D), 0, GLint(GL_RGBA8), GLsizei(width), GLsizei(height), 0, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), nil)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MIN_FILTER), GLint(GL_LINEAR))
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MAG_FILTER), GLint(GL_LINEAR))
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), texture, 0)
        guard glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE) else { throw LocalPlaybackError.noVideoFrame }
        glClearColor(0, 0, 0, 1)
        glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        try check(seat_mpv_render(handle, Int32(framebuffer), Int32(width), Int32(height), 0))
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            glReadPixels(0, 0, GLsizei(width), GLsizei(height), GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), buffer.baseAddress)
        }
        guard glGetError() == GLenum(GL_NO_ERROR) else { throw LocalPlaybackError.noVideoFrame }
        return (width, height, bytes)
    }

    private func wait(operation: UInt64, until condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            try Task.checkCancellation()
            try ensureCurrent(operation)
            tick()
            if let error = snapshot.playbackError { throw error }
            if try condition() { return }
            guard ContinuousClock.now < deadline else { throw LocalPlaybackError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private func ensureCurrent(_ operation: UInt64) throws {
        guard resources.handle != nil else { throw LocalPlaybackError.closed }
        guard operation == generation else { throw LocalPlaybackError.superseded }
    }
    private func check(_ result: Int32) throws { if result < 0 { throw LocalPlaybackError.decodingFailed(result) } }
    private func number(_ property: String, fallback: Double = 0) -> Double {
        guard let handle = resources.handle else { return fallback }
        var value: Double = 0
        return seat_mpv_double(handle, property, &value) >= 0 && value.isFinite ? value : fallback
    }
    private func flag(_ property: String) -> Bool {
        guard let handle = resources.handle else { return false }
        var value: Int32 = 0
        return seat_mpv_flag(handle, property, &value) >= 0 && value != 0
    }
    private func string(_ property: String) -> String? {
        guard let handle = resources.handle, let value = seat_mpv_string(handle, property) else { return nil }
        defer { seat_mpv_free_string(value) }
        return String(cString: value)
    }
    private func drainEvents() {
        guard let handle = resources.handle else { return }
        for _ in 0..<100 {
            let event = seat_mpv_poll(handle)
            switch event.kind {
            case 0: return
            case 1: snapshot.loaded = true
            case 2: snapshot.ended = true; snapshot.paused = true
            case 3: snapshot.playbackError = .decodingFailed(event.error); snapshot.buffering = false
            case 5: restarts &+= 1
            case 6: snapshot.playbackError = .closed
            case 8: stopReplies &+= 1
            case 9: snapshot.chapters = readChapters()
            case 10: updateStatistics(handle)
            default: break
            }
        }
    }
    private func tick(afterSeek: Bool = false) {
        guard let handle = resources.handle else { return }
        let old = snapshot
        drainEvents()
        if pendingSeekPreroll != nil, !snapshot.seeking, !loading {
            _ = try? prepareSeekPreroll(0, handle: handle)
        }
        snapshot.seconds = max(0, number("time-pos", fallback: snapshot.seconds))
        let duration = number("duration")
        snapshot.duration = duration > 0 ? duration : nil
        snapshot.paused = flag("pause")
        snapshot.playbackRate = number("speed", fallback: snapshot.playbackRate)
        snapshot.audioPitchCorrectionEnabled = flag("audio-pitch-correction")
        snapshot.buffering = snapshot.failure == nil && (!snapshot.loaded || flag("paused-for-cache"))
        snapshot.ended = (!afterSeek && snapshot.ended) || flag("eof-reached")
        if snapshot.loaded, !loading, !snapshot.seeking, !snapshot.ended, snapshot.failure == nil {
            let now = ProcessInfo.processInfo.systemUptime
            if let inputByteCount {
                inputRate.sample(at: now, read: inputByteCount)
                snapshot.statistics?.inputBytesPerSecond = inputRate.value
            } else if snapshot.buffering {
                // Unmetered sources only have mpv's smoothed estimate.
                snapshot.statistics?.inputBytesPerSecond = 0
            }
            snapshot.inputBytesPerSecond = snapshot.statistics?.inputBytesPerSecond ?? 0
            if snapshot.buffering, !old.buffering, !snapshot.paused, !afterSeek, !flag("seeking"),
               cacheSettings.mode == .smart, cacheSettings.extendOnStalls {
                cachePolicy.recordStall(at: now)
                nextStatisticsTime = 0
            }
            if now >= nextStatisticsTime, seat_mpv_request_statistics(handle) != 0 {
                acceptsStatistics = true
                nextStatisticsTime = now + 0.5
            }
        } else if snapshot.ended || snapshot.failure != nil {
            snapshot.statistics?.inputBytesPerSecond = 0
            snapshot.inputBytesPerSecond = 0
        }
        snapshot.videoWidth = Int(min(32768, max(0, number("video-params/w"))))
        snapshot.videoHeight = Int(min(32768, max(0, number("video-params/h"))))
        let aspectRatio = number("video-out-params/aspect")
        let rotation = number("video-out-params/rotate")
        if snapshot.loaded && aspectRatio > 0 {
            snapshot.displayAspectRatio = rotation == 90 || rotation == 270 ? 1 / aspectRatio : aspectRatio
        } else {
            snapshot.displayAspectRatio = nil
        }
        snapshot.videoCodec = string("video-format")
        snapshot.audioCodec = string("audio-codec-name")
        snapshot.hardwareDecoder = string("hwdec-current")
        let sampleRate = number("audio-out-params/samplerate")
        snapshot.audioSampleRate = sampleRate > 0 && sampleRate <= 768000 ? Int(sampleRate) : nil
        let channels = number("audio-out-params/channel-count")
        snapshot.audioChannels = channels > 0 && channels <= 256 ? Int(channels) : nil
        let audioPTS = number("audio-pts", fallback: -1)
        snapshot.audioPTS = audioPTS >= 0 ? audioPTS : nil
        snapshot.audioOutput = string("current-ao")
        var tracks: [LocalPlaybackTrack] = []
        for index in 0..<seat_mpv_track_count(handle) {
            var track = seat_mpv_track()
            guard seat_mpv_track_at(handle, index, &track) != 0, let type = track.type else { continue }
            let name = String(cString: type)
            guard name == "audio" || name == "sub", track.id > 0, track.id <= Int.max else { continue }
            tracks.append(LocalPlaybackTrack(id: Int(track.id), kind: name == "audio" ? .audio : .subtitle,
                title: track.title.map(String.init(cString:)), language: track.language.map(String.init(cString:)),
                codec: track.codec.map(String.init(cString:)), isDefault: track.is_default != 0, isForced: track.forced != 0,
                isExternal: track.external != 0, channelCount: track.channels > 0 ? Int(track.channels) : nil))
        }
        snapshot.audioTracks = tracks.filter { $0.kind == .audio }
        snapshot.subtitleTracks = tracks.filter { $0.kind == .subtitle }
        snapshot.selectedAudioTrackID = string("aid").flatMap(Int.init)
        snapshot.selectedSubtitleTrackID = string("sid").flatMap(Int.init)
        snapshot.subtitleText = string("sub-text")
        checkOutputClock(previous: old, afterSeek: afterSeek)
        // Until the decoder restarts, time-pos and audio-pts may include
        // the old output queue. Keep the last valid clock.
        if resettingClock, !afterSeek {
            snapshot.seconds = old.seconds
            snapshot.audioPTS = old.audioPTS
            snapshot.ended = old.ended
        }
        updateSubtitlePosition()
        if old != snapshot { onChange?() }
    }
}

private final class MPVVideoView: NSOpenGLView {
    fileprivate var resources: MPVResources?
    private var visibilityObserver: NSObjectProtocol?
    override var isOpaque: Bool { true }

    // Swapping an invisible surface can block during display power changes.
    // Keep consuming real frames offscreen and repaint on reveal, even paused.
    private func updateTarget() {
        let visible = window?.occlusionState.contains(.visible) == true
        resources?.renderer?.setDrawable(visible ? convertToBacking(bounds).size : nil)
        if visible { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) { resources?.renderer?.redraw() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let visibilityObserver {
            NotificationCenter.default.removeObserver(visibilityObserver)
            self.visibilityObserver = nil
        }
        resources?.renderer?.setDrawable(nil)
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            visibilityObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateTarget() }
            }
        }
        updateTarget()
    }

    override func reshape() { super.reshape(); updateTarget() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateTarget() }

    deinit {
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
    }
}
