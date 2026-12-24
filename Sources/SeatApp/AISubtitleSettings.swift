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
            Section {
                if #available(macOS 15, *) {
                    Toggle("自动翻译文字字幕", isOn: preference(\.translateByDefault))
                        .accessibilityIdentifier("settings-ai-translate")
                    CaptionLanguagePicker(title: "原文未标注时使用", selection: preference(\.fallbackLanguage))
                        .accessibilityIdentifier("settings-ai-source")
                    Picker("译为", selection: preference(\.target)) {
                        Text("跟随首选字幕语言（\(CaptionLanguage(preference: preferred).title)）")
                            .tag(Optional<CaptionLanguage>.none)
                        ForEach(CaptionLanguage.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    .accessibilityIdentifier("settings-ai-target")
                    if SubtitleLanguagePair.canPreferQuality {
                        TranslationQualityPicker(preferQuality: preference(\.preferQuality))
                    }
                } else {
                    Text("字幕翻译需要 macOS 15 或更高版本。")
                }
            } header: {
                Text("字幕翻译")
            } footer: {
                Text("下次原画播放时生效。译文显示在上方，原字幕保留。可在「字幕」菜单中临时调整。")
            }

            Section {
                SubtitleLanguageResources(pair: pair, showSpeech: AISubtitleSupport.current == .translationAndSpeech,
                                          showTranslation: true, browseLanguages: { showingLanguages = true })
                    .id(pair)
                    .sheet(isPresented: $showingLanguages) {
                        if #available(macOS 15, *) {
                            SubtitleLanguageList(pair: pair) { language in
                                inspectLanguage = language == options.fallbackLanguage ? nil : language
                            }
                        }
                    }
            } header: {
                Text("本机语言包")
            } footer: {
                if #available(macOS 26, *) {
                    Text("播放时可手动开启语音转字幕。直接识别影片音轨，无需麦克风。音频和字幕只在此 Mac 上处理。")
                } else {
                    Text("文字字幕只在此 Mac 上翻译。语音转字幕需要 macOS 26 或更高版本。")
                }
            }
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
    let pair: SubtitleLanguagePair
    let showSpeech: Bool
    let showTranslation: Bool
    var onRefresh: () -> Void = {}
    var onReady: (Bool, Bool) -> Void = { _, _ in }
    var browseLanguages: (() -> Void)?

    @State private var speech: LocalSubtitleSpeech.Availability?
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
            if showSpeech {
                if #available(macOS 26, *) {
                    HStack {
                        Text("识别\(pair.source.title)")
                        Spacer()
                        if download == .speech {
                            ProgressView().controlSize(.small)
                            Button("取消") { download = nil; refresh() }
                        } else if Self.offersDownloads && speech == .downloadable {
                            Button("下载语音模型…") { download = .speech }
                                .disabled(download != nil)
                                .accessibilityIdentifier("ai-download-speech")
                        } else {
                            status(speech?.title, ready: speech == .installed)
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
                        status(translation?.title, ready: translation == .installed)
                    }
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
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
        .task(id: revision) {
            if showSpeech {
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

    private func status(_ text: String?, ready: Bool) -> some View {
        HStack(spacing: 4) {
            if ready {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
            }
            Text(text ?? "正在检查…").foregroundStyle(.secondary)
        }
    }

    private func refresh() {
        speech = nil
        translation = nil
        message = nil
        revision += 1
        onRefresh()
    }
}

/// Inspect all source languages without changing the user's preferred language
/// or requesting downloads. Only the chosen pair exposes install actions.
@available(macOS 15, *)
struct SubtitleLanguageList: View {
    struct Row: Identifiable {
        let id: CaptionLanguage
        var speech: LocalSubtitleSpeech.Availability?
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
                    TableColumn("语音转字幕") { row in
                        value(row.speech?.title, installed: row.speech == .installed)
                    }
                }
                TableColumn("译为\(pair.target.title)") { row in
                    value(row.translation?.title, installed: row.translation == .installed)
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
                rows[index] = Row(id: language, speech: speech, translation: translation)
            }
        }
    }

    private func value(_ text: String?, installed: Bool) -> some View {
        HStack(spacing: 5) {
            if installed {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
            }
            Text(text ?? "正在检查…").foregroundStyle(installed ? .primary : .secondary)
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
