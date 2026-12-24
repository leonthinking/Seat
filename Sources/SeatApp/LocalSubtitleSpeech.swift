import AVFoundation
import Foundation
import Speech

/// Transcribes a short, already-decoded section of the selected movie soundtrack.
/// No microphone, temporary audio file or server-backed recognizer is involved.
enum LocalSubtitleSpeech {
    enum Availability: Equatable, Sendable {
        case unavailable, unsupported, downloadable, downloading, installed
    }

    struct Cue: Equatable, Sendable {
        let start: Double
        let end: Double
        let text: String
    }

    enum Failure: LocalizedError, Equatable {
        case unavailable, unsupported, needsModel, downloading, installation, audio, recognition

        var errorDescription: String? {
            switch self {
            case .unavailable: return "本机语音识别暂不可用，需要 macOS 26 或更高版本和可用的系统语音服务。"
            case .unsupported: return "系统暂不支持识别这种语言，请选择其他音轨语言。"
            case .needsModel: return "请先在 AI 字幕设置中下载所选语言的语音模型。"
            case .downloading: return "语音模型正在下载，请稍后重试。"
            case .installation: return "语音模型下载失败，请检查网络和可用存储空间后重试。"
            case .audio: return "这段音频格式异常，无法生成字幕。"
            case .recognition: return "本机语音识别失败，请确认语音模型可用后重试。"
            }
        }
    }

    static func availability(locale: Locale) async -> Availability {
        guard #available(macOS 26, *) else { return .unavailable }
        return await resolve(locale).availability
    }

    /// This is the only path that can request a download. Call it on explicit user action.
    static func install(locale: Locale) async throws {
        try Task.checkCancellation()
        guard #available(macOS 26, *) else { throw Failure.unavailable }
        let model = await resolve(locale)
        try Task.checkCancellation()
        guard case let .download(module) = model else {
            if model.availability == .installed { return }
            throw model.failure
        }
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try Task.checkCancellation()
                try await withTaskCancellationHandler {
                    try await request.downloadAndInstall()
                } onCancel: {
                    request.progress.cancel()
                }
            }
            let status = await availability(locale: locale)
            try Task.checkCancellation()
            guard status == .installed else { throw Failure.installation }
        } catch {
            try Task.checkCancellation()
            throw Failure.installation
        }
    }

    /// 16 kHz, mono, signed little-endian Int16. Times are relative to this buffer.
    static func transcribe(pcm: Data, locale: Locale) async throws -> [Cue] {
        try Task.checkCancellation()
        guard !pcm.isEmpty else { return [] }
        guard pcm.count.isMultiple(of: 2), pcm.count <= 30 * 32_000 else { throw Failure.audio }
        guard #available(macOS 26, *) else { throw Failure.unavailable }
        let model = await resolve(locale)
        try Task.checkCancellation()
        switch model {
        case let .speech(module, format):
            return try await recognizeNonSilent(pcm) { samples in
                try await analyze(samples, format: format, module: module) { $0.text }
            }
        case let .dictation(module, format):
            return try await recognizeNonSilent(pcm) { samples in
                try await analyze(samples, format: format, module: module) { $0.text }
            }
        default:
            throw model.failure
        }
    }

    /// Some language models emit words for long runs of digital silence.
    /// After language and format validation, bypass only exact zero PCM.
    static func recognizeNonSilent(_ pcm: Data, using recognize: (Data) async throws -> [Cue]) async throws -> [Cue] {
        let hasSignal = pcm.withUnsafeBytes { bytes in bytes.contains { $0 != 0 } }
        try Task.checkCancellation()
        guard hasSignal else { return [] }
        return try await recognize(pcm)
    }

    @available(macOS 26, *)
    private enum Model {
        case speech(SpeechTranscriber, AVAudioFormat)
        case dictation(DictationTranscriber, AVAudioFormat)
        case download(SpeechTranscriber)
        case downloading, unavailable, unsupported

        var availability: Availability {
            switch self {
            case .speech, .dictation: return .installed
            case .download: return .downloadable
            case .downloading: return .downloading
            case .unsupported: return .unsupported
            case .unavailable: return .unavailable
            }
        }

        var failure: Failure {
            switch self {
            case .download: return .needsModel
            case .downloading: return .downloading
            case .unsupported: return .unsupported
            default: return .unavailable
            }
        }
    }

    @available(macOS 26, *)
    private static func resolve(_ locale: Locale) async -> Model {
        // A shared system model can handle audio even when AssetInventory reports
        // .supported for this app. An empty format list means assets are missing.
        func format(for module: any SpeechModule) async -> AVAudioFormat? {
            await module.availableCompatibleAudioFormats.first {
                $0.sampleRate == 16_000 && $0.channelCount == 1 && $0.commonFormat == .pcmFormatInt16
            }
        }

        var speech: SpeechTranscriber?
        if SpeechTranscriber.isAvailable,
           let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            let module = SpeechTranscriber(locale: match, transcriptionOptions: [],
                                           reportingOptions: [], attributeOptions: [.audioTimeRange])
            if let format = await format(for: module) { return .speech(module, format) }
            speech = module
        }
        // The system dictation module is also on-device. Only use an already
        // installed model for an equivalent language, never download a fallback.
        if let match = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            let module = DictationTranscriber(locale: match, preset: .timeIndexedLongDictation)
            if let format = await format(for: module) { return .dictation(module, format) }
        }
        guard let speech else {
            guard SpeechTranscriber.isAvailable, !(await SpeechTranscriber.supportedLocales).isEmpty
            else { return .unavailable }
            return .unsupported
        }
        switch await AssetInventory.status(forModules: [speech]) {
        case .supported: return .download(speech)
        case .downloading: return .downloading
        case .unsupported: return .unsupported
        case .installed: return .unavailable // No compatible PCM format.
        @unknown default: return .unavailable
        }
    }

    @available(macOS 26, *)
    private static func analyze<Module: SpeechModule>(
        _ pcm: Data, format: AVAudioFormat, module: Module,
        text: @escaping @Sendable (Module.Result) -> AttributedString
    ) async throws -> [Cue] {
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channels = buffer.int16ChannelData else { throw Failure.audio }
        buffer.frameLength = frames
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: channels[0], count: pcm.count))
        let input = AsyncStream<AnalyzerInput> { stream in
            stream.yield(AnalyzerInput(buffer: buffer, bufferStartTime: .zero))
            stream.finish()
        }
        let analyzer = SpeechAnalyzer(modules: [module],
                                      options: .init(priority: .userInitiated, modelRetention: .whileInUse))
        return try await withTaskCancellationHandler {
            async let output = collect(module, text: text, duration: Double(frames) / format.sampleRate)
            do {
                try Task.checkCancellation()
                guard let end = try await analyzer.analyzeSequence(input) else {
                    await analyzer.cancelAndFinishNow()
                    try Task.checkCancellation()
                    return []
                }
                try await analyzer.finalizeAndFinish(through: end)
                let cues = try await output
                try Task.checkCancellation()
                return cues
            } catch {
                await analyzer.cancelAndFinishNow()
                try Task.checkCancellation()
                throw Failure.recognition
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    @available(macOS 26, *)
    private static func collect<Module: SpeechModule>(
        _ module: Module, text: @Sendable (Module.Result) -> AttributedString, duration: Double
    ) async throws -> [Cue] {
        var words = [Cue]()
        for try await result in module.results where result.isFinal {
            try Task.checkCancellation()
            let phrase = text(result)
            typealias TimeRange = AttributeScopes.SpeechAttributes.TimeRangeAttribute
            guard phrase.runs.contains(where: { $0[TimeRange.self] != nil }) else {
                words.append(Cue(start: result.range.start.seconds, end: result.range.end.seconds,
                                 text: String(phrase.characters)))
                continue
            }
            var boundary = result.range.start.seconds
            for run in phrase.runs {
                // Untimed punctuation and spaces belong at the current word
                // boundary. Using the entire result would swallow later phrases.
                let range = run[TimeRange.self]
                let start = range?.start.seconds ?? boundary
                boundary = range?.end.seconds ?? boundary
                words.append(Cue(start: start, end: boundary, text: String(phrase[run.range].characters)))
            }
        }
        return segment(words, duration: duration)
    }

    /// Apple delivers runs with their original spaces. A punctuation run can
    /// have zero duration, and a final result may contain several sentences.
    static func segment(_ words: [Cue], duration: Double) -> [Cue] {
        guard duration.isFinite, duration > 0 else { return [] }
        var cues = [Cue]()
        var line = ""
        var start = 0.0
        var end = 0.0
        func emit() {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            line = ""
            guard end > start, text.contains(where: { !$0.isPunctuation && !$0.isWhitespace }) else { return }
            if text.count <= lineLimit(text) {
                cues.append(Cue(start: start, end: end, text: text))
            } else {
                cues.append(contentsOf: splitLongPhrase(text, start: start, end: end))
            }
        }
        for word in words {
            guard word.start.isFinite, word.end.isFinite, word.start <= word.end,
                  word.end >= 0, word.start <= duration else { continue }
            let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty {
                if !line.isEmpty && line.last != " " { line += " " }
                continue
            }
            let punctuation = token.allSatisfy(\.isPunctuation)
            let last = line.last(where: { !$0.isWhitespace })
            let stop = last.map { ".!?。！？…".contains($0) } ?? false
            let pause = last.map { ",;，；".contains($0) } ?? false
            let limit = min(lineLimit(line), lineLimit(token))
            if !line.isEmpty && !punctuation &&
                (stop || (pause && end - start > 2.2) || word.start - end > 0.75 ||
                 word.end - start > 6 || line.count + token.count > limit) {
                emit()
            }
            if line.isEmpty { start = max(0, cues.last?.end ?? 0, word.start) }
            if punctuation {
                line = line.trimmingCharacters(in: .whitespacesAndNewlines) + token
                if word.text.last?.isWhitespace == true { line += " " }
            } else {
                line += word.text
            }
            end = min(duration, max(end, word.end))
        }
        emit()
        return cues
    }

    private static func lineLimit(_ text: String) -> Int { text.allSatisfy(\.isASCII) ? 72 : 36 }

    /// A whole phrase may have only one timestamp. Subdivide oversized
    /// phrases proportionally, keeping both recorded endpoints.
    private static func splitLongPhrase(_ text: String, start: Double, end: Double) -> [Cue] {
        let width = lineLimit(text)
        let count = text.count
        let parts = (count + width - 1) / width
        let balanced = (count + parts - 1) / parts
        var tail = text[...]
        var from = start
        var result = [Cue]()
        while !tail.isEmpty {
            var part = tail
            if tail.count > width {
                part = tail.prefix(balanced)
                if let space = part.lastIndex(where: \.isWhitespace), part[...space].count > width / 2 {
                    part = part[...space]
                }
            }
            tail = tail[part.endIndex...]
            let to = end - (end - start) * Double(tail.count) / Double(count)
            if to > from, part.contains(where: { !$0.isPunctuation && !$0.isWhitespace }) {
                result.append(Cue(start: from, end: to, text: part.trimmingCharacters(in: .whitespacesAndNewlines)))
                from = to
            }
        }
        return result
    }
}
