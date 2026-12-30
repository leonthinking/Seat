import SwiftUI
import Translation
import SeatPlayback

struct AISubtitlePanel: View {
    @ObservedObject var controller: NativePlaybackController
    @ObservedObject var session: AISubtitleSession
    @Environment(\.dismiss) private var dismiss

    private var selection: AISubtitleSelection { session.selection }
    private var hasText: Bool { controller.selectedSubtitleTrackID != nil && !controller.selectedSubtitleIsBitmap }
    private var pair: SubtitleLanguagePair? {
        guard let source = selection.source ?? controller.captionSource.resolved(fallback: session.fallback) else { return nil }
        return .init(source: source, target: selection.target, preferQuality: selection.preferQuality)
    }

    private func setting<Value>(_ path: WritableKeyPath<AISubtitleSelection, Value>) -> Binding<Value> {
        Binding(get: { session.selection[keyPath: path] }, set: { value in
            var next = session.selection
            next[keyPath: path] = value
            controller.configureAISubtitles(next)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("AI 字幕", systemImage: "sparkles").font(.headline)
                    .accessibilityIdentifier("player-ai-subtitles")
                Spacer()
                if selection.enabled {
                    Button("全部关闭") { session.disable() }.buttonStyle(.link)
                        .accessibilityLabel("关闭 AI 字幕")
                }
                Button { dismiss() } label: {
                    Label("关闭面板", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                }.buttonStyle(.plain).foregroundStyle(.secondary).keyboardShortcut(.cancelAction)
            }
            if #available(macOS 26, *) {
                option("语音转字幕", isOn: setting(\.transcribe))
                    .disabled(controller.selectedAudioTrackID == nil && !selection.transcribe)
                    .accessibilityIdentifier("player-ai-transcribe")
                if controller.selectedAudioTrackID == nil {
                    hint("当前没有可识别的音轨。")
                }
            }
            if #available(macOS 15, *) {
                option(selection.transcribe ? "同时翻译识别结果" : "翻译当前字幕", isOn: setting(\.translate))
                    .disabled(!selection.transcribe && !hasText && !selection.translate)
                    .accessibilityIdentifier("player-ai-translate")
                if !selection.transcribe && !hasText {
                    hint(AISubtitleSupport.current.missingTextHint(bitmap: controller.selectedSubtitleIsBitmap))
                }
                Divider()
                choice("原文") {
                    Picker("原文", selection: setting(\.source)) {
                        Text(controller.captionSource.title(fallback: session.fallback))
                            .tag(Optional<CaptionLanguage>.none)
                        ForEach(CaptionLanguage.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    .accessibilityIdentifier("player-ai-source")
                }
                if selection.translate {
                    choice("译为") {
                        CaptionLanguagePicker(title: "译为", selection: setting(\.target))
                            .accessibilityIdentifier("player-ai-target")
                    }
                    if SubtitleLanguagePair.canPreferQuality {
                        choice("翻译方式") {
                            TranslationQualityPicker(preferQuality: setting(\.preferQuality))
                        }
                    }
                }
                if selection.enabled {
                    if let pair, selection.transcribe || hasText {
                        SubtitleLanguageResources(pair: pair, showSpeech: selection.transcribe,
                                                  showTranslation: selection.translate, preferTinyASR: setting(\.preferTinyASR),
                                                  onRefresh: session.retry, onReady: session.resourcesReady)
                            .id(ResourcesID(pair: pair, selection: selection))
                    }
                    if let problem = session.speechProblem ?? session.translationProblem,
                       selection.transcribe || hasText {
                        Text(problem).foregroundStyle(.orange).font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if session.preparingSpeech {
                        hint("正在识别当前音轨…")
                    }
                }
            } else { hint("字幕翻译需要 macOS 15 或更高版本。") }
            Divider()
            if #available(macOS 26, *) {
                hint("仅对此次播放生效。语音识别会额外读取原片，音频与字幕只在本机处理。")
            } else {
                hint("仅对此次播放生效。文字字幕在本机翻译，原字幕保持不变。")
            }
        }
        // The icon-only playback dock hides menu indicators. Restore the
        // standard popup buttons and label colors inside its Mac popover.
        .buttonStyle(.automatic)
        .menuStyle(.automatic)
        .menuIndicator(.visible)
        .pickerStyle(.menu)
        .foregroundStyle(.primary)
        .toggleStyle(.switch)
        .controlSize(.regular)
        .font(.system(size: 13))
        .padding(18)
        .frame(width: 358)
    }

    private func option(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityLabel(title)
        .controlSize(.small)
    }

    private func choice<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title).accessibilityHidden(true)
            Spacer()
            content().labelsHidden().frame(width: 196, alignment: .trailing)
        }
    }

    private struct ResourcesID: Hashable {
        let pair: SubtitleLanguagePair
        let speech: Bool
        let translation: Bool
        init(pair: SubtitleLanguagePair, selection: AISubtitleSelection) {
            self.pair = pair
            speech = selection.transcribe
            translation = selection.translate
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct AISubtitleFeedback: View {
    @ObservedObject var session: AISubtitleSession
    var body: some View {
        if let problem = session.speechProblem ?? session.translationProblem {
            Label(problem, systemImage: "exclamationmark.circle")
                .font(.caption).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if session.preparingSpeech {
            Label("正在识别当前音轨…", systemImage: "waveform")
                .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct AISubtitleBlock: View {
    let translation: String?
    let transcript: String?
    let fontSize: CGFloat
    let yellow: Bool
    let opaque: Bool

    static func fontSize(in size: CGSize, presentation: SubtitlePresentation) -> CGFloat {
        max(13, min(44, size.width / 25, size.height * presentation.normalized.fontSize / 960))
    }

    var body: some View {
        VStack(spacing: 3) {
            if let translation {
                Text(verbatim: translation)
                    .font(.system(size: fontSize, weight: .semibold))
                    .accessibilityIdentifier("ai-translation")
            }
            if let transcript {
                Text(verbatim: transcript)
                    .font(.system(size: translation == nil ? fontSize : max(12, fontSize * 0.82), weight: .medium))
                    .accessibilityIdentifier("ai-transcript")
            }
        }
        .lineLimit(3).minimumScaleFactor(0.7)
        .multilineTextAlignment(.center)
        .foregroundStyle(yellow ? Color.yellow : .white)
        .padding(.vertical, 4).padding(.horizontal, 10)
        .background(Color.black.opacity(opaque ? 1 : 0.72),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// The overlay lives with the picture. Hiding the controls, entering full screen
/// or dismissing a popover must neither interrupt translation nor hide captions.
struct AISubtitleOverlay: View {
    @ObservedObject var session: AISubtitleSession
    let presentation: SubtitlePresentation
    let hasOriginal: Bool
    let topInset: CGFloat
    let bottomInset: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        GeometryReader { area in
            if session.speechText != nil || session.translatedText != nil {
                AISubtitleBlock(translation: session.translatedText, transcript: session.speechText,
                                fontSize: AISubtitleBlock.fontSize(in: area.size, presentation: presentation),
                                yellow: presentation.style == .yellow, opaque: opaque || contrast == .increased)
                .background(SeatSidebarGeometry(id: "ai-caption-block"))
                .frame(maxWidth: min(1_260, area.size.width * 0.92))
                .padding(.top, min(max(0, area.size.height - 40),
                                   max(hasOriginal ? area.size.height * 0.08 : 0, topInset)))
                .padding(.bottom, min(max(0, area.size.height - topInset - 40),
                                      max(hasOriginal ? 0 : area.size.height * 0.08, bottomInset)))
                .frame(width: area.size.width, height: area.size.height, alignment: hasOriginal ? .top : .bottom)
                .accessibilityElement(children: .contain)
            }
        }
        .background {
            if #available(macOS 15, *), let request = session.translationRequest {
                // Changing identity also cancels the previous translation task.
                // A late reply is independently rejected by the session.
                Color.clear.frame(width: 1, height: 1)
                    .translationTask(request.pair.configuration) { service in
                        do {
                            let result = try await service.translate(request.text)
                            if !Task.isCancelled { session.finish(request, result: result.targetText) }
                        } catch {
                            if !Task.isCancelled { session.finish(request, result: nil) }
                        }
                    }
                    .id(request.id)
            }
        }
        .allowsHitTesting(false)
    }
}
