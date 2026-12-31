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

    var resetExplanation: String {
        switch self {
        case .general:
            return "启动页、首页内容、片库显示和侧栏布局将恢复默认值。各片库已保存的排序和观看记录会保留。"
        case .controls where LocalPlaybackEngine.isAvailable:
            return "控制栏自动隐藏及延时、按钮布局、进度条和新播放窗口设置将恢复默认值。当前播放窗口的大小和位置不变。"
        default:
            return "只恢复本页设置。其他页面、服务器连接、观看记录和单片偏好会保留。"
        }
    }

    func restoringDefaults(in preferences: ApplicationPreferences,
                           canPreferQuality: Bool = SubtitleLanguagePair.canPreferQuality) -> ApplicationPreferences {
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
                #if !SEAT_OFFLINE_DEMO
                result.preloadNextEpisode = defaults.preloadNextEpisode
                #endif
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
            if !canPreferQuality { result.aiSubtitles.preferQuality = preferences.aiSubtitles.preferQuality }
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
        // Ask the selected form (including its footer and any save
        // error) for its ideal height. Cap the proposal before fixing it so
        // that only the form scrolls when the screen is shorter.
        .frame(width: 620)
        .frame(maxHeight: availableHeight)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(SettingsAppearance())
        .navigationTitle("设置")
        .background(SettingsWindowTitle(onLayout: fitWindow).frame(width: 0, height: 0))
        .accessibilityElement(children: .contain)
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
            // SwiftUI's Settings scene disables the yellow button by default.
            // A minimized window reopens in place via the normal Settings command.
            if window.styleMask.contains(.titled), !window.styleMask.contains(.miniaturizable) {
                window.styleMask.insert(.miniaturizable)
            }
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
            Divider()
            SettingsForm {
                switch page {
                case .general: general
                case .playback: playback
                case .controls: controls
                case .subtitles: subtitles
                case .aiSubtitles: AISubtitleSettings(model: model)
                case .about: AboutSettings(diagnostics: model.diagnostics)
                }
            }
            if page != .about { SettingsFooter(model: model, page: page) }
        }
        .background(.white)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-page-\(page.rawValue)")
    }

    private func preference<Value>(_ keyPath: WritableKeyPath<ApplicationPreferences, Value>) -> Binding<Value> {
        ApplicationPreferenceBinding.value(keyPath, model: model)
    }

    @ViewBuilder private var general: some View {
        SettingsRow("启动时打开") {
            Picker("启动时打开", selection: preference(\.startupPage)) {
                ForEach(StartupPage.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .settingsPicker()
            .accessibilityIdentifier("settings-startup-page")
            .help("可恢复上次浏览的页面和片库，不恢复详情、搜索或滚动位置。「继续观看」先显示本机保存的上次记录，再从服务器更新。")
        }

        SettingsDivider()
        SettingsRow("首页内容", labelID: "settings-home-content") {
            Toggle("显示片库精选", isOn: preference(\.showHomeRecommendations))
                .accessibilityIdentifier("settings-show-home-recommendations")
            Toggle("自动轮播精选", isOn: preference(\.autoRotateHomeRecommendations))
                .disabled(!model.applicationPreferences.showHomeRecommendations)
                .accessibilityIdentifier("settings-auto-rotate-home-recommendations")
                .help("关闭后仍可用封面的右键菜单切换精选，或用触控板左右轻扫。")
            Toggle("显示最近添加", isOn: preference(\.showRecentlyAdded))
                .accessibilityIdentifier("settings-show-recent")
            SettingsNote("精选和最近添加来自首页所选的片库。")
        }

        SettingsDivider()
        SettingsRow("默认片库排序", labelID: "settings-library") {
            Picker("默认片库排序", selection: preference(\.defaultLibrarySort)) {
                ForEach(LibrarySortOrder.allCases) { Text($0.label).tag($0) }
            }
            .settingsPicker()
            .accessibilityIdentifier("settings-library-sort")
            SettingsNote("仅用于首次打开的片库，已保存的排序不变。")
        }
        SettingsRow("海报大小") {
            Picker("海报大小", selection: preference(\.posterSize)) {
                ForEach(PosterSize.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .settingsPicker()
            .accessibilityIdentifier("settings-poster-size")
            .help("更改海报大小后，片库页面立即更新。")
        }
        SettingsRow("防剧透") {
            Toggle("隐藏未看单集的简介", isOn: preference(\.hideUnwatchedEpisodeOverview))
                .accessibilityIdentifier("settings-hide-episode-overview")
                .help("可在单集详情中临时显示。影片与整部剧集的简介不受影响。")
        }
    }

    @ViewBuilder private var playback: some View {
        SettingsRow("开始播放") {
            Toggle("记住播放器音量和静音状态", isOn: preference(\.rememberVolume))
                .accessibilityIdentifier("settings-remember-volume")
        }
        SettingsRow("续播时回看") {
            Picker("续播时回看", selection: preference(\.resumeRewindSeconds)) {
                Text("关闭").tag(0.0)
                Text("5 秒").tag(5.0)
                Text("10 秒").tag(10.0)
            }
            .settingsPicker(width: 100)
            .accessibilityIdentifier("settings-resume-rewind")
            SettingsNote("仅用于新窗口续播。跳过片头的设置优先。")
        }

        SettingsDivider()
        SettingsRow("连续播放") {
            Toggle("自动播放下一集", isOn: preference(\.autoPlayNextEpisode))
                .accessibilityIdentifier("settings-auto-next")
            SettingsNote("用于新窗口。播放时可单独调整“本次自动连播”。")
        }
        #if !SEAT_OFFLINE_DEMO
        if LocalPlaybackEngine.isAvailable {
            SettingsRow("预加载") {
                Toggle("预加载下一集", isOn: preference(\.preloadNextEpisode))
                    .accessibilityIdentifier("settings-preload-next")
                SettingsNote("仅标准 Emby 和 Jellyfin 连接支持。原画连播接近片尾时预读下一集，关闭本次连播即取消。")
                    .accessibilityIdentifier("settings-preload-help")
            }
        }
        #endif

        SettingsDivider()
        SettingsRow("离开观看") {
            Toggle("最小化播放窗口时暂停", isOn: preference(\.pauseWhenMinimized))
                .accessibilityIdentifier("settings-pause-minimized")
            SettingsNote(pauseWhenMinimizedHelp)
                .accessibilityIdentifier("settings-pause-minimized-help")
        }
        if LocalPlaybackEngine.isAvailable {
            SettingsRow("跳转步长") {
                HStack(spacing: 8) {
                    Text("快退")
                    secondsPicker("快退步长", value: preference(\.seekBackwardSeconds))
                        .accessibilityIdentifier("settings-seek-backward")
                    Text("快进").padding(.leading, 8)
                    secondsPicker("快进步长", value: preference(\.seekForwardSeconds))
                        .accessibilityIdentifier("settings-seek-forward")
                }
                SettingsNote("立即应用于本地播放器的快退、快进按钮和方向键。")
            }
            SettingsDivider()
            cacheSettings
        }
    }

    @ViewBuilder private var cacheSettings: some View {
        let settings = model.applicationPreferences.playbackCache
        SettingsRow("原画内存缓存") {
            Picker("原画内存缓存", selection: preference(\.playbackCache.mode)) {
                Text("智能（推荐）").tag(PlaybackCacheSettings.Mode.smart)
                Text("节省内存（64 MiB）").tag(PlaybackCacheSettings.Mode.economy)
                Text("大容量（512 MiB）").tag(PlaybackCacheSettings.Mode.large)
                Text("自定义").tag(PlaybackCacheSettings.Mode.custom)
            }
            .settingsPicker(width: 174)
            .accessibilityIdentifier("settings-cache-mode")
            if settings.mode == .smart {
                Toggle("弱网起播预缓冲", isOn: preference(\.playbackCache.adaptiveStartup))
                    .accessibilityIdentifier("settings-cache-startup")
                    .help("播放原画前，根据读取速度和码率预缓冲，额外等待不超过 12 秒。可在播放窗口跳过。")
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
            SettingsNote(settings.mode == .smart
                         ? "按码率和倍速预读约 30 秒，预读上限为 64–512 MiB。内存紧张时会降低上限。"
                         : "立即应用于原画播放。内存紧张时会降低预读上限，已读入的内容随播放逐步释放。")
                .accessibilityIdentifier("settings-cache-help")
        }
        SettingsRow("缓冲预览") {
            Toggle("缓冲时暂停加载进度预览图", isOn: preference(\.suspendPreviewsWhenBuffering))
                .accessibilityIdentifier("settings-cache-suspend-preview")
        }
    }

    private var pauseWhenMinimizedHelp: String {
        guard model.applicationPreferences.pauseWhenMinimized else { return "最小化窗口不会暂停播放。" }
        return LocalPlaybackEngine.isAvailable
            ? "还原后需手动播放。切换应用和原画画中画不受影响。"
            : "还原后需手动播放。切换应用不受影响。"
    }

    @ViewBuilder private var controls: some View {
        if LocalPlaybackEngine.isAvailable {
            SettingsRow("播放控制栏") {
                HStack(spacing: 10) {
                    Toggle("自动隐藏", isOn: preference(\.autoHideControls))
                        .accessibilityLabel("自动隐藏控制栏")
                        .accessibilityIdentifier("settings-auto-hide-controls")
                        .help("原画和兼容播放都可在指针移出播放窗口时隐藏控制栏。")
                    controlsDelay
                }
                SettingsNote(model.applicationPreferences.autoHideControls
                             ? "原画播放时指针静止才计时，暂停除外。兼容播放由系统计时。\n指针移出播放窗口立即隐藏，移回显示。"
                             : "原画控制栏始终显示，即使指针移出播放窗口。")
                    .accessibilityIdentifier("settings-controls-pointer-help")
            }
            PlaybackControlLayoutSettings(selection: preference(\.controlLayout))
            SettingsRow("进度条") {
                Toggle("悬停或拖动进度条时预览画面", isOn: preference(\.showSeekPreviews))
                    .accessibilityIdentifier("settings-seek-previews")
                    .help("预览会额外读取视频。关闭后仍显示目标时间。悬停不会跳转，点按或拖动后松开才会跳转。")
            }
            SettingsRow("进度条右侧显示") {
                Picker("进度条右侧显示", selection: preference(\.timeDisplay)) {
                    ForEach(PlaybackTimeDisplay.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .settingsPicker()
                .accessibilityIdentifier("settings-time-display")
            }

            SettingsDivider()
        }
        SettingsRow("新播放窗口") {
            Picker("新播放窗口", selection: preference(\.playbackWindowMode)) {
                ForEach(PlaybackWindowMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .settingsPicker()
            .accessibilityIdentifier("settings-playback-window-mode")
            .help("普通窗口默认按可用宽度的 90% 居中，高度不足时等比缩小。连续选集沿用当前窗口。")
            Toggle("新播放窗口保持最前", isOn: preference(\.keepPlaybackWindowOnTop))
                .accessibilityIdentifier("settings-window-on-top")
        }
        SettingsRow("当前播放窗口") {
            HStack {
                Button("重置播放器大小与位置") { model.resetPlaybackWindow() }
                    .disabled(model.player == nil)
                    .accessibilityIdentifier("settings-reset-player-window")
                    .help("按当前屏幕和影片比例重新居中。全屏时在退出全屏后应用")
                if model.player == nil { SettingsNote("播放时可用") }
            }
        }
    }

    private var controlsDelay: some View {
        let enabled = model.applicationPreferences.autoHideControls
        let seconds = "\(Int(model.applicationPreferences.controlsHideDelay)) 秒"
        return HStack(spacing: 6) {
            Text(seconds)
                .monospacedDigit()
                .foregroundStyle(.primary.opacity(enabled ? 1 : 0.6))
                .frame(width: 56, height: 22)
                .background(.primary.opacity(0.05), in: Capsule())
                .accessibilityHidden(true)
            Stepper("控制栏自动隐藏延时（秒）", value: preference(\.controlsHideDelay),
                    in: ApplicationPreferences.controlsHideDelayRange, step: 1)
                .labelsHidden()
                .accessibilityIdentifier("settings-controls-delay")
                .disabled(!enabled)
        }
        .help("原画播放时指针静止 1 至 10 秒后隐藏控制栏。操作控制栏时保持显示。")
    }

    @ViewBuilder private var subtitles: some View {
        SettingsRow("默认字幕") {
            Picker("默认字幕", selection: preference(\.subtitleMode)) {
                ForEach(DefaultSubtitleMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .settingsPicker()
            .accessibilityIdentifier("settings-subtitle-mode")
        }
        SettingsRow("首选字幕语言") {
            Picker("首选字幕语言", selection: preference(\.preferredSubtitleLanguage)) {
                ForEach(MediaLanguage.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .settingsPicker()
            .disabled(model.applicationPreferences.subtitleMode != .preferredLanguage)
            .accessibilityIdentifier("settings-subtitle-language")
            SettingsNote(model.applicationPreferences.subtitleMode == .preferredLanguage
                         ? "找不到匹配的字幕时，使用媒体默认字幕。"
                         : "将默认字幕设为“按首选语言”后可更改。")
        }
        SettingsRow("首选音轨语言") {
            Picker("首选音轨语言", selection: preference(\.preferredAudioLanguage)) {
                Text("媒体默认").tag(Optional<MediaLanguage>.none)
                ForEach(MediaLanguage.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
            }
            .settingsPicker()
            .accessibilityIdentifier("settings-audio-language")
            SettingsNote("下次新开本地播放窗口时生效。单片手动选择优先，可在字幕和音轨菜单中改为“跟随应用默认”。")
        }

        SettingsDivider()
        SettingsRow("默认字号") {
            Picker("默认字号", selection: preference(\.subtitleFontSize)) {
                ForEach([32.0, 48.0, 60.0, 72.0], id: \.self) { size in
                    Text("\(Int(size))").tag(size)
                }
            }
            .settingsPicker(width: 100)
            .accessibilityIdentifier("settings-subtitle-font-size")
        }
        SettingsRow("默认样式") {
            Picker("默认样式", selection: preference(\.subtitleStyle)) {
                ForEach(SubtitlePresentation.Style.allCases, id: \.self) { style in
                    Text(style.settingsLabel).tag(style)
                }
            }
            .settingsPicker()
            .accessibilityIdentifier("settings-subtitle-style")
            SubtitleStyleSample(presentation: model.applicationPreferences.subtitlePresentation)
            SettingsNote(model.applicationPreferences.subtitleStyle == .original
                         ? "原始样式保留文字字幕自带的排版，实际效果可能与示例不同。单片设置优先。"
                         : "下次播放时用于文字字幕。单片已设置的外观会保留。")
        }
    }

    private func secondsPicker(_ title: String, value: Binding<Double>) -> some View {
        Picker(title, selection: value) {
            ForEach([5.0, 10, 15, 30, 60], id: \.self) { Text("\(Int($0)) 秒").tag($0) }
        }
        .settingsPicker(width: 82)
    }
}

/// A local example only. No movie, subtitle track or decoder session is opened.
private struct SubtitleStyleSample: View {
    let presentation: SubtitlePresentation

    var body: some View {
        let style = presentation.style
        let caption = Text("这是一行示例字幕")
            .font(.system(size: presentation.fontSize / 2.7, weight: .medium))
        caption
            .foregroundStyle(style == .yellow ? Color(red: 1, green: 0.9, blue: 0) : .white)
            .background {
                if style == .outlined || style == .yellow {
                    ZStack {
                        ForEach([-1.0, 1.0], id: \.self) { offset in
                            caption.offset(x: offset)
                            caption.offset(y: offset)
                        }
                    }
                    .foregroundStyle(.black).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(style == .boxed ? .black.opacity(0.75) : .clear)
            .frame(width: 264, height: 64)
            .background(LinearGradient(colors: [Color(red: 0.21, green: 0.32, blue: 0.4),
                                                Color(red: 0.09, green: 0.14, blue: 0.19)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 7))
            .accessibilityLabel("文字字幕示例")
            .accessibilityValue("\(style.settingsLabel)，字号 \(Int(presentation.fontSize))")
            .accessibilityIdentifier("settings-subtitle-sample")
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
