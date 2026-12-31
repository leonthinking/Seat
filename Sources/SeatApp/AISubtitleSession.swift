import Combine
import Foundation
import SeatPlayback

/// Only the currently selected streams participate. A new controller and
/// session are created for each episode, even in a reused player window.
struct AISubtitleFrame {
    let seconds: Double
    var duration: Double?
    var audio: LocalPlaybackTrack?
    var subtitle: LocalPlaybackTrack?
    var serverTag: String?
    var text: String?
    var bitmap = false
    var delay: Double = 0
}

struct AISubtitleSelection: Equatable {
    var transcribe = false
    var preferTinyASR: Bool
    var translate: Bool
    private var subtitleSource: CaptionLanguage?
    private var audioSource: CaptionLanguage?
    var source: CaptionLanguage? {
        get { transcribe ? audioSource : subtitleSource }
        set {
            if transcribe { audioSource = newValue } else { subtitleSource = newValue }
        }
    }
    var target: CaptionLanguage
    var preferQuality: Bool

    var enabled: Bool { transcribe || translate }

    init(defaults: ApplicationPreferences) {
        let options = defaults.aiSubtitles
        preferTinyASR = options.preferTinyASR
        translate = options.translateByDefault
        target = options.destination(preferred: defaults.preferredSubtitleLanguage)
        preferQuality = options.preferQuality
    }
}

struct SubtitleTranslationRequest: Equatable, Identifiable {
    let id = UUID()
    let pair: SubtitleLanguagePair
    let text: String
}

/// Read ahead by a bounded amount. The overlap gives the recognizer a little
/// context on either side, but each instant belongs to just one output window.
struct SubtitleSpeechWindow: Equatable, Sendable {
    let initial: Bool
    let start: Double
    let end: Double
    let readStart: Double
    let readDuration: Double

    init?(position: Double, nextStart: Double?, duration: Double?) {
        guard position.isFinite, position >= 0, position < 1_000_000_000 else { return nil }
        let start = max(nextStart ?? 0, floor(position))
        guard start <= position + 8 else { return nil }
        let limit = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? .infinity
        // After a seek we may start in the middle of a sentence. Trade a few
        // seconds of lookahead for its beginning, still reading at most 20 s.
        initial = nextStart == nil
        readStart = max(0, start - (initial ? 4 : 1))
        let end = min(start + 18, readStart + 19, limit)
        guard position < limit, end > start + 0.01 else { return nil }
        self.start = start
        self.end = end
        readDuration = min(end + 1, limit) - readStart
    }

    func absolute(_ results: [LocalSubtitleSpeech.Cue]) -> [LocalSubtitleSpeech.Cue] {
        results.compactMap { cue in
            guard cue.start.isFinite, cue.end.isFinite, !cue.text.isEmpty else { return nil }
            let from = max(start, readStart + cue.start)
            let to = min(end, readStart + cue.end)
            return to > from ? .init(start: from, end: to, text: cue.text) : nil
        }
    }
}

struct SubtitleSpeechRequest: Sendable {
    let language: CaptionLanguage
    let preferTinyASR: Bool

    enum Engine { case tiny, system }

    func engine(
        tiny: (CaptionLanguage) async -> LocalSubtitleSpeech.Availability = { await TinySubtitleSpeech.shared.availability($0) },
        system: (Locale) async -> LocalSubtitleSpeech.Availability = { await SubtitleResourceCheck.speech($0) }
    ) async throws -> Engine {
        if preferTinyASR, await tiny(language) == .installed { return .tiny }
        switch await system(language.speechLocale) {
        case .installed: return .system
        case .unsupported: throw LocalSubtitleSpeech.Failure.unsupported
        case .unavailable: throw LocalSubtitleSpeech.Failure.unavailable
        case .downloadable: throw LocalSubtitleSpeech.Failure.needsModel
        case .downloading: throw LocalSubtitleSpeech.Failure.downloading
        }
    }
}

@MainActor
final class AISubtitleSession: ObservableObject {
    typealias Recognize = @Sendable (URL, Int, SubtitleSpeechWindow, SubtitleSpeechRequest) async throws -> [LocalSubtitleSpeech.Cue]
    typealias CheckTranslation = @Sendable (SubtitleLanguagePair) async -> SubtitleLanguagePair.Availability

    @Published private(set) var selection: AISubtitleSelection
    @Published private(set) var speechText: String?
    @Published private(set) var translatedText: String?
    @Published private(set) var translationRequest: SubtitleTranslationRequest?
    @Published private(set) var speechProblem: String?
    @Published private(set) var translationProblem: String?
    @Published private(set) var preparingSpeech = false

    let fallback: CaptionLanguage
    private let recognize: Recognize
    private let checkTranslation: CheckTranslation
    private var mediaURL: URL?
    private var frame: AISubtitleFrame?
    private var closed = false
    private var epoch: UInt64 = 0

    private var speechTask: Task<Void, Never>?
    private var packObserver: AnyCancellable?
    private var cues: [LocalSubtitleSpeech.Cue] = []
    private var nextWindowStart: Double?
    private var failedWindows = 0
    private var canResumeSpeech = false
    private var waitingForSpeechModel = false
    private var translationCheck: Task<Void, Never>?
    private var checkedPair: SubtitleLanguagePair?
    private var translationAvailability: SubtitleLanguagePair.Availability?
    private var currentText: String?
    private var translated = [String: String]()
    private var lastTag: String?
    private var lastServerTag: String?
    private var declared = CaptionSource.untagged

    init(defaults: ApplicationPreferences,
         recognize: @escaping Recognize = {
             try await AISubtitleSession.recognizeAudio($0, trackID: $1, window: $2, request: $3)
         },
         checkTranslation: @escaping CheckTranslation = { await $0.availability() }) {
        selection = AISubtitleSelection(defaults: defaults)
        fallback = defaults.aiSubtitles.fallbackLanguage
        self.recognize = recognize
        self.checkTranslation = checkTranslation
        packObserver = TinySpeechDownloads.shared.installed.sink { [weak self] pack in
            self?.speechPackInstalled(pack)
        }
    }

    deinit {
        speechTask?.cancel()
        translationCheck?.cancel()
    }

    /// The URL comes from the same file/loopback stream used by the decoder.
    /// Never retain a server playback plan or put a URL in visible status.
    func attach(to url: URL?) {
        guard !closed else { return }
        suspend()
        mediaURL = url
    }

    func configure(_ value: AISubtitleSelection) {
        guard !closed, value != selection else { return }
        let restartSpeech = selection.transcribe != value.transcribe || selection.source != value.source
            || selection.preferTinyASR != value.preferTinyASR
        selection = value
        if !value.enabled { suspend(); return }
        resetTranslation()
        if restartSpeech { resetSpeech() }
        render()
    }

    func disable() {
        var next = selection
        next.transcribe = false
        next.translate = false
        configure(next)
    }

    func retry() {
        guard !closed else { return }
        if speechProblem != nil { resetSpeech() }
        resetTranslation()
        render()
    }

    func speechPackInstalled(_ pack: TinySpeechAsset) {
        guard !closed, selection.transcribe, selection.preferTinyASR, frame != nil,
              let language = selection.source ?? declared.resolved(fallback: fallback),
              TinySpeechAsset.pack(for: language) == pack else { return }
        resetSpeech()
        resetTranslation()
        render()
    }

    /// Opening the language panel after installing resources in System Settings
    /// can unblock this session without clearing a working translation.
    func resourcesReady(speech: Bool, translation: Bool) {
        if speech, waitingForSpeechModel {
            retry()
        } else if translation, translationAvailability == .downloadable {
            resetTranslation()
            render()
        }
    }

    func suspend() {
        guard frame != nil || speechTask != nil || translationCheck != nil else { return }
        frame = nil
        resetSpeech()
        resetTranslation()
    }

    func stop() {
        closed = true
        mediaURL = nil
        suspend()
    }

    func consume(_ next: AISubtitleFrame) {
        guard !closed else { return }
        guard next.seconds.isFinite, next.seconds >= 0 else { suspend(); return }
        if let old = frame, selection.enabled {
            let jump = next.seconds < old.seconds - 0.25 || next.seconds > old.seconds + 3
            let sourceChanged = selection.transcribe
                ? old.audio != next.audio
                : (old.subtitle != next.subtitle || old.serverTag != next.serverTag || old.bitmap != next.bitmap)
            if jump || sourceChanged || old.delay != next.delay {
                resetSpeech()
                resetTranslation()
            }
        }
        frame = next
        render()
    }

    /// Native translation completes asynchronously. Never display a result for
    /// a previous cue, including an identical sentence after a seek.
    func finish(_ request: SubtitleTranslationRequest, result: String?) {
        guard !closed, request == translationRequest else { return }
        translationRequest = nil
        guard let result = result?.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty else {
            translationProblem = "这句未能翻译。下一句会自动继续。"
            return
        }
        if translated.count >= 128 { translated.removeAll(keepingCapacity: true) }
        translated[request.text] = result
        translatedText = result
    }

    private func render() {
        guard let frame, selection.enabled else { return }
        let track = selection.transcribe ? frame.audio : frame.subtitle
        let serverTag = selection.transcribe ? nil : frame.serverTag
        if lastTag != track?.language || lastServerTag != serverTag {
            lastTag = track?.language
            lastServerTag = serverTag
            declared = CaptionSource(track: lastTag, server: serverTag)
        }
        if !selection.transcribe {
            guard track != nil, !frame.bitmap else {
                if frame.bitmap, translationProblem == nil {
                    translationProblem = AISubtitleSupport.current.missingTextHint(bitmap: true)
                }
                return
            }
        }
        guard let language = selection.source ?? declared.resolved(fallback: fallback) else {
            let problem = "无法识别轨道语言。请在「AI 字幕」中选择原文语言。"
            if selection.transcribe {
                if speechProblem == nil { speechProblem = problem }
            } else if translationProblem == nil { translationProblem = problem }
            return
        }
        let text: String?
        if selection.transcribe {
            // A positive delay can put the subtitle clock before time zero.
            // Start prefetching immediately but only show cues on that clock.
            let position = frame.seconds - frame.delay
            if let track, let url = mediaURL, !track.isExternal {
                fillSpeech(at: max(0, position), duration: frame.duration, url: url, trackID: track.id, language: language)
            } else if speechProblem == nil {
                speechProblem = "当前没有可识别的原片音轨。"
            }
            text = cues.first { $0.start <= position && position < $0.end }?.text
            if speechText != text { speechText = text }
        } else {
            text = frame.text
        }
        guard selection.translate else { return }
        if speechProblem != nil, text == nil {
            if currentText != nil || checkedPair != nil || translationCheck != nil { resetTranslation() }
            return
        }
        let pair = SubtitleLanguagePair(source: language, target: selection.target, preferQuality: selection.preferQuality)
        if checkedPair == nil {
            check(pair)
            return
        }
        guard checkedPair == pair, translationAvailability == .installed else { return }
        let line = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line != currentText else { return }
        currentText = line
        if translationProblem != nil { translationProblem = nil }
        if translatedText != nil { translatedText = nil }
        if translationRequest != nil { translationRequest = nil }
        guard let line, !line.isEmpty, line.utf8.count <= 8_192 else { return }
        if let hit = translated[line] { translatedText = hit }
        else { translationRequest = .init(pair: pair, text: line) }
    }

    private func resetTranslation() {
        translationCheck?.cancel()
        translationCheck = nil
        checkedPair = nil
        translationAvailability = nil
        currentText = nil
        translated.removeAll()
        if translationRequest != nil { translationRequest = nil }
        if translatedText != nil { translatedText = nil }
        if translationProblem != nil { translationProblem = nil }
    }

    private func check(_ pair: SubtitleLanguagePair) {
        guard translationCheck == nil else { return }
        translationCheck = Task { [weak self, checkTranslation] in
            let status = await SubtitleResourceCheck.confirmed([SubtitleLanguagePair.Availability.downloadable]) {
                await checkTranslation(pair)
            }
            guard !Task.isCancelled, let self else { return }
            self.translationCheck = nil
            self.checkedPair = pair
            self.translationAvailability = status
            if status == .installed { self.render() }
            else if status != .sameLanguage { self.translationProblem = status.title }
        }
    }

    private func resetSpeech() {
        epoch &+= 1
        speechTask?.cancel()
        speechTask = nil
        nextWindowStart = nil
        failedWindows = 0
        canResumeSpeech = false
        waitingForSpeechModel = false
        cues.removeAll()
        if preparingSpeech { preparingSpeech = false }
        if speechText != nil { speechText = nil }
        if speechProblem != nil { speechProblem = nil }
    }

    private func fillSpeech(at position: Double, duration: Double?, url: URL,
                            trackID: Int, language: CaptionLanguage) {
        if speechTask != nil {
            // A slow prefetch should only be visible when playback reaches it.
            if let nextWindowStart, position >= nextWindowStart, !preparingSpeech { preparingSpeech = true }
            return
        }
        guard speechProblem == nil || canResumeSpeech,
              let window = SubtitleSpeechWindow(position: position, nextStart: nextWindowStart, duration: duration)
        else { return }
        if speechProblem != nil { speechProblem = nil }
        canResumeSpeech = false
        if position >= window.start { preparingSpeech = true }
        let generation = epoch
        let request = SubtitleSpeechRequest(language: language, preferTinyASR: selection.preferTinyASR)
        speechTask = Task { [weak self, recognize] in
            do {
                let results = try await recognize(url, trackID, window, request)
                guard !Task.isCancelled, let self, self.epoch == generation else { return }
                self.cues.removeAll { $0.end <= window.start - 10 }
                self.cues.append(contentsOf: window.absolute(results))
                self.nextWindowStart = window.end
                self.failedWindows = 0
                self.speechTask = nil
                self.preparingSpeech = false
                self.render()
            } catch {
                guard !Task.isCancelled, let self, self.epoch == generation else { return }
                self.speechTask = nil
                self.preparingSpeech = false
                // Advance past a bad segment instead of retrying it on each
                // frame. Stop after three consecutive failures until the user
                // retries, seeks, or switches audio.
                self.failedWindows += 1
                if Self.isTransient(error), self.failedWindows < 3,
                   window.end < (duration.flatMap { $0 > 0 ? $0 : nil } ?? .infinity) {
                    self.nextWindowStart = window.end
                    self.canResumeSpeech = true
                    self.speechProblem = "这段语音未能识别。下一段会自动继续。"
                } else {
                    let failure = error as? LocalSubtitleSpeech.Failure
                    self.waitingForSpeechModel = failure == .needsModel || failure == .downloading
                    self.speechProblem = failure?.errorDescription
                        ?? "无法读取此音轨。请检查连接或切换音轨后重试。"
                }
            }
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        switch error {
        case LocalPlaybackError.timeout, LocalPlaybackError.decodingFailed, LocalSubtitleSpeech.Failure.recognition:
            return true
        default: return false
        }
    }

    private nonisolated static func recognizeAudio(_ url: URL, trackID: Int, window: SubtitleSpeechWindow,
                                                   request: SubtitleSpeechRequest) async throws -> [LocalSubtitleSpeech.Cue] {
        let engine = try await request.engine()
        try Task.checkCancellation()
        let pcm = try await SubtitleAudioExtractor.samples(from: url, audioTrackID: trackID,
                                                           start: window.readStart, duration: window.readDuration)
        try Task.checkCancellation()
        switch engine {
        case .tiny: return try await TinySubtitleSpeech.shared.transcribe(pcm, language: request.language, window: window)
        case .system: return try await LocalSubtitleSpeech.transcribe(pcm: pcm, locale: request.language.speechLocale)
        }
    }
}
