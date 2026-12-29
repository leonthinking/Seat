import AppKit
import AVKit
import XCTest
import SeatCore
import SeatPlayback
@testable import SeatApp

final class PlaybackInteractionTests: XCTestCase {
    private var activeKeyPlayback: PlaybackControlsVisibility.Conditions {
        .init(activePlayback: true, keyWindow: true)
    }

    func testControlsHideExactlyAtThreeSecondsAndTicksDoNotResetDeadline() {
        var policy = PlaybackControlsVisibility()
        policy.update(activeKeyPlayback, now: 100)
        XCTAssertTrue(policy.isVisible(now: 102.999))
        policy.update(activeKeyPlayback, now: 102.999)
        XCTAssertEqual(policy.lastActivity, 100, "Repeated state sampling must not postpone hiding")
        XCTAssertFalse(policy.isVisible(now: 103))
        XCTAssertFalse(policy.isVisible(now: 200))
    }

    func testLeavingPlayerBypassesEveryIdleDelayAndReturningStartsANewInterval() {
        for seconds in 1...10 {
            let delay = TimeInterval(seconds)
            var policy = PlaybackControlsVisibility()
            var state = activeKeyPlayback
            policy.configure(autoHide: true, delay: delay, now: 0)
            policy.update(state, now: 0)
            state.pointerOutside = true
            policy.update(state, now: 0.25)
            XCTAssertFalse(policy.isVisible(now: 0.25))
            policy.activity(now: 0.5)
            XCTAssertFalse(policy.isVisible(now: 0.5), "A late control callback cannot wake a player under another window")
            state.pointerOutside = false
            policy.update(state, now: 1)
            XCTAssertTrue(policy.isVisible(now: 1))
            XCTAssertTrue(policy.isVisible(now: 1 + delay - 0.01))
            XCTAssertFalse(policy.isVisible(now: 1 + delay))
        }
    }

    func testPointerExitWhilePausedHonorsInteractionsAndAlwaysVisibleMode() {
        var policy = PlaybackControlsVisibility()
        var paused = PlaybackControlsVisibility.Conditions(keyWindow: true, pointerOutside: true)
        policy.update(paused, now: 0)
        XCTAssertFalse(policy.isVisible(now: 0))
        paused.keyWindow = false
        policy.update(paused, now: 1)
        XCTAssertFalse(policy.isVisible(now: 1))
        for state in [PlaybackControlsVisibility.Conditions(blocked: true, pointerOutside: true),
                      .init(transitioning: true, pointerOutside: true)] {
            policy.update(state, now: 2)
            XCTAssertTrue(policy.isVisible(now: 20))
            policy.update(paused, now: 21)
            XCTAssertFalse(policy.isVisible(now: 21))
        }
        policy.configure(autoHide: false, delay: 8, now: 22)
        XCTAssertTrue(policy.isVisible(now: 100))
        policy.configure(autoHide: true, delay: 8, now: 101)
        XCTAssertFalse(policy.isVisible(now: 101))
        paused.pointerOutside = false
        policy.update(paused, now: 102)
        XCTAssertTrue(policy.isVisible(now: 200))
    }

    func testActivityRevealsControlsAndStartsACompleteNewIdlePeriod() {
        var policy = PlaybackControlsVisibility()
        policy.update(activeKeyPlayback, now: 10)
        XCTAssertFalse(policy.isVisible(now: 13))
        policy.activity(now: 13.25)
        XCTAssertTrue(policy.isVisible(now: 13.25))
        XCTAssertTrue(policy.isVisible(now: 16.249))
        XCTAssertFalse(policy.isVisible(now: 16.25))
    }

    func testControlHideDelayCanChangeDuringPlaybackWithoutAnImmediateDisappearance() {
        var policy = PlaybackControlsVisibility()
        policy.update(activeKeyPlayback, now: 100)
        policy.configure(autoHide: true, delay: 8, now: 102)
        XCTAssertTrue(policy.isVisible(now: 109.999))
        XCTAssertFalse(policy.isVisible(now: 110))
        policy.configure(autoHide: true, delay: 2, now: 111)
        XCTAssertTrue(policy.isVisible(now: 112.999), "Reducing the setting still grants a complete new idle interval")
        XCTAssertFalse(policy.isVisible(now: 113))
        policy.configure(autoHide: true, delay: 2, now: 114)
        XCTAssertFalse(policy.isVisible(now: 114), "Unchanged preferences sampled on every playback tick must not reset the timer")
    }

    func testDisablingAutoHideKeepsControlsVisibleAndReenablingStartsFresh() {
        var policy = PlaybackControlsVisibility()
        policy.update(activeKeyPlayback, now: 0)
        XCTAssertFalse(policy.isVisible(now: 3))
        policy.configure(autoHide: false, delay: 5, now: 4)
        XCTAssertTrue(policy.isVisible(now: 100_000))
        policy.configure(autoHide: true, delay: 5, now: 100_001)
        XCTAssertTrue(policy.isVisible(now: 100_005.999))
        XCTAssertFalse(policy.isVisible(now: 100_006))
        var blocked = activeKeyPlayback
        blocked.blocked = true
        policy.update(blocked, now: 100_007)
        XCTAssertTrue(policy.isVisible(now: 1_000_000), "Configured hiding must preserve hover, scrubbing and menu protection")
    }

    func testInvalidHideDelayUsesSafeDefaultInsteadOfDisablingVisibilityPolicy() {
        for invalid in [Double.nan, Double.infinity, -Double.infinity, 0, -5] {
            var policy = PlaybackControlsVisibility()
            policy.update(activeKeyPlayback, now: 10)
            policy.configure(autoHide: true, delay: invalid, now: 10)
            XCTAssertTrue(policy.isVisible(now: 12.999))
            XCTAssertFalse(policy.isVisible(now: 13))
        }
    }

    @MainActor
    func testSeekActionsUseIndependentLiveIntervalsAndSupportedSymbols() throws {
        _ = NSApplication.shared
        let controller = try makeController()
        var preferences = ApplicationPreferences()
        preferences.seekBackwardSeconds = 5
        preferences.seekForwardSeconds = 60
        controller.updateInterfacePreferences(preferences)
        XCTAssertEqual(PlaybackSeekDirection.backward.target(from: 100, preferences: controller.interfacePreferences), 95)
        XCTAssertEqual(PlaybackSeekDirection.forward.target(from: 100, preferences: controller.interfacePreferences), 160)
        XCTAssertEqual(PlaybackSeekDirection.backward.label(in: controller.interfacePreferences), "后退 5 秒")
        XCTAssertEqual(PlaybackSeekDirection.forward.label(in: controller.interfacePreferences), "前进 60 秒")
        XCTAssertEqual(controller.playbackDefaults.seekForwardSeconds, 10, "Live controls must not be read from the session's earlier defaults")

        for interval: Double in [5, 10, 15, 30, 60] {
            preferences.seekBackwardSeconds = interval
            preferences.seekForwardSeconds = interval
            controller.updateInterfacePreferences(preferences)
            for direction in PlaybackSeekDirection.allCases {
                XCTAssertNotNil(NSImage(systemSymbolName: direction.symbol(in: controller.interfacePreferences), accessibilityDescription: nil),
                                "Every interval offered by Settings needs a real transport symbol")
                XCTAssertEqual(direction.seconds(in: controller.interfacePreferences), interval)
            }
        }
    }

    func testHeaderAndBottomHoverExitsCannotReleaseAnotherActiveRegion() {
        var hover = PlaybackControlsHover()
        XCTAssertFalse(hover.isHovered)
        hover.set(true, owner: "playback-controls")
        hover.set(true, owner: "episode-header")
        hover.set(false, owner: "playback-controls")
        XCTAssertTrue(hover.isHovered, "A delayed bottom-bar exit must preserve the header hover")
        hover.set(false, owner: "playback-controls")
        XCTAssertTrue(hover.isHovered, "Repeated exits are idempotent")
        hover.set(true, owner: "playback-controls")
        hover.set(false, owner: "episode-header")
        XCTAssertTrue(hover.isHovered, "A delayed header exit must preserve the bottom-bar hover")
        hover.set(false, owner: "playback-controls")
        XCTAssertFalse(hover.isHovered)
        hover.set(true, owner: "episode-header")
        hover.reset()
        XCTAssertFalse(hover.isHovered, "Window detach/fullscreen transitions clear obsolete regions")
    }

    @MainActor
    func testTimelineAndDockKeepSeparateHoverUntilExitOrWindowDeactivation() throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let controller = try makeController()
        let interaction = PlaybackInteractionController()
        interaction.attach(to: window, controller: controller)
        defer { interaction.detach(); window.close() }
        interaction.setControlsHovered(true, owner: "playback-timeline")
        interaction.setControlsHovered(true)
        interaction.setControlsHovered(false, owner: "playback-timeline")
        XCTAssertTrue(interaction.controlsHover.isHovered, "A delayed timeline exit must not release the dock")
        interaction.setControlsHovered(true, owner: "playback-timeline")
        interaction.setControlsHovered(false)
        XCTAssertTrue(interaction.controlsHover.isHovered)
        window.simulatedKeyWindow = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        window.simulatedKeyWindow = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertFalse(interaction.controlsHover.isHovered, "Returning to the player must not pin a stale hover")
    }

    @MainActor
    func testTimelineAndDockCannotRestoreStaleHoverWhileDraggingOutside() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let player = try makeController()
        let engine = try LocalPlaybackEngine()
        let interaction = PlaybackInteractionController()
        defer { interaction.detach(); engine.shutdown(); window.close() }
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        player.preparing = false
        interaction.attach(to: window, controller: player)
        interaction.setControlsHovered(true, owner: "playback-timeline")
        interaction.setScrubbing(true)
        interaction.setControlsHovered(true)
        interaction.setPointerOutside(true)
        XCTAssertFalse(interaction.controlsHover.isHovered)
        XCTAssertTrue(interaction.controlsVisible, "Dragging keeps the controls visible until release")
        interaction.setControlsHovered(false, owner: "playback-timeline")
        interaction.setControlsHovered(true) // Late SwiftUI enter as the dock reflows.
        XCTAssertFalse(interaction.controlsHover.isHovered)
        interaction.setScrubbing(false)
        XCTAssertFalse(interaction.controlsVisible)
        XCTAssertFalse(interaction.canHoverTimeline)
        interaction.setPointerOutside(false)
        XCTAssertTrue(interaction.controlsVisible)
        XCTAssertTrue(interaction.canHoverTimeline)
        XCTAssertFalse(interaction.controlsHover.isHovered)
    }

    func testLastHoverExitStartsACompleteNewHideDelay() {
        var hover = PlaybackControlsHover()
        var policy = PlaybackControlsVisibility()
        var conditions = activeKeyPlayback
        policy.update(conditions, now: 0)
        XCTAssertFalse(policy.isVisible(now: 3))
        hover.set(true, owner: "episode-header")
        hover.set(true, owner: "playback-controls")
        conditions.blocked = hover.isHovered
        policy.update(conditions, now: 4)
        XCTAssertTrue(policy.isVisible(now: 100))
        hover.set(false, owner: "playback-controls")
        conditions.blocked = hover.isHovered
        policy.update(conditions, now: 101)
        XCTAssertTrue(policy.isVisible(now: 1_000), "The remaining header hover keeps controls visible beyond the idle deadline")
        hover.set(false, owner: "episode-header")
        conditions.blocked = hover.isHovered
        policy.update(conditions, now: 1_001)
        XCTAssertTrue(policy.isVisible(now: 1_003.999))
        XCTAssertFalse(policy.isVisible(now: 1_004))
    }

    func testPausedUnfocusedBlockedAndTransitioningConditionsEachPreventHiding() {
        var exceptions: [PlaybackControlsVisibility.Conditions] = []
        var state = activeKeyPlayback; state.activePlayback = false; exceptions.append(state)
        state = activeKeyPlayback; state.keyWindow = false; exceptions.append(state)
        state = activeKeyPlayback; state.blocked = true; exceptions.append(state)
        state = activeKeyPlayback; state.transitioning = true; exceptions.append(state)
        for exception in exceptions {
            var policy = PlaybackControlsVisibility()
            policy.update(activeKeyPlayback, now: 0)
            XCTAssertFalse(policy.isVisible(now: 3))
            policy.update(exception, now: 5)
            XCTAssertTrue(policy.isVisible(now: 5))
            XCTAssertTrue(policy.isVisible(now: 1_000), "Every individual blocker must hold visibility")
            policy.update(activeKeyPlayback, now: 1_001)
            XCTAssertTrue(policy.isVisible(now: 1_003.999), "Resuming eligible playback grants a fresh idle period")
            XCTAssertFalse(policy.isVisible(now: 1_004))
        }
    }

    func testFullscreenTransitionKeepsControlsVisibleAndRestartsWindowedIdleDeadline() {
        var policy = PlaybackControlsVisibility()
        XCTAssertTrue(policy.isVisible(now: 1_000_000))
        policy.update(activeKeyPlayback, now: 20)
        XCTAssertFalse(policy.isVisible(now: 24))
        var leaving = activeKeyPlayback; leaving.transitioning = true
        policy.update(leaving, now: 25)
        XCTAssertTrue(policy.isVisible(now: 100))
        leaving.transitioning = false
        policy.update(leaving, now: 101)
        XCTAssertTrue(policy.isVisible(now: 103.999))
        XCTAssertFalse(policy.isVisible(now: 104))
    }

    func testAllDocumentedShortcutsResolveToTheirActions() {
        let mappings: [(UInt16, String?, PlaybackCommand)] = [
            (49, " ", .togglePause), (123, nil, .backward), (124, nil, .forward),
            (125, nil, .volumeDown), (126, nil, .volumeUp), (46, "m", .mute),
            (3, "f", .toggleFullScreen), (33, "[", .slower), (30, "]", .faster),
            (29, "0", .normalSpeed), (53, nil, .exitFullScreen), (35, "p", .togglePictureInPicture)
        ]
        for (code, characters, expected) in mappings {
            XCTAssertEqual(resolve(code, characters: characters), expected)
        }
        XCTAssertEqual(resolve(0, characters: "M"), .mute, "Caps Lock should not remove letter shortcuts")
        XCTAssertEqual(resolve(0, characters: "F"), .toggleFullScreen)
        XCTAssertEqual(resolve(35, characters: "P"), .togglePictureInPicture)
        XCTAssertEqual(resolve(49, characters: "m"), .togglePause, "Physical navigation keys take priority over translated characters")
        XCTAssertNil(resolve(0, characters: "x"))
        XCTAssertNil(resolve(0, characters: nil))
    }

    func testEditingAndModifiedShortcutsAreReturnedToTheirOriginalResponder() {
        let keys: [(UInt16, String?)] = [(49, " "), (123, nil), (124, nil), (125, nil), (126, nil),
                                       (53, nil), (46, "m"), (3, "f"), (35, "p"), (33, "["), (30, "]"), (29, "0")]
        for (code, characters) in keys {
            XCTAssertNil(resolve(code, characters: characters, eligible: false))
            for modifier: NSEvent.ModifierFlags in [.command, .control, .option, .shift, [.command, .shift]] {
                XCTAssertNil(resolve(code, characters: characters, modifiers: modifier))
            }
        }
        XCTAssertEqual(resolve(126, modifiers: [.numericPad, .function]), .volumeUp,
                       "AppKit's standard arrow-key flags are not user shortcut modifiers")
        XCTAssertEqual(resolve(46, characters: "M", modifiers: .capsLock), .mute)
    }

    func testEscapeOnlyExitsFullScreenAndNeverClosesANormalWindow() {
        XCTAssertNil(resolve(53, fullScreen: false))
        XCTAssertEqual(resolve(53, fullScreen: true), .exitFullScreen)
        XCTAssertNil(resolve(53, eligible: false, fullScreen: true))
    }

    func testOnlyVolumeKeysAcceptAutomaticKeyRepeat() {
        XCTAssertEqual(resolve(125, isRepeat: true), .volumeDown)
        XCTAssertEqual(resolve(126, isRepeat: true), .volumeUp)
        for (code, characters): (UInt16, String?) in [(49, " "), (123, nil), (124, nil), (53, nil),
                                                    (46, "m"), (3, "f"), (35, "p"), (33, "["), (30, "]"), (29, "0")] {
            XCTAssertNil(resolve(code, characters: characters, isRepeat: true))
        }
    }

    @MainActor
    func testVolumeClampingAndMuteRestoreTheLastNonzeroVolume() throws {
        let controller = try makeController()
        controller.setVolume(0.35)
        controller.toggleMute()
        XCTAssertEqual(controller.volume, 0)
        controller.toggleMute()
        XCTAssertEqual(controller.volume, 0.35, accuracy: 0.0001)
        controller.setVolume(4)
        XCTAssertEqual(controller.volume, 1)
        controller.setVolume(-4)
        XCTAssertEqual(controller.volume, 0)
        controller.toggleMute()
        XCTAssertEqual(controller.volume, 1)
        controller.setVolume(0.2)
        for invalid in [Double.nan, Double.infinity, -Double.infinity] { controller.setVolume(invalid) }
        XCTAssertEqual(controller.volume, 0.2)
        controller.setVolume(0)
        controller.toggleMute()
        XCTAssertEqual(controller.volume, 0.2, "Dragging the slider to zero keeps the earlier audible level")
    }

    @MainActor
    func testWindowExitClearsHoverAndProtectsDragsMenusAndKeyboardPanelsUntilDismissal() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let player = try makeController(episode: true)
        let interaction = PlaybackInteractionController()
        let engine = try LocalPlaybackEngine()
        defer { interaction.detach(); engine.shutdown(); window.close() }
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        player.preparing = false
        interaction.attach(to: window, controller: player)
        XCTAssertTrue(player.isPaused)
        interaction.setControlsHovered(true, owner: "episode-header")
        interaction.setPointerOutside(true)
        XCTAssertFalse(interaction.controlsVisible)
        interaction.setControlsHovered(true)
        interaction.setControlsHovered(false, owner: "episode-header")
        XCTAssertFalse(interaction.controlsVisible)
        window.simulatedKeyWindow = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(interaction.controlsVisible)
        interaction.setPointerOutside(false)
        XCTAssertTrue(interaction.controlsVisible)
        window.simulatedKeyWindow = true
        interaction.setScrubbing(true)
        interaction.setPointerOutside(true)
        XCTAssertTrue(interaction.controlsVisible)
        interaction.setScrubbing(false)
        XCTAssertFalse(interaction.controlsVisible)
        let menu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        XCTAssertTrue(interaction.controlsVisible)
        interaction.setPopoverOpen(true, owner: "info")
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertTrue(interaction.controlsVisible)
        interaction.setPopoverOpen(false, owner: "info")
        XCTAssertFalse(interaction.controlsVisible)
        XCTAssertTrue(interaction.perform(.chooseEpisode, for: player))
        XCTAssertTrue(interaction.controlsVisible)
        interaction.showEpisodePicker = false
        XCTAssertFalse(interaction.controlsVisible)
        XCTAssertTrue(interaction.perform(.customizeControls, for: player))
        XCTAssertTrue(interaction.controlsVisible)
        interaction.commandPanel = nil
        XCTAssertFalse(interaction.controlsVisible)
        XCTAssertTrue(player.isPaused)
        XCTAssertNil(player.manualSeekTarget)
    }

    @MainActor
    func testWindowExitReleasesInactiveKeyboardFocusAndOnlyItsOwnMouseMoveRestoresControls() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let other = makeWindow()
        let player = try makeController()
        let engine = try LocalPlaybackEngine()
        let interaction = PlaybackInteractionController()
        defer { interaction.detach(); engine.shutdown(); window.close(); other.close() }
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        player.preparing = false
        interaction.attach(to: window, controller: player)
        window.simulatedFirstResponder = NSSlider()
        let arrow = try event(window, keyCode: 124)
        XCTAssertTrue(interaction.handle(arrow) === arrow)
        interaction.setPointerOutside(true)
        XCTAssertTrue(interaction.controlsVisible, "Keep the focused slider available during keyboard adjustment")
        window.simulatedKeyWindow = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(interaction.controlsVisible)
        window.simulatedKeyWindow = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertFalse(interaction.controlsVisible, "A stale first responder must not pin the controls after returning")
        func move(_ target: NSWindow, x: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: x, y: 140),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            XCTAssertTrue(interaction.handle(event) === event)
        }
        try move(other, x: 100)
        try move(window, x: -10)
        XCTAssertFalse(interaction.controlsVisible)
        try move(window, x: 100)
        XCTAssertTrue(interaction.controlsVisible, "A missed enter event must not leave controls hidden")
    }

    @MainActor
    func testNestedSliderAndPopoverTrackingRechecksTheEdgeAtRelease() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let player = try makeController()
        let engine = try LocalPlaybackEngine()
        let interaction = PlaybackInteractionController()
        defer { interaction.detach(); engine.shutdown(); window.close() }
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        player.preparing = false
        let inside = NSPoint(x: 100, y: 100)
        let outside = NSPoint(x: 100, y: -8)
        window.simulatedMousePosition = inside
        window.orderFront(nil)
        interaction.attach(to: window, controller: player)
        interaction.setScrubbing(true)
        window.simulatedMousePosition = outside
        XCTAssertTrue(interaction.controlsVisible)
        interaction.setScrubbing(false)
        XCTAssertFalse(interaction.controlsVisible, "Tracking swallowed exit, release must still hide")
        interaction.setPopoverOpen(true)
        window.simulatedMousePosition = inside
        interaction.setPopoverOpen(false)
        XCTAssertTrue(interaction.controlsVisible, "Tracking swallowed entry, dismissal must still restore")
        interaction.commandPanel = .layout
        window.simulatedMousePosition = outside
        interaction.commandPanel = nil
        XCTAssertFalse(interaction.controlsVisible)
    }

    @MainActor
    func testCompatibilityWindowHidesTheSystemTransportAndTitleTogetherWithoutReplacingThePlayer() throws {
        _ = NSApplication.shared
        let controller = try makeController()
        controller.preparing = false
        let owner = PlaybackWindowController(controller: controller, onClosing: { _ in }, onClose: { _ in })
        let window = try XCTUnwrap(owner.window)
        defer {
            owner.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
            window.delegate = nil
            window.close()
        }
        let content = try XCTUnwrap(window.contentView)
        let interaction = try XCTUnwrap(content.trackingAreas.compactMap { $0.owner as? PlaybackInteractionController }.first)
        func video(in view: NSView) -> AVPlayerView? {
            if let player = view as? AVPlayerView { return player }
            return view.subviews.lazy.compactMap { video(in: $0) }.first
        }
        content.layoutSubtreeIfNeeded()
        let transport = try XCTUnwrap(video(in: content))
        let info = try XCTUnwrap(window.titlebarAccessoryViewControllers.first?.view)
        func check(_ visible: Bool, line: UInt = #line) {
            content.layoutSubtreeIfNeeded()
            XCTAssertEqual(window.titleVisibility, visible ? .visible : .hidden, line: line)
            XCTAssertEqual(info.isHidden, !visible, line: line)
            XCTAssertTrue(video(in: content) === transport, line: line)
            XCTAssertTrue(transport.player === controller.player, line: line)
            XCTAssertEqual(transport.controlsStyle, visible ? .floating : .none, line: line)
            XCTAssertTrue(transport.showsFullScreenToggleButton, line: line)
            XCTAssertTrue(transport.allowsPictureInPicturePlayback, line: line)
            XCTAssertEqual(controller.player.rate, 0, line: line)
        }
        check(true)
        interaction.setPointerOutside(true)
        check(false)
        interaction.setPopoverOpen(true, owner: "info")
        check(true)
        interaction.setPopoverOpen(false, owner: "info")
        check(false)
        interaction.setPointerOutside(false)
        check(true)
    }

    @MainActor
    func testCompatibilityGlassHidesOnlyTheTransportDetachedByThisStyleChange() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Liquid Glass requires macOS 26") }
        _ = NSApplication.shared
        let window = makeWindow()
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        let overlay = NSView()
        root.addSubview(overlay)
        func panel(in parent: NSView) -> (shell: NSGlassEffectContainerView, controls: NSView) {
            let controls = NSView()
            controls.addSubview(NSButton())
            controls.addSubview(NSSlider())
            let glass = NSGlassEffectView()
            glass.contentView = controls
            let shell = NSGlassEffectContainerView()
            shell.contentView = glass
            parent.addSubview(shell)
            return (shell, controls)
        }
        let overlayPanel = panel(in: overlay)
        let alreadyHidden = panel(in: root)
        alreadyHidden.shell.isHidden = true
        let idle = panel(in: root)
        idle.controls.removeFromSuperview()
        let captions = panel(in: root)
        captions.controls.subviews = [NSTextField(labelWithString: "Captions")]
        let transport = panel(in: root)
        root.layoutSubtreeIfNeeded()
        let coordinator = PlaybackTransportGlass()
        coordinator.hidingControls(in: root, excluding: overlay) {
            overlayPanel.controls.removeFromSuperview()
            alreadyHidden.controls.removeFromSuperview()
            captions.controls.removeFromSuperview()
            transport.controls.removeFromSuperview()
        }
        XCTAssertTrue(transport.shell.isHidden)
        XCTAssertTrue(alreadyHidden.shell.isHidden)
        XCTAssertFalse(overlayPanel.shell.isHidden)
        XCTAssertFalse(idle.shell.isHidden)
        XCTAssertFalse(captions.shell.isHidden)
        XCTAssertFalse(root.isHidden)
        coordinator.restore()
        XCTAssertFalse(transport.shell.isHidden)
        XCTAssertTrue(alreadyHidden.shell.isHidden, "Do not reveal panels hidden by AVKit")
        transport.shell.isHidden = true
        coordinator.restore()
        XCTAssertTrue(transport.shell.isHidden, "Restore ownership ends on re-entry")

        let autoHidden = panel(in: root)
        coordinator.hidingControls(in: root, excluding: overlay) {
            autoHidden.controls.removeFromSuperview()
            autoHidden.shell.isHidden = true
        }
        coordinator.restore()
        XCTAssertTrue(autoHidden.shell.isHidden, "AVKit hid this shell during the style switch")
    }

    @MainActor
    func testCompatibilityGlassLeavesLiveOrReplacedContentAloneAndReleasesTheShell() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Liquid Glass requires macOS 26") }
        _ = NSApplication.shared
        let coordinator = PlaybackTransportGlass()
        weak var retainedShell: NSGlassEffectContainerView?
        autoreleasepool {
            let root = NSView()
            let shell = NSGlassEffectContainerView()
            retainedShell = shell
            let glass = NSGlassEffectView()
            let controls = NSView()
            controls.addSubview(NSButton())
            controls.addSubview(NSSlider())
            glass.contentView = controls
            shell.contentView = glass
            root.addSubview(shell)
            coordinator.hidingControls(in: root, excluding: nil) {}
            XCTAssertFalse(shell.isHidden)
            coordinator.hidingControls(in: root, excluding: nil) { glass.contentView = NSView() }
            XCTAssertFalse(shell.isHidden, "A replacement is not an orphaned panel")
            glass.contentView = controls
            coordinator.hidingControls(in: root, excluding: nil) { controls.removeFromSuperview() }
            XCTAssertTrue(shell.isHidden)
        }
        XCTAssertNil(retainedShell, "A hidden transport must not keep AVKit views alive")
        coordinator.restore()
    }

    @MainActor
    func testCompatibilityWindowProtectsNativeDragsMenusAndTransitionsWithoutHandlingAVKitCommands() throws {
        _ = NSApplication.shared
        let controller = try makeController()
        controller.preparing = false
        let window = makeWindow()
        let interaction = PlaybackInteractionController()
        defer { interaction.detach(); window.close() }
        interaction.attach(to: window, controller: controller)
        let press = try videoPress(window)
        XCTAssertTrue(interaction.handle(press) === press)
        interaction.setPointerOutside(true)
        XCTAssertTrue(interaction.controlsVisible, "Do not detach the system slider during its native drag")
        let release = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 180, y: -5),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        XCTAssertTrue(interaction.handle(release) === release)
        XCTAssertFalse(interaction.controlsVisible)
        let center = NotificationCenter.default
        let menu = NSMenu()
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        XCTAssertTrue(interaction.controlsVisible)
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertFalse(interaction.controlsVisible)
        center.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        XCTAssertTrue(interaction.controlsVisible)
        window.simulatedFullScreen = true
        center.post(name: NSWindow.didEnterFullScreenNotification, object: window)
        XCTAssertFalse(interaction.controlsVisible)
        interaction.setPointerOutside(false)
        XCTAssertTrue(interaction.controlsVisible)
        let key = try event(window, keyCode: 49)
        XCTAssertTrue(interaction.handle(key) === key)
        interaction.clickedVideo(doubleClick: true)
        XCTAssertEqual(window.toggleCount, 0, "AVKit retains its own gestures")
        XCTAssertEqual(controller.player.rate, 0)
    }

    @MainActor
    func testWindowExitAppliesToBothPlayersAndKeepsUnavailablePlaybackVisibleWithLivePreferences() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let player = try makeController()
        let interaction = PlaybackInteractionController()
        let engine = try LocalPlaybackEngine()
        defer { interaction.detach(); engine.shutdown(); window.close() }
        interaction.attach(to: window, controller: player)
        player.preparing = false
        interaction.setPointerOutside(true)
        XCTAssertFalse(interaction.controlsVisible, "Paused compatibility playback obeys the same window edge")
        var systemPreferences = player.interfacePreferences
        for enabled in [false, true] {
            systemPreferences.autoHideControls = enabled
            player.updateInterfacePreferences(systemPreferences)
            interaction.activity()
            XCTAssertEqual(interaction.controlsVisible, !enabled)
        }
        player.preparing = true
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        interaction.activity()
        XCTAssertTrue(interaction.controlsVisible)
        player.preparing = false
        interaction.activity()
        XCTAssertFalse(interaction.controlsVisible)
        // With no file loaded the decoder's next snapshot is buffering.
        // A cache stall after a seek must not reveal the dock outside.
        engine.pause()
        player.sample()
        XCTAssertTrue(player.isBuffering)
        interaction.activity()
        XCTAssertFalse(interaction.controlsVisible)
        var preferences = player.interfacePreferences
        for enabled in [false, true] {
            preferences.autoHideControls = enabled
            player.updateInterfacePreferences(preferences)
            interaction.activity()
            XCTAssertEqual(interaction.controlsVisible, !enabled)
        }
        player.errorMessage = "offline"
        interaction.activity()
        XCTAssertTrue(interaction.controlsVisible)
        player.errorMessage = nil
        player.stopping = true
        interaction.activity()
        XCTAssertTrue(interaction.controlsVisible)
        player.stopping = false
        interaction.detach()
        interaction.attach(to: window, controller: player)
        XCTAssertTrue(interaction.controlsVisible, "The previous player's exit must not leak into a new attachment")
    }

    @MainActor
    func testWindowHandlerDispatchesOnlyItsOwnKeyWindowAndDetachesCleanly() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let other = makeWindow()
        let controller = try makeController()
        let engine = try LocalPlaybackEngine()
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        let interaction = PlaybackInteractionController()
        let previousMouseMoved = window.acceptsMouseMovedEvents
        interaction.attach(to: window, controller: controller)
        defer { interaction.detach(); engine.shutdown() }
        XCTAssertTrue(window.acceptsMouseMovedEvents)
        controller.setVolume(0.5)
        let down = try event(window, keyCode: 125)
        XCTAssertTrue(down.window === window, "Test event must belong to the actual hidden NSWindow")
        XCTAssertNil(interaction.handle(down))
        XCTAssertEqual(controller.volume, 0.45, accuracy: 0.0001)
        let wrongWindow = try event(other, keyCode: 125)
        XCTAssertTrue(interaction.handle(wrongWindow) === wrongWindow)
        window.simulatedKeyWindow = false
        XCTAssertTrue(interaction.handle(down) === down)
        XCTAssertEqual(controller.volume, 0.45, accuracy: 0.0001)
        window.simulatedKeyWindow = true
        interaction.detach()
        XCTAssertEqual(window.acceptsMouseMovedEvents, previousMouseMoved)
        XCTAssertTrue(interaction.controlsVisible)
        XCTAssertTrue(interaction.handle(down) === down)
        XCTAssertEqual(controller.volume, 0.45, accuracy: 0.0001)
    }

    @MainActor
    func testWindowHandlerDoesNotSwallowKeysWhileEditingOrInteractingWithMenus() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let controller = try makeController()
        let engine = try LocalPlaybackEngine()
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        controller.setVolume(0.5)
        let interaction = PlaybackInteractionController()
        interaction.attach(to: window, controller: controller)
        defer { interaction.detach(); engine.shutdown() }
        let down = try event(window, keyCode: 125)
        for editor: NSResponder in [NSTextField(), NSTextView()] {
            window.simulatedFirstResponder = editor
            XCTAssertTrue(interaction.handle(down) === down)
        }
        let left = try event(window, keyCode: 123)
        let space = try event(window, keyCode: 49)
        window.simulatedFirstResponder = NSSlider()
        XCTAssertTrue(interaction.handle(left) === left, "A focused timeline must receive its own arrow keys")
        XCTAssertTrue(interaction.handle(down) === down)
        window.simulatedFirstResponder = NSPopUpButton()
        XCTAssertTrue(interaction.handle(down) === down, "Arrow keys open a focused menu")
        window.simulatedFirstResponder = NSButton()
        XCTAssertTrue(interaction.handle(space) === space, "Space activates the focused button")
        window.simulatedFirstResponder = nil
        interaction.setPopoverOpen(true)
        XCTAssertTrue(interaction.handle(down) === down)
        interaction.setPopoverOpen(false)
        interaction.setScrubbing(true)
        XCTAssertTrue(interaction.handle(down) === down)
        interaction.setScrubbing(false)
        let menu = NSMenu()
        let submenu = NSMenu()
        let center = NotificationCenter.default
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        center.post(name: NSMenu.didBeginTrackingNotification, object: submenu)
        center.post(name: NSMenu.didEndTrackingNotification, object: submenu)
        XCTAssertTrue(interaction.handle(down) === down, "Closing a submenu must leave its parent menu protected")
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertEqual(controller.volume, 0.5)
        XCTAssertNil(interaction.handle(down))
        XCTAssertEqual(controller.volume, 0.45, accuracy: 0.0001)
    }

    @MainActor
    func testVirtualControlsReceiveTheirOwnKeysWhileTheHostingViewHasFocus() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let controller = try makeController()
        let engine = try LocalPlaybackEngine()
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        controller.setVolume(0.5)
        let interaction = PlaybackInteractionController()
        interaction.attach(to: window, controller: controller)
        defer { interaction.detach(); engine.shutdown() }

        window.simulatedFirstResponder = NSView()
        let controls: [(NSAccessibility.Role, [UInt16])] = [
            (.menuButton, [49, 125, 126]), (.popUpButton, [49, 125, 126]),
            (.slider, [49, 123, 124, 125, 126]), (.button, [49]), (.checkBox, [49]),
            (.textField, [49, 125]), (.textArea, [49, 125])
        ]
        for (role, keys) in controls {
            window.simulatedFocusedElement = VirtualControl(role)
            for key in keys {
                let input = try event(window, keyCode: key)
                XCTAssertTrue(interaction.handle(input) === input, "\(role.rawValue) should receive key \(key)")
            }
        }
        XCTAssertEqual(controller.volume, 0.5)
        window.simulatedFocusedElement = VirtualControl(.staticText)
        XCTAssertNil(interaction.handle(try event(window, keyCode: 125)))
        XCTAssertEqual(controller.volume, 0.45, accuracy: 0.0001)
    }

    @MainActor
    func testClosingOneControlGroupKeepsOtherEpisodePopoverAndRecoveryProtected() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let controller = try makeController()
        let engine = try LocalPlaybackEngine()
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        controller.setVolume(0.5)
        let interaction = PlaybackInteractionController()
        interaction.attach(to: window, controller: controller)
        defer { interaction.detach(); engine.shutdown() }
        let down = try event(window, keyCode: 125)

        interaction.setPopoverOpen(true)
        interaction.setPopoverOpen(true, owner: "episode-selection")
        interaction.setPopoverOpen(false)
        XCTAssertTrue(interaction.handle(down) === down, "Bottom controls disappearing must not release an open episode picker")
        interaction.setPopoverOpen(true, owner: "episode-recovery")
        interaction.setPopoverOpen(false, owner: "episode-selection")
        interaction.setPopoverOpen(false, owner: "episode-selection")
        XCTAssertTrue(interaction.handle(down) === down, "Repeated dismissal of a picker must leave its independent recovery prompt protected")
        interaction.setPopoverOpen(true)
        interaction.setPopoverOpen(false, owner: "episode-recovery")
        XCTAssertTrue(interaction.handle(down) === down, "Dismissing recovery must not release an open subtitle/help popover")
        XCTAssertEqual(controller.volume, 0.5)
        interaction.setPopoverOpen(false)
        XCTAssertNil(interaction.handle(down))
        XCTAssertEqual(controller.volume, 0.45, accuracy: 0.0001)
    }

    @MainActor
    func testWindowHandlerPreservesCompatibilityPlaybackAndUnavailableActions() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let controller = try makeController()
        let interaction = PlaybackInteractionController()
        interaction.attach(to: window, controller: controller)
        defer { interaction.detach() }
        let down = try event(window, keyCode: 125)
        XCTAssertTrue(interaction.handle(down) === down, "The AVPlayer fallback keeps its own keyboard handling")
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        XCTAssertTrue(interaction.handle(down) === down, "Preparing playback does not swallow commands that cannot run")
        controller.preparing = false
        controller.stopping = true
        XCTAssertTrue(interaction.handle(down) === down)
        controller.stopping = false
        controller.errorMessage = "fixture error"
        XCTAssertTrue(interaction.handle(down) === down)
        controller.errorMessage = nil
        let escape = try event(window, keyCode: 53)
        XCTAssertTrue(interaction.handle(escape) === escape, "Escape in a normal window is not consumed")
        let modified = try event(window, keyCode: 125, modifiers: .command)
        XCTAssertTrue(interaction.handle(modified) === modified)
        XCTAssertEqual(controller.volume, 1)
    }

    @MainActor
    func testSecondaryClickAndControlClickNeverStartEitherPlaybackGesture() throws {
        let view = NSView()
        let clicks = PlaybackSurfaceClicks(onSingle: { XCTFail("unexpected pause") },
                                           onDouble: { XCTFail("unexpected full screen") })
        clicks.attach(to: view)
        defer { clicks.detach(from: view) }
        let recognizers = view.gestureRecognizers.compactMap { $0 as? NSClickGestureRecognizer }
        XCTAssertEqual(recognizers.count, 2)
        for (type, flags, shouldStart): (NSEvent.EventType, NSEvent.ModifierFlags, Bool) in [
            (.rightMouseDown, [], false), (.otherMouseDown, [], false),
            (.leftMouseDown, .control, false), (.leftMouseDown, [.control, .shift], false),
            (.leftMouseDown, [], true)
        ] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags,
                timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            for recognizer in recognizers {
                XCTAssertTrue(recognizer.delegate === clicks)
                XCTAssertEqual(recognizer.delegate?.gestureRecognizer?(recognizer, shouldAttemptToRecognizeWith: event),
                               shouldStart)
            }
        }
    }

    @MainActor
    func testMenuCommandsUseTheCapturedPlayerAndRecheckFocusAtDispatch() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let first = try makeController()
        let next = try makeController()
        let interaction = PlaybackInteractionController()
        interaction.attach(to: window, controller: first)
        let firstEngine = try LocalPlaybackEngine()
        let secondEngine = try LocalPlaybackEngine()
        defer { interaction.detach(); firstEngine.shutdown(); secondEngine.shutdown(); window.close() }
        XCTAssertFalse(interaction.menuTarget(for: first).allows(.mute), "Leave AVPlayer commands to AVKit")
        await first.restorePreferences(engine: firstEngine, mediaSourceID: "fixture")
        XCTAssertFalse(interaction.menuTarget(for: first).allows(.mute), "Still preparing")
        first.preparing = false
        first.setVolume(0.35)
        var preferences = first.interfacePreferences
        preferences.seekBackwardSeconds = 5
        preferences.seekForwardSeconds = 30
        first.updateInterfacePreferences(preferences)
        let target = interaction.menuTarget(for: first)
        XCTAssertEqual(target.state.back, "后退 5 秒")
        XCTAssertEqual(target.state.forward, "前进 30 秒")
        XCTAssertTrue(target.allows(.mute))
        XCTAssertFalse(target.allows(.chooseEpisode))
        XCTAssertFalse(target.allows(.nextEpisode))
        XCTAssertFalse(target.allows(.previousEpisode))
        XCTAssertFalse(target.allows(.togglePictureInPicture), "No decoded video frame")
        window.simulatedKeyWindow = false
        XCTAssertFalse(target.perform(.mute))
        window.simulatedKeyWindow = true
        window.simulatedFirstResponder = NSTextView()
        XCTAssertFalse(target.perform(.mute))
        window.simulatedFirstResponder = NSView()
        window.simulatedFocusedElement = VirtualControl(.textField)
        XCTAssertFalse(target.perform(.customizeControls))
        window.simulatedFocusedElement = nil
        interaction.setScrubbing(true)
        XCTAssertFalse(target.perform(.volumeUp))
        interaction.setScrubbing(false)
        interaction.setPopoverOpen(true)
        XCTAssertFalse(target.perform(.togglePause))
        interaction.setPopoverOpen(false)
        XCTAssertEqual(first.volume, 0.35)
        let menu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        XCTAssertTrue(target.perform(.mute), "Tracking must not block the menu's own command")
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertEqual(first.volume, 0)
        XCTAssertTrue(interaction.menuTarget(for: first).state.muted)
        interaction.detach()
        XCTAssertFalse(target.perform(.mute))
        await next.restorePreferences(engine: secondEngine, mediaSourceID: "fixture")
        next.preparing = false
        next.setVolume(0.55)
        interaction.attach(to: window, controller: next)
        XCTAssertFalse(target.perform(.mute))
        XCTAssertFalse(target.perform(.customizeControls))
        XCTAssertNil(interaction.commandPanel)
        XCTAssertEqual(first.volume, 0)
        XCTAssertEqual(next.volume, 0.55)
        XCTAssertTrue(interaction.menuTarget(for: next).perform(.mute))
        XCTAssertEqual(next.volume, 0)
    }

    @MainActor
    func testMenuPanelsBlockPlaybackShortcutsUntilDismissalAndClearOnDetach() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let player = try makeController()
        let engine = try LocalPlaybackEngine()
        let interaction = PlaybackInteractionController()
        defer { interaction.detach(); engine.shutdown(); window.close() }
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        player.preparing = false
        interaction.attach(to: window, controller: player)
        let target = interaction.menuTarget(for: player)
        let down = try event(window, keyCode: 125)
        var commands: [(PlaybackCommand, PlaybackControlPanel)] = [
            (.subtitleAppearance, .appearance), (.customizeControls, .layout), (.keyboardHelp, .keyboardHelp)
        ]
        if #available(macOS 15, *) { commands.append((.aiSubtitles, .ai)) }
        else { XCTAssertFalse(target.allows(.aiSubtitles)) }
        for (command, panel) in commands {
            XCTAssertTrue(target.perform(command))
            XCTAssertEqual(interaction.commandPanel, panel)
            XCTAssertFalse(target.perform(.mute))
            XCTAssertTrue(interaction.handle(down) === down)
            interaction.commandPanel = nil
            XCTAssertNil(interaction.handle(down))
        }
        let focus = PlaybackMenuFocus()
        focus.update(target)
        focus.clear(PlaybackInteractionController())
        XCTAssertTrue(focus.target.allows(.mute), "A different player losing focus cannot clear the active one")
        focus.clear(interaction)
        XCTAssertFalse(focus.target.allows(.mute))
        XCTAssertTrue(target.perform(.customizeControls))
        interaction.detach()
        XCTAssertNil(interaction.commandPanel)
        XCTAssertFalse(interaction.showEpisodePicker)
    }

    @MainActor
    func testEscapeCanExitFullScreenWhenPlaybackIsNotReadyButNeverDismissesTwoLayers() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        window.simulatedFullScreen = true
        let player = try makeController()
        let engine = try LocalPlaybackEngine()
        let input = PlaybackInteractionController()
        defer { input.detach(); engine.shutdown(); window.simulatedFullScreen = false; window.close() }
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        input.attach(to: window, controller: player)
        XCTAssertTrue(input.isFullScreen)
        let escape = try event(window, keyCode: 53)
        for (preparing, stopping, error) in [(true, false, nil), (false, true, nil), (false, false, "offline")] {
            player.preparing = preparing
            player.stopping = stopping
            player.errorMessage = error
            let count = window.toggleCount
            XCTAssertFalse(input.menuTarget(for: player).allows(.togglePause))
            input.setPopoverOpen(true)
            XCTAssertTrue(input.handle(escape) === escape)
            input.setPopoverOpen(false)
            XCTAssertEqual(window.toggleCount, count)
            XCTAssertNil(input.handle(escape))
            XCTAssertEqual(window.toggleCount, count + 1)
        }
    }

    @MainActor
    func testEpisodeCommandsRecoverAfterFailureAndHoldingTheShortcutDoesNotSkipTwice() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let player = try makeController(episode: true)
        let input = PlaybackInteractionController()
        var requested: [String] = []
        player.onSelectEpisode = { id, _ in requested.append(id) }
        input.attach(to: window, controller: player)
        let engine = try LocalPlaybackEngine()
        defer { input.detach(); engine.shutdown(); window.close() }
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .option, .numericPad, .function], timestamp: 1,
            windowNumber: window.windowNumber, context: nil, characters: "\u{F703}",
            charactersIgnoringModifiers: "\u{F703}", isARepeat: true, keyCode: 124))
        XCTAssertFalse(input.menuTarget(for: player).allows(.chooseEpisode))
        player.preparing = false
        XCTAssertTrue(input.menuTarget(for: player).allows(.chooseEpisode), "AVKit shares the episode picker")
        XCTAssertFalse(input.menuTarget(for: player).allows(.mute), "Native AVKit owns its transport")
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        player.errorMessage = "fixture"
        let target = input.menuTarget(for: player)
        XCTAssertFalse(target.allows(.mute))
        XCTAssertTrue(target.perform(.chooseEpisode))
        XCTAssertTrue(input.showEpisodePicker)
        XCTAssertTrue(input.handle(key) === key, "Do not intercept keys owned by the picker")
        XCTAssertFalse(target.perform(.nextEpisode))
        input.showEpisodePicker = false
        XCTAssertTrue(target.perform(.nextEpisode))
        XCTAssertNil(input.handle(key))
        XCTAssertNil(input.handle(key))
        XCTAssertEqual(requested, ["next"])
        window.simulatedFirstResponder = NSTextView()
        XCTAssertTrue(input.handle(key) === key)
        window.simulatedFirstResponder = nil
        window.simulatedKeyWindow = false
        XCTAssertTrue(input.handle(key) === key)
        XCTAssertFalse(target.perform(.nextEpisode))
        XCTAssertEqual(requested, ["next"])
    }

    @MainActor
    func testVideoPressThatDismissesAPanelOrMenuNeverStartsEitherClickGesture() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let player = try makeController(episode: true)
        let engine = try LocalPlaybackEngine()
        let input = PlaybackInteractionController()
        let surface = try XCTUnwrap(window.contentView)
        let clicks = PlaybackSurfaceClicks(onSingle: { XCTFail("Unexpected play") },
                                           onDouble: { XCTFail("Unexpected full screen") },
                                           shouldBegin: input.canBeginVideoClick)
        defer { clicks.detach(from: surface); input.detach(); engine.shutdown(); window.close() }
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        player.preparing = false
        input.attach(to: window, controller: player)
        clicks.attach(to: surface)
        let recognizers = surface.gestureRecognizers.compactMap { $0 as? NSClickGestureRecognizer }
            .filter { $0.delegate === clicks }
        XCTAssertEqual(Set(recognizers.map(\.numberOfClicksRequired)), [1, 2])
        func expect(_ allowed: Bool, for down: NSEvent, _ reason: String) {
            for recognizer in recognizers {
                XCTAssertEqual(recognizer.delegate?.gestureRecognizer?(recognizer, shouldAttemptToRecognizeWith: down),
                               allowed, reason)
            }
        }

        // AppKit may dismiss before or after a local event monitor. The
        // delayed single-click recognizer runs after the panel is gone.
        for monitorFirst in [false, true] {
            input.commandPanel = .ai
            let down = try videoPress(window)
            if monitorFirst { XCTAssertTrue(input.handle(down) === down) }
            input.commandPanel = nil
            if !monitorFirst { XCTAssertTrue(input.handle(down) === down) }
            expect(false, for: down, "Clicking outside AI subtitles should only close the panel")
            let next = try videoPress(window)
            XCTAssertTrue(input.handle(next) === next)
            expect(true, for: next, "A separate click should play without waiting for a timeout")
        }

        input.showEpisodePicker = true
        let pickerDown = try videoPress(window)
        input.showEpisodePicker = false
        XCTAssertTrue(input.handle(pickerDown) === pickerDown)
        expect(false, for: pickerDown, "Closing the episode picker must not play the film")

        input.setPopoverOpen(true, owner: "info")
        let infoDown = try videoPress(window)
        input.setPopoverOpen(false, owner: "info")
        XCTAssertTrue(input.handle(infoDown) === infoDown)
        expect(false, for: infoDown, "An independent popover needs the same dismissal protection")

        let menu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        let menuDown = try videoPress(window)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertTrue(input.handle(menuDown) === menuDown)
        expect(false, for: menuDown, "A contextual menu can finish tracking before the video sees the press")

        input.setScrubbing(true)
        let dragDown = try videoPress(window)
        XCTAssertTrue(input.handle(dragDown) === dragDown)
        input.setScrubbing(false)
        expect(false, for: dragDown, "A mouse-down captured by the slider must not start playback after tracking")
        for count in 1...2 {
            let down = try videoPress(window, count: count)
            XCTAssertTrue(input.handle(down) === down)
            input.setPopoverOpen(false, owner: "info")
            expect(true, for: down, "Both presses of the next double-click belong to the video")
        }
    }

    @MainActor
    func testVideoClickThatReactivatesTheWindowOnlyRestoresFocus() async throws {
        _ = NSApplication.shared
        let window = makeWindow()
        let player = try makeController()
        let engine = try LocalPlaybackEngine()
        let input = PlaybackInteractionController()
        defer { input.detach(); engine.shutdown(); window.close() }
        await player.restorePreferences(engine: engine, mediaSourceID: "fixture")
        player.preparing = false
        input.attach(to: window, controller: player)
        let center = NotificationCenter.default
        for monitorFirst in [false, true] {
            window.simulatedKeyWindow = false
            center.post(name: NSWindow.didResignKeyNotification, object: window)
            let down = try videoPress(window)
            if monitorFirst { XCTAssertTrue(input.handle(down) === down) }
            window.simulatedKeyWindow = true
            center.post(name: NSWindow.didBecomeKeyNotification, object: window)
            if !monitorFirst { XCTAssertTrue(input.handle(down) === down) }
            XCTAssertFalse(input.canBeginVideoClick(down))
            let next = try videoPress(window)
            XCTAssertTrue(input.handle(next) === next)
            XCTAssertTrue(input.canBeginVideoClick(next))
        }
    }

    @MainActor
    private func videoPress(_ window: NSWindow, count: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 320, y: 240),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: count, pressure: 1))
    }

    @MainActor
    func testVideoSingleClickWaitsForDoubleClickAndDetachPreservesUnrelatedGestures() throws {
        let surface = NSView()
        let unrelated = NSPanGestureRecognizer()
        surface.addGestureRecognizer(unrelated)
        let handler = PlaybackSurfaceClicks(onSingle: {}, onDouble: {})
        handler.attach(to: surface)
        let recognizers = surface.gestureRecognizers.compactMap { $0 as? NSClickGestureRecognizer }
        let single = try XCTUnwrap(recognizers.first { $0.numberOfClicksRequired == 1 })
        let double = try XCTUnwrap(recognizers.first { $0.numberOfClicksRequired == 2 })
        XCTAssertTrue(single.delegate === handler)
        XCTAssertTrue(handler.gestureRecognizer(single, shouldRequireFailureOf: double))
        XCTAssertFalse(handler.gestureRecognizer(double, shouldRequireFailureOf: single))
        XCTAssertEqual(single.buttonMask, 1)
        XCTAssertEqual(double.buttonMask, 1)
        handler.detach(from: surface)
        XCTAssertEqual(surface.gestureRecognizers, [unrelated])
    }

    private func resolve(_ code: UInt16, characters: String? = nil, modifiers: NSEvent.ModifierFlags = [],
                         isRepeat: Bool = false, eligible: Bool = true, fullScreen: Bool = true) -> PlaybackCommand? {
        PlaybackCommand.resolve(keyCode: code, characters: characters, modifiers: modifiers,
                                 isRepeat: isRepeat, eligible: eligible, fullScreen: fullScreen)
    }

    @MainActor
    private func makeController(episode: Bool = false) throws -> NativePlaybackController {
        let json = episode
            ? #"{"Id":"fixture","Name":"Test","Type":"Episode","SeriesId":"series","IndexNumber":1,"ParentIndexNumber":1}"#
            : #"{"Id":"fixture","Name":"Test","Type":"Movie"}"#
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(json.utf8))
        let connection = ServerConnection(kind: .emby, name: "Test", baseURL: URL(string: "https://example.test")!,
                                          serverID: "server", userID: "user", username: "test")
        let controller = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture")) { _, _ in true }
        if episode {
            var next = item
            next.id = "next"
            next.indexNumber = 2
            controller.episodeSequence = EpisodeSequence(seriesID: "series", episodes: [item, next])
        }
        return controller
    }

    @MainActor
    private func makeWindow() -> InteractionTestWindow {
        let window = InteractionTestWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                                           styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func event(_ window: NSWindow, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 1,
                                       windowNumber: window.windowNumber, context: nil, characters: "",
                                       charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode))
    }
}

/// Focus and sampled pointer positions can be supplied without posting system input.
@MainActor
private final class InteractionTestWindow: NSWindow {
    var simulatedKeyWindow = true
    var simulatedMousePosition: NSPoint?
    override var mouseLocationOutsideOfEventStream: NSPoint { simulatedMousePosition ?? super.mouseLocationOutsideOfEventStream }
    var simulatedFullScreen = false
    var toggleCount = 0
    override var styleMask: NSWindow.StyleMask {
        get { simulatedFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue }
    }
    override func toggleFullScreen(_ sender: Any?) { toggleCount += 1 }
    var simulatedFirstResponder: NSResponder?
    var simulatedFocusedElement: NSObject?
    override var isKeyWindow: Bool { simulatedKeyWindow }
    override var firstResponder: NSResponder? { simulatedFirstResponder ?? super.firstResponder }
    override var accessibilityFocusedUIElement: Any? { simulatedFocusedElement ?? super.accessibilityFocusedUIElement }
}

/// Like SwiftUI's virtual accessibility nodes, this object answers the role
/// selector without formally adopting NSAccessibilityProtocol.
private final class VirtualControl: NSObject {
    @objc let accessibilityRole: String
    init(_ role: NSAccessibility.Role) { accessibilityRole = role.rawValue }
}
