import AppKit
import SeatPlayback
import SwiftUI

/// A menu captures the player it was built for. Keeping the references weak
/// lets both the preceding episode and a closed window go away during tracking.
@MainActor
struct PlaybackMenuTarget {
    fileprivate weak var interaction: PlaybackInteractionController?
    private weak var player: NativePlaybackController?

    struct State: Equatable {
        var windowAvailable = false
        var active = false
        var paused = true
        var muted = false
        var fullScreen = false
        var pictureInPicture = false
        var pinned = false
        var canSeek = false
        var canChangeRate = false
        var canChangeSubtitles = false
        var canUsePictureInPicture = false
        var canFit = false
        var canPin = false
        var hasPrevious = false
        var hasNext = false
        var hasEpisodes = false
        var back = "后退"
        var forward = "前进"
    }

    private(set) var state = State()

    init() {}

    init(_ interaction: PlaybackInteractionController, _ player: NativePlaybackController, enabled: Bool) {
        self.interaction = interaction
        self.player = player
        state.windowAvailable = enabled && player.localEngine != nil
        state.active = state.windowAvailable && player.isActive && !player.preparing && !player.stopping && !player.switchingEpisode
        state.paused = player.isPaused
        state.muted = player.volume == 0
        state.fullScreen = interaction.isFullScreen
        state.pictureInPicture = player.isInPictureInPicture
        state.pinned = player.isWindowOnTop
        state.canSeek = player.canSeek
        state.canChangeRate = !player.changingPlaybackRate
        state.canChangeSubtitles = player.canConfigureSubtitles && !player.changingTrack
        state.canUsePictureInPicture = player.canTogglePictureInPicture
        state.canFit = !state.fullScreen && player.canFitWindowToVideo
        state.canPin = !state.fullScreen && player.onToggleWindowOnTop != nil
        state.hasEpisodes = enabled && player.canSelectEpisode && player.episodeSequence?.orderedEpisodes.isEmpty == false
        state.hasPrevious = state.hasEpisodes && player.episodeNavigation.previous != nil
        state.hasNext = state.hasEpisodes && player.episodeNavigation.next != nil
        state.back = PlaybackSeekDirection.backward.label(in: player.interfacePreferences)
        state.forward = PlaybackSeekDirection.forward.label(in: player.interfacePreferences)
    }

    func allows(_ command: PlaybackCommand) -> Bool {
        // The window can leave full screen during loading or after failure.
        // Selecting a different episode is also a recovery path on either engine.
        switch command {
        case .chooseEpisode: return state.hasEpisodes
        case .previousEpisode: return state.hasPrevious
        case .nextEpisode: return state.hasNext
        case .toggleFullScreen: return state.windowAvailable
        case .exitFullScreen: return state.windowAvailable && state.fullScreen
        case .backward, .forward: return state.active && state.canSeek
        case .slower, .faster, .normalSpeed: return state.active && state.canChangeRate
        case .aiSubtitles: return state.active && state.canChangeSubtitles && AISubtitleSupport.current != .none
        case .subtitleAppearance: return state.active && state.canChangeSubtitles
        case .togglePictureInPicture: return state.active && state.canUsePictureInPicture
        case .toggleOnTop: return state.windowAvailable && state.canPin
        case .fitToVideo: return state.active && state.canFit
        case .togglePause, .volumeUp, .volumeDown, .mute, .keyboardHelp, .customizeControls:
            return state.active
        }
    }

    @discardableResult
    func perform(_ command: PlaybackCommand) -> Bool {
        guard allows(command), let player, let interaction else { return false }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return false }
        return interaction.perform(command, for: player)
    }

    fileprivate func matches(_ other: Self) -> Bool {
        player === other.player && interaction === other.interaction && state == other.state
    }
}

/// Only changes relevant to the menu bar are published, never the movie clock.
@MainActor
final class PlaybackMenuFocus: ObservableObject {
    static let shared = PlaybackMenuFocus()
    @Published private(set) var target = PlaybackMenuTarget()

    func update(_ value: PlaybackMenuTarget) {
        if !target.matches(value) { target = value }
    }

    func clear(_ owner: PlaybackInteractionController) {
        if target.interaction === owner { target = PlaybackMenuTarget() }
    }
}

@MainActor
struct PlaybackCommands: Commands {
    @ObservedObject private var focus = PlaybackMenuFocus.shared

    var body: some Commands {
        CommandMenu("播放") {
            if LocalPlaybackEngine.isAvailable {
                PlaybackMenuItems(target: focus.target, contextual: false)
            } else {
                PlaybackMenuItems(target: focus.target, contextual: false).episodeActions
            }
        }
    }
}

/// Use the same actions in the menu bar and on the video. Plain keys (Space,
/// arrows, P, …) stay window-local so they never become app-wide equivalents.
struct PlaybackMenuItems: View {
    let target: PlaybackMenuTarget
    let contextual: Bool

    var body: some View {
        let state = target.state
        item(state.paused ? "播放" : "暂停", .togglePause)
        if !contextual {
            item(state.back, .backward)
            item(state.forward, .forward)
        }
        item(state.muted ? "恢复音量" : "静音", .mute)
        Menu("播放速度") {
            item("减速", .slower)
            item("加速", .faster)
            item("恢复正常速度", .normalSpeed)
        }.disabled(!target.allows(.normalSpeed))
        if !contextual || state.hasEpisodes {
            Divider()
            episodeActions
        }
        Divider()
        if AISubtitleSupport.current != .none {
            item("AI 字幕…", .aiSubtitles, shortcut: KeyboardShortcut("a", modifiers: [.command, .shift]))
        }
        item("字幕设置…", .subtitleAppearance)
        Divider()
        item(state.pictureInPicture ? "退出画中画" : "进入画中画", .togglePictureInPicture)
        item(state.fullScreen ? "退出全屏" : "进入全屏", .toggleFullScreen)
        if !contextual || !state.fullScreen {
            item(state.pinned ? "取消窗口置顶" : "窗口置顶", .toggleOnTop)
            item("窗口适配画面", .fitToVideo)
        }
        Divider()
        item("自定义控制栏…", .customizeControls)
        if !contextual { item("播放快捷键…", .keyboardHelp) }
    }

    @ViewBuilder var episodeActions: some View {
        item("选集…", .chooseEpisode, shortcut: KeyboardShortcut("e", modifiers: [.command, .shift]))
        if !contextual || target.state.hasPrevious {
            item("上一集", .previousEpisode, shortcut: KeyboardShortcut(.leftArrow, modifiers: [.command, .option]))
        }
        if !contextual || target.state.hasNext {
            item("下一集", .nextEpisode, shortcut: KeyboardShortcut(.rightArrow, modifiers: [.command, .option]))
        }
    }

    private func item(_ label: String, _ command: PlaybackCommand, shortcut: KeyboardShortcut? = nil) -> some View {
        Button(label) { target.perform(command) }
            .keyboardShortcut(contextual ? nil : shortcut)
            .disabled(!target.allows(command))
    }
}
