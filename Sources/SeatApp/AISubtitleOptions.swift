import Foundation
import Translation

enum AISubtitleSupport: Equatable {
    case none, translation, translationAndSpeech

    static var current: Self {
        if #available(macOS 26, *) { return .translationAndSpeech }
        if #available(macOS 15, *) { return .translation }
        return .none
    }

    var frameExportHelp: String {
        self == .none ? "将影片画面和原字幕存储为 PNG，不包含播控"
            : "将影片画面和原字幕存储为 PNG，不包含播控和 AI 字幕"
    }

    func missingTextHint(bitmap: Bool) -> String {
        let reason = bitmap ? "图片字幕无法直接翻译。" : ""
        return reason + (self == .translationAndSpeech
                         ? "请选择文字字幕，或开启语音转字幕。" : "请在字幕菜单中选择文字字幕。")
    }
}

/// The track tag is evidence for the source language. A user can override it
/// for mislabeled tracks and sidecars without changing the saved track choice.
enum CaptionLanguage: String, CaseIterable, Codable, Sendable {
    case simplified = "zh-Hans", traditional = "zh-Hant", english = "en"
    case japanese = "ja", korean = "ko", french = "fr", german = "de", spanish = "es"
    case italian = "it", portuguese = "pt", russian = "ru", arabic = "ar", cantonese = "yue"
    case thai = "th", vietnamese = "vi", indonesian = "id", hindi = "hi"
    case dutch = "nl", polish = "pl", turkish = "tr", ukrainian = "uk"

    var title: String {
        switch self {
        case .simplified: return "简体中文"
        case .traditional: return "繁体中文"
        case .english: return "英语"
        case .japanese: return "日语"
        case .korean: return "韩语"
        case .french: return "法语"
        case .german: return "德语"
        case .spanish: return "西班牙语"
        case .italian: return "意大利语"
        case .portuguese: return "葡萄牙语"
        case .russian: return "俄语"
        case .arabic: return "阿拉伯语"
        case .cantonese: return "粤语"
        case .thai: return "泰语"
        case .vietnamese: return "越南语"
        case .indonesian: return "印度尼西亚语"
        case .hindi: return "印地语"
        case .dutch: return "荷兰语"
        case .polish: return "波兰语"
        case .turkish: return "土耳其语"
        case .ukrainian: return "乌克兰语"
        }
    }

    var speechLocale: Locale {
        let identifier: String
        switch self {
        case .simplified: identifier = "zh-CN"
        case .traditional: identifier = "zh-TW"
        case .english: identifier = "en-US"
        case .japanese: identifier = "ja-JP"
        case .korean: identifier = "ko-KR"
        case .french: identifier = "fr-FR"
        case .german: identifier = "de-DE"
        case .spanish: identifier = "es-ES"
        case .italian: identifier = "it-IT"
        case .portuguese: identifier = "pt-BR"
        case .russian: identifier = "ru-RU"
        case .arabic: identifier = "ar-SA"
        case .cantonese: identifier = "yue-CN"
        case .thai: identifier = "th-TH"
        case .vietnamese: identifier = "vi-VN"
        case .indonesian: identifier = "id-ID"
        case .hindi: identifier = "hi-IN"
        case .dutch: identifier = "nl-NL"
        case .polish: identifier = "pl-PL"
        case .turkish: identifier = "tr-TR"
        case .ukrainian: identifier = "uk-UA"
        }
        return Locale(identifier: identifier)
    }

    var translationLanguage: Locale.Language { .init(identifier: rawValue) }

    init(preference: MediaLanguage) {
        switch preference {
        case .chinese: self = .simplified
        case .english: self = .english
        case .japanese: self = .japanese
        case .korean: self = .korean
        case .french: self = .french
        case .german: self = .german
        case .spanish: self = .spanish
        case .cantonese: self = .cantonese
        }
    }

    static func declared(_ tag: String?) -> Self? {
        guard let tag else { return nil }
        let parts = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" })
        if let match = MediaLanguage.allCases.first(where: { TrackLanguagePolicy.matches(tag, preferred: $0) }) {
            if match == .chinese, !parts.contains("hans"),
               parts.contains(where: { ["hant", "tw", "hk", "mo"].contains($0) }) { return .traditional }
            return Self(preference: match)
        }
        switch parts.first {
        case "it", "ita": return .italian
        case "pt", "por": return .portuguese
        case "ru", "rus": return .russian
        case "ar", "ara": return .arabic
        case "chs": return .simplified
        case "cht": return .traditional
        case "th", "tha": return .thai
        case "vi", "vie": return .vietnamese
        case "id", "ind": return .indonesian
        case "hi", "hin": return .hindi
        case "nl", "nld", "dut": return .dutch
        case "pl", "pol": return .polish
        case "tr", "tur": return .turkish
        case "uk", "ukr": return .ukrainian
        default: return nil
        }
    }
}

/// Use decoder metadata first, then the matching sidecar's language. An
/// explicit unsupported tag is never silently interpreted as English.
enum CaptionSource: Equatable {
    case untagged, unknown, language(CaptionLanguage)

    init(track: String?, server: String? = nil) {
        var result = Self.untagged
        for tag in [track, server].compactMap({ $0 }) {
            if let match = CaptionLanguage.declared(tag) {
                self = .language(match)
                return
            }
            let code = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let primary = code.prefix { $0 != "-" && $0 != "_" }
            if primary != "und", !["", "unknown", "auto"].contains(code) { result = .unknown }
        }
        self = result
    }

    func resolved(fallback: CaptionLanguage) -> CaptionLanguage? {
        switch self {
        case .untagged: return fallback
        case .unknown: return nil
        case .language(let value): return value
        }
    }

    func title(fallback: CaptionLanguage) -> String {
        switch self {
        case .untagged: return "未标注（\(fallback.title)）"
        case .unknown: return "自动（无法识别标注）"
        case .language(let value): return "自动（\(value.title)）"
        }
    }
}

/// On cold launch the system can report an installed resource as downloadable
/// until its asset inventory has loaded. Confirm once, without installing it or
/// starting a poll on every new line of dialogue.
enum SubtitleResourceCheck {
    static func confirmed<Status: Equatable & Sendable>(
        _ provisional: [Status], read: () async -> Status
    ) async -> Status {
        let status = await read()
        guard !Task.isCancelled, provisional.contains(status) else { return status }
        do { try await Task.sleep(for: .milliseconds(400)) } catch { return status }
        guard !Task.isCancelled else { return status }
        return await read()
    }

    static func speech(_ locale: Locale) async -> LocalSubtitleSpeech.Availability {
        await confirmed([.downloadable, .downloading]) {
            await LocalSubtitleSpeech.availability(locale: locale)
        }
    }
}

/// Only the defaults below are persisted. Speech, transcripts, and temporary
/// language changes belong to a single playback session.
struct AISubtitleOptions: Equatable, Codable, Sendable {
    var translateByDefault = false
    var fallbackLanguage: CaptionLanguage = .english
    var target: CaptionLanguage?
    var preferQuality = false
    var preferTinyASR = true

    init() {}

    private enum CodingKeys: CodingKey { case translateByDefault, fallbackLanguage, target, preferQuality, preferTinyASR }
    init(from decoder: Decoder) throws {
        self.init()
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        translateByDefault = (try? fields.decode(Bool.self, forKey: .translateByDefault)) ?? false
        fallbackLanguage = (try? fields.decode(CaptionLanguage.self, forKey: .fallbackLanguage)) ?? .english
        target = try? fields.decode(CaptionLanguage.self, forKey: .target)
        preferQuality = (try? fields.decode(Bool.self, forKey: .preferQuality)) ?? false
        preferTinyASR = (try? fields.decode(Bool.self, forKey: .preferTinyASR)) ?? true
    }

    func destination(preferred: MediaLanguage) -> CaptionLanguage {
        target ?? CaptionLanguage(preference: preferred)
    }
}

struct SubtitleLanguagePair: Hashable, Sendable {
    let source: CaptionLanguage
    let target: CaptionLanguage
    let preferQuality: Bool

    enum Availability: Equatable, Sendable {
        case unavailable, sameLanguage, unsupported, downloadable, installed

        var title: String {
            switch self {
            case .unavailable: return "翻译需要 macOS 15 或更高版本"
            case .sameLanguage: return "原文和译文语言相同"
            case .unsupported: return "系统不支持此语言组合"
            case .downloadable: return "需下载翻译语言"
            case .installed: return "可用"
            }
        }
    }

    static var canPreferQuality: Bool {
        #if compiler(>=6.3)
        if #available(macOS 26.4, *) { return true }
        #endif
        return false
    }

    @available(macOS 15, *)
    var configuration: TranslationSession.Configuration {
        #if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            return .init(source: source.translationLanguage, target: target.translationLanguage,
                         preferredStrategy: preferQuality ? .highFidelity : .lowLatency)
        }
        #endif
        return .init(source: source.translationLanguage, target: target.translationLanguage)
    }

    func availability() async -> Availability {
        guard #available(macOS 15, *) else { return .unavailable }
        guard source != target else { return .sameLanguage }
        let languages: LanguageAvailability
        #if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            languages = LanguageAvailability(preferredStrategy: preferQuality ? .highFidelity : .lowLatency)
        } else {
            languages = LanguageAvailability()
        }
        #else
        languages = LanguageAvailability()
        #endif
        switch await languages.status(from: source.translationLanguage, to: target.translationLanguage) {
        case .installed: return .installed
        case .supported: return .downloadable
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }
}
