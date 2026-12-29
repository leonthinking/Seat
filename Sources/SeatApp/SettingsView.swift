import SwiftUI
import SeatCore
import SeatPlayback

enum SettingsPage: String, CaseIterable, Identifiable {
    case general, playback, controls, subtitles, aiSubtitles, about

    static var availablePages: [Self] {
        pages(localDecoder: LocalPlaybackEngine.isAvailable, ai: .current)
    }

    static func pages(localDecoder: Bool, ai: AISubtitleSupport) -> [Self] {
        guard localDecoder else { return [.general, .playback, .controls, .about] }
        return ai == .none ? [.general, .playback, .controls, .subtitles, .about] : allCases
    }

    var id: Self { self }
    var title: String {
        switch self {
        case .general: return "通用"
        case .playback: return "播放"
        case .controls: return "播放器界面"
        case .subtitles: return "字幕与音轨"
        case .aiSubtitles: return "AI 字幕"
        case .about: return "关于"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .playback: return "play.circle"
        case .controls: return "rectangle.bottomthird.inset.filled"
        case .subtitles: return "captions.bubble"
        case .aiSubtitles: return "character.bubble"
        case .about: return "info.circle"
        }
    }

    func restoringDefaults(in preferences: ApplicationPreferences) -> ApplicationPreferences {
        var result = preferences
        let defaults = ApplicationPreferences()
        switch self {
        case .general:
            result.startupPage = defaults.startupPage
            result.sidebarWidth = defaults.sidebarWidth
            result.sidebarCollapsed = defaults.sidebarCollapsed
            result.defaultLibrarySort = defaults.defaultLibrarySort
            result.posterSize = defaults.posterSize
            result.showRecentlyAdded = defaults.showRecentlyAdded
            result.showHomeRecommendations = defaults.showHomeRecommendations
            result.autoRotateHomeRecommendations = defaults.autoRotateHomeRecommendations
            result.hideUnwatchedEpisodeOverview = defaults.hideUnwatchedEpisodeOverview
        case .playback:
            result.rememberVolume = defaults.rememberVolume
            result.resumeRewindSeconds = defaults.resumeRewindSeconds
            result.pauseWhenMinimized = defaults.pauseWhenMinimized
            result.autoPlayNextEpisode = defaults.autoPlayNextEpisode
            if LocalPlaybackEngine.isAvailable {
                result.preloadNextEpisode = defaults.preloadNextEpisode
                result.playbackCache = defaults.playbackCache
                result.suspendPreviewsWhenBuffering = defaults.suspendPreviewsWhenBuffering
                result.seekBackwardSeconds = defaults.seekBackwardSeconds
                result.seekForwardSeconds = defaults.seekForwardSeconds
            }
        case .controls:
            result.playbackWindowMode = defaults.playbackWindowMode
            result.keepPlaybackWindowOnTop = defaults.keepPlaybackWindowOnTop
            if LocalPlaybackEngine.isAvailable {
                result.autoHideControls = defaults.autoHideControls
                result.showSeekPreviews = defaults.showSeekPreviews
                result.controlLayout = defaults.controlLayout
                result.controlsHideDelay = defaults.controlsHideDelay
                result.timeDisplay = defaults.timeDisplay
            }
        case .subtitles:
            result.subtitleMode = defaults.subtitleMode
            result.preferredSubtitleLanguage = defaults.preferredSubtitleLanguage
            result.preferredAudioLanguage = defaults.preferredAudioLanguage
            result.subtitleFontSize = defaults.subtitleFontSize
            result.subtitleStyle = defaults.subtitleStyle
        case .aiSubtitles:
            result.aiSubtitles = defaults.aiSubtitles
        case .about:
            break
        }
        return result
    }
}

/// Each write merges with the latest saved value. A rejected save therefore
/// leaves every control reading the last successfully persisted preference.
@MainActor
enum ApplicationPreferenceBinding {
    static func value<Value>(_ keyPath: WritableKeyPath<ApplicationPreferences, Value>, model: ApplicationModel) -> Binding<Value> {
        Binding(get: { model.applicationPreferences[keyPath: keyPath] }, set: { value in
            var preferences = model.applicationPreferences
            preferences[keyPath: keyPath] = value
            _ = model.updateApplicationPreferences(preferences)
        })
    }
}

struct SeatSettingsView: View {
    @ObservedObject var model: ApplicationModel
    @State private var selection: SettingsPage
    @State private var availableHeight: CGFloat?
    private let visibleFrame: @MainActor (NSWindow) -> NSRect?

    init(model: ApplicationModel, initialPage: SettingsPage = .general,
         visibleFrame: @escaping @MainActor (NSWindow) -> NSRect? = { window in
             SeatSettingsView.displayFrame(for: window.frame, screens: NSScreen.screens.map { ($0.frame, $0.visibleFrame) },
                                           fallback: (window.screen ?? NSScreen.main)?.visibleFrame)
         }) {
        self.model = model
        self.visibleFrame = visibleFrame
        _selection = State(initialValue: SettingsPage.availablePages.contains(initialPage) ? initialPage : .general)
    }

    var body: some View {
        TabView(selection: $selection) {
            ForEach(SettingsPage.availablePages) { page in
                SettingsPageView(model: model, page: page)
                    .tabItem { Label(page.title, systemImage: page.symbol) }
                    .tag(page)
            }
        }
        .padding(.horizontal, 8)
        // Ask the selected grouped form (including its footer and any save
        // error) for its ideal height. Cap the proposal before fixing it so
        // that only the form scrolls when the screen is shorter.
        .frame(width: 620)
        .frame(maxHeight: availableHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("设置")
        .background(SettingsWindowTitle(onLayout: fitWindow).frame(width: 0, height: 0))
        .accessibilityIdentifier("application-settings")
    }

    static func displayFrame(for window: NSRect, screens: [(bounds: NSRect, visible: NSRect)], fallback: NSRect?) -> NSRect? {
        // TabView grows downward from a fixed top edge. AppKit can already
        // report the lower display when only the new bottom crosses the seam.
        // Read the current title bar so a deliberate move still changes screens.
        let title = NSPoint(x: window.midX, y: window.maxY - 1)
        return screens.first { $0.bounds.contains(title) }?.visible ?? fallback
    }

    private func fitWindow(_ window: NSWindow) {
        guard let visible = visibleFrame(window), !window.styleMask.contains(.fullScreen) else { return }
        let frame = window.frame
        let chrome = max(0, frame.height - window.contentLayoutRect.height)
        let limit = floor(visible.height - chrome)
        guard limit.isFinite, limit > 0 else { return }
        if availableHeight != limit { availableHeight = limit }

        // Keep the user's top edge unless the new tab would cross the Dock.
        guard frame.height <= visible.height else { return }
        let top = min(visible.maxY, max(frame.maxY, visible.minY + frame.height))
        if frame.maxY != top { window.setFrameTopLeftPoint(NSPoint(x: frame.minX, y: top)) }
    }
}

/// Settings adapts TabView to an AppKit tab controller whose default behavior
/// promotes the selected category title into the parent window title.
struct SettingsWindowTitle: NSViewRepresentable {
    let onLayout: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> TitleView { TitleView() }
    func updateNSView(_ view: TitleView, context: Context) {
        view.onLayout = onLayout
        view.applyTitle()
    }
    static func dismantleNSView(_ view: TitleView, coordinator: ()) { view.stopObserving() }

    final class TitleView: NSView {
        private var titleObservation: NSKeyValueObservation?
        var onLayout: (@MainActor (NSWindow) -> Void)?
        private var layoutPending = false

        func stopObserving() {
            NotificationCenter.default.removeObserver(self)
            titleObservation?.invalidate()
            titleObservation = nil
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else { return }
            // Settings can also write the window title directly after selecting
            // a tab. Correct that write synchronously, before another frame.
            // AppKit window mutations and their KVO callbacks run on the main actor.
            titleObservation = window.observe(\.title, options: [.new]) { [weak self] changedWindow, _ in
                MainActor.assumeIsolated {
                    guard let self, self.window === changedWindow, changedWindow.title != "设置" else { return }
                    self.applyTitle()
                }
            }
            applyTitle()
            let center = NotificationCenter.default
            for event in [NSWindow.didChangeScreenNotification, NSWindow.didResizeNotification,
                          NSWindow.didBecomeKeyNotification] {
                center.addObserver(self, selector: #selector(scheduleLayout), name: event, object: window)
            }
            center.addObserver(self, selector: #selector(scheduleLayout),
                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
            scheduleLayout()
        }

        @objc private func scheduleLayout() {
            guard !layoutPending else { return }
            layoutPending = true
            // Coalesce screen and resize notifications outside drag tracking.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                guard let self else { return }
                self.layoutPending = false
                guard self.titleObservation != nil, let window = self.window else { return }
                self.onLayout?(window)
            }
        }

        func applyTitle() {
            guard let window else { return }
            if let root = window.contentViewController { keepParentTitle(in: root) }
            if window.title != "设置" { window.title = "设置" }
        }

        private func keepParentTitle(in controller: NSViewController) {
            if let tabs = controller as? NSTabViewController {
                if tabs.canPropagateSelectedChildViewControllerTitle { tabs.canPropagateSelectedChildViewControllerTitle = false }
                if tabs.title != "设置" { tabs.title = "设置" }
                return
            }
            for child in controller.children { keepParentTitle(in: child) }
        }
    }
}

struct SettingsPageView: View {
    @ObservedObject var model: ApplicationModel
    let page: SettingsPage

    var body: some View {
        VStack(spacing: 0) {
            Form {
                switch page {
                case .general: general
                case .playback: playback
                case .controls: controls
                case .subtitles: subtitles
                case .aiSubtitles: AISubtitleSettings(model: model)
                case .about: AboutSettings(diagnostics: model.diagnostics)
                }
            }
            .formStyle(.grouped)
            .toggleStyle(.checkbox)
            .scrollContentBackground(.hidden)
            if page != .about {
                Divider().padding(.bottom, 8)
                if let error = model.preferencesError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.bottom, 12)
                        .accessibilityIdentifier("settings-save-error")
                }
                HStack {
                    Label("设置仅保存在此 Mac", systemImage: "laptopcomputer")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复此页默认") {
                        _ = model.updateApplicationPreferences(page.restoringDefaults(in: model.applicationPreferences))
                    }
                    .accessibilityHint("恢复“\(page.title)”的默认值，不影响其他页面")
                    .accessibilityIdentifier("settings-reset-\(page.rawValue)")
                    .help("仅恢复本页设置，保留服务器、观看进度、本剧跳过设置和各版本的字幕与音轨选择")
                }
                .padding(.horizontal, 20).padding(.bottom, 16)
            }
        }
        .accessibilityIdentifier("settings-page-\(page.rawValue)")
    }

    private func preference<Value>(_ keyPath: WritableKeyPath<ApplicationPreferences, Value>) -> Binding<Value> {
        ApplicationPreferenceBinding.value(keyPath, model: model)
    }

    private var general: some View {
        Group {
            Section {
                Picker("启动时打开", selection: preference(\.startupPage)) {
                    ForEach(StartupPage.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .accessibilityIdentifier("settings-startup-page")
                .help("可恢复上次浏览的页面和片库，不恢复详情、搜索或滚动位置。「继续观看」先显示本机保存的上次记录，再从服务器更新。")
            }
            Section {
                Toggle("显示片库精选", isOn: preference(\.showHomeRecommendations))
                    .accessibilityIdentifier("settings-show-home-recommendations")
                Toggle("自动轮播精选", isOn: preference(\.autoRotateHomeRecommendations))
                    .disabled(!model.applicationPreferences.showHomeRecommendations)
                    .accessibilityIdentifier("settings-auto-rotate-home-recommendations")
                    .help("关闭后仍可用封面的右键菜单切换精选，或用触控板左右轻扫。")
                Toggle("显示最近添加", isOn: preference(\.showRecentlyAdded))
                    .accessibilityIdentifier("settings-show-recent")
            } header: {
                Text("首页内容").accessibilityIdentifier("settings-home-content")
            } footer: {
                Text("更改立即生效。精选和最近添加来自首页所选的片库。")
            }
            Section {
                Picker("默认片库排序", selection: preference(\.defaultLibrarySort)) {
                    ForEach(LibrarySortOrder.allCases) { Text($0.label).tag($0) }
                }.accessibilityIdentifier("settings-library-sort")
                    .help("用于新打开的片库。")
                Picker("海报大小", selection: preference(\.posterSize)) {
                    ForEach(PosterSize.allCases, id: \.self) { Text($0.label).tag($0) }
                }.accessibilityIdentifier("settings-poster-size")
                    .help("更改立即生效。")
                Toggle("隐藏未看单集的简介", isOn: preference(\.hideUnwatchedEpisodeOverview))
                    .accessibilityIdentifier("settings-hide-episode-overview")
                    .help("可在单集详情中临时显示。影片与整部剧集的简介不受影响。")
            } header: {
                Text("片库").accessibilityIdentifier("settings-library")
            }
        }
    }

    private var playback: some View {
        Group {
            Section {
                Toggle("记住播放器音量和静音状态", isOn: preference(\.rememberVolume))
                    .accessibilityIdentifier("settings-remember-volume")
                Picker("续播时回看", selection: preference(\.resumeRewindSeconds)) {
                    Text("关闭").tag(0.0)
                    Text("5 秒").tag(5.0)
                    Text("10 秒").tag(10.0)
                }.accessibilityIdentifier("settings-resume-rewind")
            } header: {
                Text("开始播放")
            } footer: {
                Text("新播放窗口可沿用上次音量和静音状态。回看仅用于新窗口续播，跳过片头优先。")
            }
            Section {
                Toggle("自动播放下一集", isOn: preference(\.autoPlayNextEpisode))
                    .accessibilityIdentifier("settings-auto-next")
                #if !SEAT_OFFLINE_DEMO
                if LocalPlaybackEngine.isAvailable {
                    Toggle("预加载下一集", isOn: preference(\.preloadNextEpisode))
                        .accessibilityIdentifier("settings-preload-next")
                }
                #endif
            } header: {
                Text("连续播放")
            } footer: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("自动播放设置用于新窗口。播放器里的“本次自动连播”只影响当前窗口。")
                    #if !SEAT_OFFLINE_DEMO
                    if LocalPlaybackEngine.isAvailable {
                        Text("仅标准 Emby 和 Jellyfin 连接支持预加载。原画连播接近片尾时会预读下一集开头，关闭本次连播即取消。")
                            .accessibilityIdentifier("settings-preload-help")
                    }
                    #endif
                }
            }
            Section {
                Toggle("最小化播放窗口时暂停", isOn: preference(\.pauseWhenMinimized))
                    .accessibilityIdentifier("settings-pause-minimized")
            } header: {
                Text("离开观看")
            } footer: {
                if LocalPlaybackEngine.isAvailable {
                    Text("立即生效，恢复窗口后需手动播放。切换应用或使用原画画中画时可继续观看。")
                } else {
                    Text("立即生效，切换应用不受影响。恢复窗口后需手动播放。")
                }
            }
            if LocalPlaybackEngine.isAvailable {
                cacheAndSeeking
            }
        }
    }

    private var cacheAndSeeking: some View {
        let settings = model.applicationPreferences.playbackCache
        return Section {
            Picker("原画内存缓存", selection: preference(\.playbackCache.mode)) {
                Text("智能（推荐）").tag(PlaybackCacheSettings.Mode.smart)
                Text("节省内存（64 MiB）").tag(PlaybackCacheSettings.Mode.economy)
                Text("大容量（512 MiB）").tag(PlaybackCacheSettings.Mode.large)
                Text("自定义").tag(PlaybackCacheSettings.Mode.custom)
            }
            .accessibilityIdentifier("settings-cache-mode")
            HStack(spacing: 22) {
                if settings.mode == .smart {
                    Toggle("卡顿后临时增加预读", isOn: preference(\.playbackCache.extendOnStalls))
                        .accessibilityIdentifier("settings-cache-extend")
                        .help("播放因数据不足而暂停后，接下来两分钟尝试提前读取 60 秒的内容。")
                } else if settings.mode == .custom {
                    HStack(spacing: 8) {
                        Text("预读上限  \(settings.customMiB) MiB").monospacedDigit().accessibilityHidden(true)
                        Stepper("预读上限", value: preference(\.playbackCache.customMiB),
                                in: PlaybackCacheSettings.range, step: 16)
                            .labelsHidden()
                            .accessibilityIdentifier("settings-cache-limit")
                            .accessibilityValue("\(settings.customMiB) MiB")
                    }
                    .fixedSize()
                }
                Toggle("缓冲时暂停加载进度预览图", isOn: preference(\.suspendPreviewsWhenBuffering))
                    .accessibilityIdentifier("settings-cache-suspend-preview")
            }
            secondsPicker("快退步长", value: preference(\.seekBackwardSeconds), choices: [5, 10, 15, 30, 60])
                .accessibilityIdentifier("settings-seek-backward")
            secondsPicker("快进步长", value: preference(\.seekForwardSeconds), choices: [5, 10, 15, 30, 60])
                .accessibilityIdentifier("settings-seek-forward")
        } header: {
            Text("缓存与跳转")
        } footer: {
            VStack(alignment: .leading, spacing: 3) {
                Text(settings.mode == .smart
                     ? "按码率和倍速预读约 30 秒，预读上限为 64–512 MiB。内存紧张时会降低上限。"
                     : "立即应用于原画播放。内存紧张时会降低预读上限，已读入的内容随播放逐步释放。")
                Text("跳转步长立即应用于原画播放的快进、快退按钮和方向键。")
            }
        }
    }

    private var controls: some View {
        Group {
            if LocalPlaybackEngine.isAvailable {
                Section {
                    Toggle("自动隐藏控制栏", isOn: preference(\.autoHideControls))
                        .accessibilityIdentifier("settings-auto-hide-controls")
                        .help("原画播放和全屏时立即生效。兼容播放使用系统控制栏。")
                    Picker("播放时指针静止", selection: preference(\.controlsHideDelay)) {
                        ForEach([2.0, 3, 5, 8], id: \.self) { Text("\(Int($0)) 秒后隐藏").tag($0) }
                    }
                    .disabled(!model.applicationPreferences.autoHideControls)
                    .accessibilityIdentifier("settings-controls-delay")
                    .help("播放时指针停在画面内才计时，操作控制栏时保持显示。")
                    PlaybackControlLayoutSettings(selection: preference(\.controlLayout))
                    Toggle("悬停或拖动进度条时预览画面", isOn: preference(\.showSeekPreviews))
                        .accessibilityIdentifier("settings-seek-previews")
                        .help("预览会额外读取视频。关闭后仍显示目标时间。悬停不会跳转，点按或拖动后松开才会跳转。")
                    Picker("进度条右侧显示", selection: preference(\.timeDisplay)) {
                        ForEach(PlaybackTimeDisplay.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.accessibilityIdentifier("settings-time-display")
                } footer: {
                    Text(model.applicationPreferences.autoHideControls
                         ? "原画播放时，指针移出播放窗口立即隐藏，移回即显示。暂停时不计时。"
                         : "原画控制栏始终显示，即使指针移出播放窗口。")
                        .accessibilityIdentifier("settings-controls-pointer-help")
                }
            }
            Section {
                Picker("新播放窗口", selection: preference(\.playbackWindowMode)) {
                    ForEach(PlaybackWindowMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }.accessibilityIdentifier("settings-playback-window-mode")
                    .help("普通窗口默认按可用宽度的 90% 居中，高度不足时等比缩小。连续选集沿用当前窗口。")
                Toggle("新播放窗口保持最前", isOn: preference(\.keepPlaybackWindowOnTop))
                    .accessibilityIdentifier("settings-window-on-top")
                Button("重置播放器大小与位置") { model.resetPlaybackWindow() }
                    .disabled(model.player == nil)
                    .accessibilityIdentifier("settings-reset-player-window")
                    .help("按当前屏幕和影片比例重新居中。全屏时在退出全屏后应用")
            } header: {
                Text("窗口")
            }
        }
    }

    private var subtitles: some View {
        Group {
            Section {
                Picker("默认字幕", selection: preference(\.subtitleMode)) {
                    ForEach(DefaultSubtitleMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }.accessibilityIdentifier("settings-subtitle-mode")
                Picker("首选字幕语言", selection: preference(\.preferredSubtitleLanguage)) {
                    ForEach(MediaLanguage.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .disabled(model.applicationPreferences.subtitleMode != .preferredLanguage)
                .accessibilityIdentifier("settings-subtitle-language")
                Picker("首选音轨语言", selection: preference(\.preferredAudioLanguage)) {
                    Text("媒体默认").tag(Optional<MediaLanguage>.none)
                    ForEach(MediaLanguage.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                }.accessibilityIdentifier("settings-audio-language")
            } header: {
                Text("语言选择")
            } footer: {
                Text("下次新开本地播放窗口时生效。当前版本的手动选择优先。可在字幕和音轨菜单中选“跟随应用默认”。没有匹配语言时使用媒体默认。")
            }
            Section {
                Picker("默认字号", selection: preference(\.subtitleFontSize)) {
                    ForEach([32.0, 48.0, 60.0, 72.0], id: \.self) { size in
                        Text("\(Int(size))").tag(size)
                    }
                }.accessibilityIdentifier("settings-subtitle-font-size")
                Picker("默认样式", selection: preference(\.subtitleStyle)) {
                    ForEach(SubtitlePresentation.Style.allCases, id: \.self) { style in
                        Text(style.settingsLabel).tag(style)
                    }
                }.accessibilityIdentifier("settings-subtitle-style")
            } header: {
                Text("文字外观")
            } footer: {
                Text("仅用于新开本地播放窗口的文字字幕。各版本已设的字号和样式会保留，可在“字幕设置”中恢复应用默认。")
            }
        }
    }

    private func secondsPicker(_ title: String, value: Binding<Double>, choices: [Double]) -> some View {
        Picker(title, selection: value) {
            ForEach(choices, id: \.self) { Text("\(Int($0)) 秒").tag($0) }
        }
    }
}

private extension SubtitlePresentation.Style {
    var settingsLabel: String {
        switch self {
        case .original: return "原始样式"
        case .outlined: return "白字描边"
        case .boxed: return "黑底白字"
        case .yellow: return "黄色描边"
        }
    }
}
