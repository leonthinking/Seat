import SwiftUI
import Translation

struct AISubtitleSettings: View {
    @ObservedObject var model: ApplicationModel
    @State private var inspectLanguage: CaptionLanguage?
    @State private var showingLanguages = false

    private var options: AISubtitleOptions { model.applicationPreferences.aiSubtitles }
    private var preferred: MediaLanguage { model.applicationPreferences.preferredSubtitleLanguage }
    private var pair: SubtitleLanguagePair {
        .init(source: inspectLanguage ?? options.fallbackLanguage, target: options.destination(preferred: preferred),
              preferQuality: options.preferQuality)
    }

    var body: some View {
        Group {
            if #available(macOS 15, *) {
                SettingsRow("字幕翻译") {
                    Toggle("自动翻译文字字幕", isOn: preference(\.translateByDefault))
                        .accessibilityIdentifier("settings-ai-translate")
                    SettingsNote("开启后，下次原画播放会在原字幕上方显示译文。可在「字幕」菜单中临时调整。")
                }
                SettingsRow("原文未标注时使用") {
                    CaptionLanguagePicker(title: "原文未标注时使用", selection: preference(\.fallbackLanguage))
                        .accessibilityIdentifier("settings-ai-source")
                        .settingsPicker(width: 160)
                }
                SettingsRow("译为") {
                    Picker("译为", selection: preference(\.target)) {
                        Text("跟随首选字幕语言（\(CaptionLanguage(preference: preferred).title)）")
                            .tag(Optional<CaptionLanguage>.none)
                        ForEach(CaptionLanguage.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    .accessibilityIdentifier("settings-ai-target")
                    .settingsPicker(width: 240)
                }
                if SubtitleLanguagePair.canPreferQuality {
                    SettingsRow("翻译方式") {
                        TranslationQualityPicker(preferQuality: preference(\.preferQuality))
                            .settingsPicker(width: 160)
                    }
                }
            } else {
                SettingsRow("字幕翻译") {
                    SettingsNote("字幕翻译需要 macOS 15 或更高版本。")
                }
            }

            SettingsDivider()
            SettingsRow("本机语言包") {
                SubtitleLanguageResources(pair: pair, showSpeech: AISubtitleSupport.current == .translationAndSpeech,
                                          showTranslation: true, preferTinyASR: preference(\.preferTinyASR),
                                          browseLanguages: { showingLanguages = true },
                                          returnToDefault: inspectLanguage == nil ? nil :
                                            (options.fallbackLanguage, { inspectLanguage = nil }))
                    .id(pair)
                    .sheet(isPresented: $showingLanguages) {
                        if #available(macOS 15, *) {
                            SubtitleLanguageList(pair: pair) { language in
                                inspectLanguage = language == options.fallbackLanguage ? nil : language
                            }
                        }
                    }
                if #available(macOS 26, *) {
                    SettingsNote(options.preferTinyASR
                         ? "未下载 TinyASR 时使用系统语音。播放时手动开启，音频和字幕只在此 Mac 上处理。"
                         : "仅使用系统语音。播放时手动开启，音频和字幕只在此 Mac 上处理。")
                } else {
                    SettingsNote("文字字幕只在此 Mac 上翻译。语音转字幕需要 macOS 26 或更高版本。")
                }
            }
            .onChange(of: options.fallbackLanguage) { inspectLanguage = nil }
        }
    }

    private func preference<Value>(_ path: WritableKeyPath<AISubtitleOptions, Value>) -> Binding<Value> {
        ApplicationPreferenceBinding.value((\ApplicationPreferences.aiSubtitles).appending(path: path), model: model)
    }
}

struct CaptionLanguagePicker: View {
    let title: String
    @Binding var selection: CaptionLanguage
    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(CaptionLanguage.allCases, id: \.self) { Text($0.title).tag($0) }
        }
    }
}

struct TranslationQualityPicker: View {
    @Binding var preferQuality: Bool
    var body: some View {
        Picker("翻译方式", selection: $preferQuality) {
            Text("快速").tag(false)
            Text("高质量优先").tag(true)
        }
        .help("高质量优先会在可用时使用 Apple 智能，翻译可能稍慢。其他情况使用系统的快速翻译。")
        .accessibilityIdentifier("ai-translation-quality")
    }
}

private extension LocalSubtitleSpeech.Availability {
    var title: String {
        switch self {
        case .installed: return "可用"
        case .downloadable: return "未下载"
        case .downloading: return "正在下载"
        case .unavailable: return "本机暂不可用"
        case .unsupported: return "系统不支持此语言"
        }
    }
}

/// Both the settings window and the playback popover check the exact pair and
/// strategy they will use. Merely opening either view must never start a download.
struct SubtitleLanguageResources: View {
    @Environment(\.colorScheme) private var colorScheme
    let pair: SubtitleLanguagePair
    let showSpeech: Bool
    let showTranslation: Bool
    @Binding var preferTinyASR: Bool
    var onRefresh: () -> Void = {}
    var onReady: (Bool, Bool) -> Void = { _, _ in }
    @ObservedObject private var downloads = TinySpeechDownloads.shared
    var browseLanguages: (() -> Void)?
    var returnToDefault: (language: CaptionLanguage, action: () -> Void)?

    @State private var speech: LocalSubtitleSpeech.Availability?
    @State private var tiny: LocalSubtitleSpeech.Availability?
    @State private var translation: SubtitleLanguagePair.Availability?
    @State private var revision = 0
    enum Download { case speech, translation }
    @State private var download: Download?
    @State private var message: String?
    @State private var recheckTranslation = false
    static var offersDownloads: Bool {
        #if SEAT_OFFLINE_DEMO
        false
        #else
        true
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let returnToDefault {
                HStack {
                    Text("正在查看\(pair.source.title)")
                        .accessibilityIdentifier("ai-inspecting-language")
                    Spacer()
                    Button("返回\(returnToDefault.language.title)", action: returnToDefault.action)
                        .accessibilityIdentifier("ai-return-to-default-language")
                        .help("查看默认原文语言的资源，不修改字幕偏好。")
                        .disabled(download != nil)
                }
            }
            if showSpeech {
                if #available(macOS 26, *) {
                    HStack {
                        Text("语音识别")
                        Spacer()
                        Picker("语音识别", selection: $preferTinyASR) {
                            Text("优先 TinyASR").tag(true)
                            Text("仅用系统语音").tag(false)
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                        .accessibilityIdentifier("ai-speech-engine")
                        .disabled(download != nil)
                    }
                    if preferTinyASR {
                        tinyRow
                    }
                    // Keep an active Apple download alive if a different window
                    // finishes installing the same language for TinyASR.
                    if !preferTinyASR || tiny != .installed || download == .speech {
                        systemRow
                    }
                } else {
                    Text("语音转字幕需要 macOS 26 或更高版本。").foregroundStyle(.secondary)
                }
            }
            if showTranslation, #available(macOS 15, *) {
                HStack {
                    Text("\(pair.source.title) → \(pair.target.title)")
                        .accessibilityLabel("从\(pair.source.title)翻译成\(pair.target.title)")
                    Spacer()
                    if Self.offersDownloads && translation == .downloadable {
                        TranslationDownload(pair: pair, download: $download) {
                            // The system sheet may close before its downloads finish.
                            download = nil
                            recheckTranslation = true
                            refresh()
                        }
                    } else {
                        SubtitleLanguageStatus(text: translation?.title, installed: translation == .installed)
                    }
                }
            }
            if let message {
                Text(message).font(.caption)
                    .foregroundStyle(colorScheme == .light ? SettingsAppearance.warning : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if #available(macOS 15, *) {
                HStack {
                    if let browseLanguages {
                        Button("查看全部语言…", systemImage: "list.bullet", action: browseLanguages)
                            .accessibilityIdentifier("ai-browse-languages")
                    }
                    Button("刷新语言状态", systemImage: "arrow.clockwise") { refresh() }
                        .accessibilityIdentifier("ai-refresh-languages")
                }
                .disabled(download != nil)
            }
        }
        .onReceive(downloads.installed) { pack in
            if pack == TinySpeechAsset.pack(for: pair.source) { tiny = .installed }
        }
        .task(id: revision) {
            if showSpeech {
                let pack = await TinySubtitleSpeech.shared.availability(pair.source)
                guard !Task.isCancelled else { return }
                tiny = pack
                if preferTinyASR, pack == .installed { onReady(true, false) }
                let value = await SubtitleResourceCheck.speech(pair.source.speechLocale)
                guard !Task.isCancelled else { return }
                speech = value
                if value == .installed { onReady(true, false) }
            }
            if showTranslation {
                let value = await SubtitleResourceCheck.confirmed([SubtitleLanguagePair.Availability.downloadable]) {
                    await pair.availability()
                }
                guard !Task.isCancelled else { return }
                translation = value
                if value == .installed { onReady(false, true) }
                guard recheckTranslation, value == .downloadable else {
                    recheckTranslation = false
                    return
                }
                message = "若已开始下载，系统会在后台继续。也可稍后刷新状态。"
                for _ in 0..<30 {
                    do { try await Task.sleep(for: .seconds(4)) } catch { return }
                    let updated = await pair.availability()
                    guard !Task.isCancelled else { return }
                    if updated != .downloadable {
                        guard download == nil else { return }
                        recheckTranslation = false
                        translation = updated
                        message = nil
                        onRefresh()
                        return
                    }
                }
                recheckTranslation = false
            }
        }
    }

    @ViewBuilder private var tinyRow: some View {
        let pack = TinySpeechAsset.pack(for: pair.source)
        HStack {
            Text("TinyASR · \(pair.source.title)")
            Spacer()
            if let job = downloads.jobs[pack.file] {
                ProgressView().controlSize(.small)
                Button("取消") { job.cancel() }
            } else if Self.offersDownloads && tiny != nil && tiny != .installed {
                let size = pack.compressedBytes + TinySpeechAsset.vad.compressedBytes
                Button("下载约 \(size / 1_000_000) MB") { downloads.start(pair.source) }
                    .disabled(download != nil)
                    .help("从 GitHub 下载 TinyASR 语言包和共用的语音检测模型")
                    .accessibilityIdentifier("ai-download-tiny")
            } else {
                SubtitleLanguageStatus(text: tiny == .installed ? "优先使用" : tiny?.title, installed: tiny == .installed)
            }
        }
        if downloads.failures.contains(pack.file) {
            Text("TinyASR 下载或校验失败，请检查网络与可用空间后重试。")
                .font(.caption).foregroundStyle(colorScheme == .light ? SettingsAppearance.warning : .orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var systemRow: some View {
        HStack {
            Text("系统语音 · \(pair.source.title)")
            Spacer()
            if download == .speech {
                ProgressView().controlSize(.small)
                Button("取消") { download = nil; refresh() }
            } else if Self.offersDownloads && speech == .downloadable {
                Button("下载语音模型…") { download = .speech }
                    .disabled(download != nil)
                    .accessibilityIdentifier("ai-download-speech")
            } else {
                SubtitleLanguageStatus(text: speech?.title, installed: speech == .installed)
            }
        }
        .task(id: download == .speech) {
            guard download == .speech else { return }
            message = nil
            do {
                try await LocalSubtitleSpeech.install(locale: pair.source.speechLocale)
                try Task.checkCancellation()
                download = nil
                refresh()
            } catch {
                guard !Task.isCancelled else { return }
                download = nil
                message = "语音模型未能下载，请检查网络和磁盘空间后重试。"
            }
        }
    }

    private func refresh() {
        speech = nil
        tiny = nil
        translation = nil
        message = nil
        revision += 1
        onRefresh()
    }
}

/// Keep the text readable without relying on a success color. A selected
/// table row already has the accent as its background.
struct SubtitleLanguageStatus: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.backgroundProminence) private var prominence
    let text: String?
    let installed: Bool

    private var checkColor: Color {
        if prominence == .increased { return .primary }
        return colorScheme == .dark ? SeatStyle.accent : SettingsAppearance.accent
    }

    var body: some View {
        HStack(spacing: 4) {
            if installed {
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .foregroundStyle(checkColor)
                    .accessibilityHidden(true)
            }
            Text(text ?? "正在检查…").foregroundStyle(installed ? .primary : .secondary)
        }
    }
}

/// Inspect all source languages without changing the user's preferred language
/// or requesting downloads. Only the chosen pair exposes install actions.
@available(macOS 15, *)
struct SubtitleLanguageList: View {
    struct Row: Identifiable {
        let id: CaptionLanguage
        var speech: LocalSubtitleSpeech.Availability?
        var tiny: LocalSubtitleSpeech.Availability?
        var translation: SubtitleLanguagePair.Availability?
    }

    let pair: SubtitleLanguagePair
    let inspect: (CaptionLanguage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: CaptionLanguage?
    @State private var rows = CaptionLanguage.allCases.map { Row(id: $0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本机语言包").font(.headline)
            Table(rows, selection: $selected) {
                TableColumn("原文语言") { row in Text(row.id.title) }
                if #available(macOS 26, *) {
                    TableColumn("TinyASR") { row in
                        SubtitleLanguageStatus(text: row.tiny?.title, installed: row.tiny == .installed)
                    }
                    TableColumn("系统语音") { row in
                        SubtitleLanguageStatus(text: row.speech?.title, installed: row.speech == .installed)
                    }
                }
                TableColumn("译为\(pair.target.title)") { row in
                    SubtitleLanguageStatus(text: row.translation?.title, installed: row.translation == .installed)
                }
            }
            .accessibilityLabel("字幕语言可用性")
            .accessibilityIdentifier("ai-language-table")
            HStack {
                Text("选取语言后可在设置中下载，不会更改默认语言。")
                    .foregroundStyle(.secondary).font(.caption)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("查看所选语言") {
                    if let selected { inspect(selected) }
                    dismiss()
                }
                .disabled(selected == nil)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("ai-inspect-language")
            }
        }
        .padding(20)
        .frame(width: 580, height: 436)
        .task(id: pair) {
            selected = pair.source
            // Run serially so a single sheet cannot create dozens of speech
            // modules at once. Cancel as soon as the user closes it.
            for index in rows.indices {
                let language = rows[index].id
                let candidate = SubtitleLanguagePair(source: language, target: pair.target, preferQuality: pair.preferQuality)
                let translation = await candidate.availability()
                guard !Task.isCancelled else { return }
                var speech: LocalSubtitleSpeech.Availability?
                if #available(macOS 26, *) {
                    speech = await LocalSubtitleSpeech.availability(locale: language.speechLocale)
                    guard !Task.isCancelled else { return }
                }
                let tiny = await TinySubtitleSpeech.shared.availability(language)
                guard !Task.isCancelled else { return }
                rows[index] = Row(id: language, speech: speech, tiny: tiny, translation: translation)
            }
        }
    }
}

@available(macOS 15, *)
private struct TranslationDownload: View {
    let pair: SubtitleLanguagePair
    @Binding var download: SubtitleLanguageResources.Download?
    let complete: () -> Void
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Button(configuration == nil ? "下载翻译语言…" : "正在准备…") {
            download = .translation
            configuration = pair.configuration
        }
        .accessibilityIdentifier("ai-download-translation")
        .disabled(download != nil)
        .translationTask(configuration) { session in
            // Cancelling the sheet and finishing a background download can
            // both return an error. Re-query the actual installed assets.
            try? await session.prepareTranslation()
            guard !Task.isCancelled else { return }
            configuration = nil
            complete()
        }
    }
}
