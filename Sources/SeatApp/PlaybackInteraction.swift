import AppKit
import Combine
import SeatPlayback

/// Monotonic-time policy shared by the live window and deterministic regression tests.
struct PlaybackControlsVisibility {
    static let idleSeconds: TimeInterval = 3
    struct Conditions: Equatable {
        var activePlayback = false
        var keyWindow = false
        var blocked = false
        var transitioning = false
        var pointerOutside = false
    }
    private(set) var conditions = Conditions()
    private(set) var lastActivity: TimeInterval = 0
    private(set) var autoHideEnabled = true
    private(set) var hideDelay: TimeInterval = Self.idleSeconds
    mutating func configure(autoHide: Bool, delay: TimeInterval, now: TimeInterval) {
        let delay = delay.isFinite && delay > 0 ? delay : Self.idleSeconds
        if autoHide != autoHideEnabled || delay != hideDelay { lastActivity = now }
        autoHideEnabled = autoHide
        hideDelay = delay
    }
    mutating func update(_ value: Conditions, now: TimeInterval) {
        if value != conditions { lastActivity = now }
        conditions = value
    }
    mutating func activity(now: TimeInterval) { lastActivity = now }
    func isVisible(now: TimeInterval) -> Bool {
        guard autoHideEnabled, !conditions.blocked, !conditions.transitioning else { return true }
        // Leaving the window is explicit, even on a paused frame. Only
        // inactivity inside the player uses the configured delay.
        if conditions.pointerOutside { return false }
        return !conditions.activePlayback || !conditions.keyWindow || now - lastActivity < hideDelay
    }
}

/// Only the distance commanded by each step belongs to the gesture. Between
/// presses the decoder may finish a seek, advance normally, or still be busy.
struct PlaybackSeekFeedback {
    let seconds: Double
    let deadline: ContinuousClock.Instant

    init(delta: Double, previous: Self?, now: ContinuousClock.Instant = .now) {
        let carried = previous.flatMap { now < $0.deadline ? $0.seconds : nil } ?? 0
        seconds = carried + delta
        deadline = now.advanced(by: .milliseconds(800))
    }

    var label: String {
        // Preserve partial steps at the ends, including the decoder's final
        // half-second margin. Remove only floating point noise at whole steps.
        let value = abs(seconds - seconds.rounded()) < 1e-8 ? seconds.rounded() : seconds
        guard value != 0 else { return "0" }
        let sign = value < 0 ? "−" : "+"
        guard abs(value) >= 0.01 else { return sign + "<0.01" }
        return sign + abs(value).formatted(.number.grouping(.never).precision(.fractionLength(0...2))
            .rounded(rule: .towardZero))
    }
}

/// The transport buttons, keyboard shortcuts and help use the same live intervals.
enum PlaybackSeekDirection: CaseIterable {
    case backward, forward

    func seconds(in preferences: ApplicationPreferences) -> Double {
        self == .backward ? preferences.seekBackwardSeconds : preferences.seekForwardSeconds
    }
    func target(from elapsed: Double, preferences: ApplicationPreferences) -> Double {
        elapsed + seconds(in: preferences) * (self == .backward ? -1 : 1)
    }
    func label(in preferences: ApplicationPreferences) -> String {
        "\(self == .backward ? "后退" : "前进") \(Int(seconds(in: preferences))) 秒"
    }
    func symbol(in preferences: ApplicationPreferences) -> String {
        "\(self == .backward ? "gobackward" : "goforward").\(Int(seconds(in: preferences)))"
    }
}

/// Header and bottom controls can receive interleaved hover-exit callbacks.
struct PlaybackControlsHover {
    private var owners: Set<String> = []
    var isHovered: Bool { !owners.isEmpty }
    mutating func set(_ value: Bool, owner: String) {
        if value { owners.insert(owner) } else { owners.remove(owner) }
    }
    mutating func reset() { owners.removeAll() }
}

enum PlaybackCommand: Hashable {
    case togglePause, backward, forward, volumeDown, volumeUp, mute
    case toggleFullScreen, exitFullScreen, togglePictureInPicture, slower, faster, normalSpeed
    case previousEpisode, nextEpisode, chooseEpisode
    case aiSubtitles, subtitleAppearance, customizeControls, keyboardHelp
    case toggleOnTop, fitToVideo

    static func resolve(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
                        isRepeat: Bool, eligible: Bool, fullScreen: Bool) -> Self? {
        guard eligible, modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return nil }
        let action: Self?
        switch keyCode {
        case 49: action = .togglePause
        case 123: action = .backward
        case 124: action = .forward
        case 125: action = .volumeDown
        case 126: action = .volumeUp
        case 53: action = fullScreen ? .exitFullScreen : nil
        default:
            switch characters?.lowercased() {
            case "m": action = .mute
            case "f": action = .toggleFullScreen
            case "p": action = .togglePictureInPicture
            case "[": action = .slower
            case "]": action = .faster
            case "0": action = .normalSpeed
            default: action = nil
            }
        }
        // A physical press performs one seek/toggle; holding volume remains useful.
        if isRepeat, action != .volumeDown, action != .volumeUp { return nil }
        return action
    }
}

/// Click handling belongs to the video surface so that controls, menus and drags
/// keep AppKit's usual behavior. A single click waits for the system double-click interval.
@MainActor
final class PlaybackSurfaceClicks: NSObject, NSGestureRecognizerDelegate {
    private let onSingle: () -> Void
    private let onDouble: () -> Void
    private let shouldBegin: (NSEvent) -> Bool
    private lazy var single = NSClickGestureRecognizer(target: self, action: #selector(singleClick))
    private lazy var double = NSClickGestureRecognizer(target: self, action: #selector(doubleClick))

    init(onSingle: @escaping () -> Void, onDouble: @escaping () -> Void,
         shouldBegin: @escaping (NSEvent) -> Bool = { _ in true }) {
        self.onSingle = onSingle
        self.onDouble = onDouble
        self.shouldBegin = shouldBegin
    }

    func attach(to view: NSView) {
        double.numberOfClicksRequired = 2
        double.delegate = self
        single.delegate = self
        view.addGestureRecognizer(double)
        view.addGestureRecognizer(single)
    }

    func detach(from view: NSView) {
        view.removeGestureRecognizer(single)
        view.removeGestureRecognizer(double)
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                           shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        // AppKit sends Control-click as a left mouse event on some devices.
        // Opening or cancelling a contextual menu must never also play the film.
        event.type == .leftMouseDown && !event.modifierFlags.contains(.control) && shouldBegin(event)
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                           shouldRequireFailureOf otherGestureRecognizer: NSGestureRecognizer) -> Bool {
        gestureRecognizer === single && otherGestureRecognizer === double
    }

    @objc private func singleClick() { onSingle() }
    @objc private func doubleClick() { onDouble() }
}

/// SwiftUI can keep its hosting view as first responder while a child control
/// has keyboard focus. Ask for the focused accessibility element in that case.
@MainActor
private enum PlaybackControlFocus {
    case editor, slider, button, menuButton

    init?(window: NSWindow) {
        let responder = window.firstResponder
        if responder is NSTextView || responder is NSTextField { self = .editor; return }
        if responder is NSSlider { self = .slider; return }
        if responder is NSPopUpButton { self = .menuButton; return }
        if responder is NSButton { self = .button; return }
        // SwiftUI's virtual controls expose AppKit's role selector without
        // declaring NSAccessibilityProtocol conformance.
        let element = window.accessibilityFocusedUIElement as AnyObject?
        switch element?.accessibilityRole?() {
        case .textField, .textArea: self = .editor
        case .slider: self = .slider
        case .menuButton, .popUpButton: self = .menuButton
        case .button, .checkBox: self = .button
        default: return nil
        }
    }

    func owns(keyCode: UInt16) -> Bool {
        switch self {
        case .editor: return true
        case .slider: return (123...126).contains(keyCode) || keyCode == 49
        case .button: return keyCode == 49
        case .menuButton: return keyCode == 49 || keyCode == 125 || keyCode == 126
        }
    }
}

/// Owns only this playback window's input and visibility; never installs a global monitor.
@MainActor
final class PlaybackInteractionController: NSResponder, ObservableObject {
    @Published private(set) var isFullScreen = false
    @Published private(set) var controlsVisible = true
    @Published var controlsAtTop = false
    @Published var showEpisodePicker = false {
        didSet {
            if oldValue != showEpisodePicker { panelChanged(open: showEpisodePicker) }
        }
    }
    @Published var commandPanel: PlaybackControlPanel? {
        didSet {
            if oldValue != commandPanel { panelChanged(open: commandPanel != nil) }
        }
    }
    private weak var window: NSWindow?
    private weak var controller: NativePlaybackController?
    private var policy = PlaybackControlsVisibility()
    private var transitioning = false
    private(set) var controlsHover = PlaybackControlsHover()
    private var pointerArea: NSTrackingArea?
    private var pointerOutside = false
    private var scrubbing = false
    private var trackingSystemPress = false
    private var usingKeyboardFocus = false
    // Different control groups can present independent popovers. Closing one must not
    // release the visibility/keyboard protection still owned by another group.
    private var openPopoverOwners: Set<String> = []
    private var popoverOpen: Bool { showEpisodePicker || commandPanel != nil || !openPopoverOwners.isEmpty }
    var canHoverTimeline: Bool {
        controlsVisible && !transitioning && trackingMenus.isEmpty &&
            !showEpisodePicker && commandPanel == nil && openPopoverOwners.isSubset(of: ["playback-controls"])
    }
    private var trackingMenus: Set<ObjectIdentifier> = []
    private var monitor: Any?
    private var ticker: Task<Void, Never>?
    private var pendingRefresh: Task<Void, Never>?
    private var observation: AnyCancellable?
    private var previousMouseMoved = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    // AppKit may deliver the same mouse-down to the video after it has
    // already dismissed a popover or made the player key. NSEvent timestamps
    // use system uptime. Exclude presses that began before that handoff only.
    private var videoBlockedThrough: TimeInterval = 0

    func attach(to window: NSWindow, controller: NativePlaybackController) {
        precondition(self.window == nil)
        self.window = window; self.controller = controller
        videoBlockedThrough = now
        isFullScreen = window.styleMask.contains(.fullScreen)
        transitioning = false; controlsHover.reset(); scrubbing = false; openPopoverOwners.removeAll()
        usingKeyboardFocus = false
        policy = PlaybackControlsVisibility()
        previousMouseMoved = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true
        // Track the full-size host, including the titlebar. Moving between
        // controls and the video must not look like leaving the window.
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways,
            .inVisibleRect, .enabledDuringMouseDrag], owner: self)
        window.contentView?.addTrackingArea(area)
        pointerArea = area
        syncPointerLocation()
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
            center.addObserver(self, selector: #selector(stateChanged), name: name, object: window)
        }
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(beginTransition), name: name, object: window)
        }
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(endTransition), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(menuOpened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuClosed(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .leftMouseDragged, .scrollWheel]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        observation = controller.objectWillChange.sink { [weak self] in
            // A single engine update can publish several properties. Sample
            // the new menu state once, after all of those setters finish.
            guard let self, self.pendingRefresh == nil else { return }
            self.pendingRefresh = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                self?.pendingRefresh = nil
                self?.refresh()
            }
        }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                // AVKit may consume mouse-up in a nested tracking loop.
                if self?.trackingSystemPress == true, NSEvent.pressedMouseButtons & 1 == 0 {
                    self?.endSystemPress()
                }
                self?.refresh()
            }
        }
        activity()
    }

    func detach() {
        PlaybackMenuFocus.shared.clear(self)
        ticker?.cancel(); ticker = nil; observation = nil
        pendingRefresh?.cancel(); pendingRefresh = nil
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        NotificationCenter.default.removeObserver(self)
        if let pointerArea { window?.contentView?.removeTrackingArea(pointerArea) }
        pointerArea = nil
        pointerOutside = false
        trackingSystemPress = false
        window?.acceptsMouseMovedEvents = previousMouseMoved
        window = nil; controller = nil; trackingMenus.removeAll(); openPopoverOwners.removeAll(); controlsHover.reset()
        showEpisodePicker = false
        commandPanel = nil
        controlsVisible = true
    }

    deinit {
        ticker?.cancel()
        pendingRefresh?.cancel()
        if let monitor { NSEvent.removeMonitor(monitor) }
        NotificationCenter.default.removeObserver(self)
    }

    override func mouseEntered(with event: NSEvent) {
        guard let pointerArea, event.trackingArea === pointerArea else { return }
        setPointerOutside(false)
    }

    override func mouseExited(with event: NSEvent) {
        guard let pointerArea, event.trackingArea === pointerArea else { return }
        setPointerOutside(true)
    }

    func setPointerOutside(_ outside: Bool) {
        guard window != nil, pointerOutside != outside else { return }
        pointerOutside = outside
        if outside {
            controlsHover.reset()
            controller?.timelinePreview.cancelHover()
        }
        activity()
    }

    // Menu and slider tracking can run a nested event loop. Reconcile the
    // actual position on return, even if AppKit coalesced the crossing.
    private func syncPointerLocation() {
        guard let window, window.isVisible, let host = window.contentView else { return }
        let point = host.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setPointerOutside(!host.bounds.contains(point))
    }

    private func endSystemPress() {
        trackingSystemPress = false
        syncPointerLocation()
    }

    func setControlsHovered(_ value: Bool, owner: String = "playback-controls") {
        guard !pointerOutside else { return }
        controlsHover.set(value, owner: owner)
        activity()
    }
    func setScrubbing(_ value: Bool) {
        if scrubbing && !value { syncPointerLocation() }
        scrubbing = value
        activity()
    }
    func setPopoverOpen(_ value: Bool, owner: String = "playback-controls") {
        if value {
            controller?.timelinePreview.cancelHover()
            openPopoverOwners.insert(owner)
        } else if openPopoverOwners.remove(owner) == nil {
            return
        }
        panelChanged(open: value)
    }
    // A keyboard command can present a panel while the pointer is still
    // outside. Reveal its anchor immediately and recheck the edge on close.
    private func panelChanged(open: Bool) {
        if !open {
            videoBlockedThrough = now
            syncPointerLocation()
        }
        activity()
    }
    func activity() { policy.activity(now: now); refresh() }
    func canBeginVideoClick(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        return event.timestamp > videoBlockedThrough && !interactionBlocked(window)
    }
    func clickedVideo(doubleClick: Bool) {
        guard let window, window.isKeyWindow, !interactionBlocked(window), let controller,
              controller.localEngine != nil, controller.isActive, !controller.preparing, !controller.stopping else { return }
        activity()
        if doubleClick { toggleFullScreen() } else { controller.togglePause() }
    }

    private func interactionBlocked(_ window: NSWindow) -> Bool {
        !trackingMenus.isEmpty || !acceptsCommands(in: window)
    }

    private func acceptsCommands(in window: NSWindow) -> Bool {
        window.isKeyWindow && !window.isMiniaturized && !popoverOpen && !scrubbing && !transitioning
            && window.attachedSheet == nil && NSApp.modalWindow == nil
    }

    func toggleFullScreen() {
        guard !transitioning, let window, window.attachedSheet == nil else { return }
        activity(); window.toggleFullScreen(nil)
    }
    func fullScreenTransitionFailed() { endTransition() }

    @objc private func stateChanged() {
        videoBlockedThrough = now
        if window?.isKeyWindow != true {
            // A deactivated window can miss exits for the independently sized
            // timeline, action dock and episode header.
            controlsHover.reset()
            usingKeyboardFocus = false
        }
        syncPointerLocation()
        activity()
    }
    @objc private func beginTransition() {
        controller?.timelinePreview.cancelHover()
        transitioning = true; controlsHover.reset(); activity()
    }
    @objc private func endTransition() {
        transitioning = false
        isFullScreen = window?.styleMask.contains(.fullScreen) == true
        controlsHover.reset()
        syncPointerLocation()
        activity()
    }
    @objc private func menuOpened(_ notification: Notification) {
        guard window?.isKeyWindow == true, let menu = notification.object as? NSMenu else { return }
        trackingMenus.insert(ObjectIdentifier(menu)); activity()
    }
    @objc private func menuClosed(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        if trackingMenus.remove(ObjectIdentifier(menu)) != nil {
            videoBlockedThrough = now
            syncPointerLocation()
        }
        activity()
    }

    private func refresh() {
        guard let window, let controller else { return }
        policy.configure(autoHide: controller.interfacePreferences.autoHideControls,
                         delay: controller.interfacePreferences.controlsHideDelay, now: now)
        let ready = controller.isActive && !controller.preparing && !controller.stopping
        // Both players follow the window edge. Inside the window AVKit owns
        // its idle animation and the native controls are not Seat hover targets.
        let idleEligible = controller.localEngine != nil && ready && !controller.isPaused && !controller.isBuffering
        policy.update(.init(activePlayback: idleEligible,
                            keyWindow: window.isKeyWindow,
                            blocked: controlsHover.isHovered || scrubbing || controller.seekFeedback != nil
                                || trackingSystemPress || popoverOpen || !trackingMenus.isEmpty
                                || window.attachedSheet != nil || NSApp.modalWindow != nil
                                || NSWorkspace.shared.isVoiceOverEnabled
                                || (window.isKeyWindow && usingKeyboardFocus && PlaybackControlFocus(window: window) != nil),
                            transitioning: transitioning, pointerOutside: ready && pointerOutside), now: now)
        let visible = policy.isVisible(now: now)
        if controlsVisible != visible { controlsVisible = visible }
        // Playback windows are independent AppKit windows. A main-scene
        // FocusedValue can still refer to the library while a film has focus.
        if window === NSApp.keyWindow, window.isKeyWindow {
            PlaybackMenuFocus.shared.update(menuTarget(for: controller))
        } else {
            PlaybackMenuFocus.shared.clear(self)
        }
    }

    func menuTarget(for player: NativePlaybackController) -> PlaybackMenuTarget {
        guard let window, controller === player else { return .init() }
        return PlaybackMenuTarget(self, player, enabled: acceptsCommands(in: window)
            && PlaybackControlFocus(window: window) != .editor)
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window else { return event }
        // AppKit may consume the enter event while tracking a menu. The
        // first move over this host can still reveal it, even before focus.
        if pointerOutside, event.type == .mouseMoved, let host = window.contentView,
           host.bounds.contains(host.convert(event.locationInWindow, from: nil)) {
            setPointerOutside(false)
        }
        if event.type == .leftMouseDown && interactionBlocked(window) {
            // Let AppKit deliver the click to the original control. Only
            // the video's two recognizers consult this boundary.
            videoBlockedThrough = max(videoBlockedThrough, event.timestamp)
        }
        // Never remove the AVKit controls from under a captured slider.
        // Return every native press and release unchanged to AppKit.
        if event.type == .leftMouseDown, controller?.localEngine == nil {
            trackingSystemPress = true
        } else if event.type == .leftMouseUp {
            if trackingSystemPress {
                endSystemPress()
                activity()
            }
            return event
        }
        guard window.isKeyWindow, let controller else { return event }
        // Prevent holding the episode shortcut across a fast handoff from
        // immediately advancing again. Leave text editing and AVKit keys alone.
        if event.type == .keyDown, event.isARepeat,
           event.keyCode == 123 || event.keyCode == 124,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option],
           controller.item.type == "Episode", !interactionBlocked(window),
           PlaybackControlFocus(window: window) != .editor { return nil }
        // A mouse click can leave a slider as AppKit's first responder even after
        // the pointer leaves it. Only keyboard navigation pins that focus on screen.
        if event.type == .keyDown { usingKeyboardFocus = true }
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .mouseMoved {
            usingKeyboardFocus = false
        }
        // A moving pointer can generate hundreds of events per second. Only
        // revealing a hidden dock needs to query focus and rebuild menu state.
        if event.type == .mouseMoved && controlsVisible {
            policy.activity(now: now)
            return event
        }
        activity()
        guard controller.localEngine != nil, event.type == .keyDown else { return event }
        controller.timelinePreview.cancelHover()
        let focusedControl = PlaybackControlFocus(window: window)
        let eligible = !interactionBlocked(window) && focusedControl?.owns(keyCode: event.keyCode) != true
        guard let action = PlaybackCommand.resolve(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
            modifiers: event.modifierFlags, isRepeat: event.isARepeat, eligible: eligible, fullScreen: isFullScreen) else { return event }
        return perform(action, for: controller) ? nil : event
    }

    /// Recheck identity at dispatch. A movie may have ended or the same
    /// window may already belong to another episode while a menu was open.
    @discardableResult
    func perform(_ action: PlaybackCommand, for controller: NativePlaybackController) -> Bool {
        guard menuTarget(for: controller).allows(action) else { return false }
        controller.timelinePreview.cancelHover()
        activity()
        switch action {
        case .toggleFullScreen, .exitFullScreen: toggleFullScreen()
        case .togglePause: controller.togglePause()
        case .togglePictureInPicture: controller.togglePictureInPicture()
        case .backward, .forward:
            controller.requestSeek(action == .backward ? .backward : .forward)
        case .volumeDown: controller.setVolume(controller.volume - 0.05)
        case .volumeUp: controller.setVolume(controller.volume + 0.05)
        case .mute: controller.toggleMute()
        case .slower, .faster, .normalSpeed:
            Task { @MainActor [weak self, weak controller] in
                guard let controller, self?.controller === controller else { return }
                if action == .normalSpeed { await controller.setPlaybackRate(1) }
                else { await controller.stepPlaybackRate(increasing: action == .faster) }
            }
        case .previousEpisode, .nextEpisode:
            let steps = controller.episodeNavigation
            guard let episode = action == .previousEpisode ? steps.previous : steps.next else { return false }
            controller.selectEpisode(id: episode.id)
        case .chooseEpisode: showEpisodePicker = true
        case .aiSubtitles: commandPanel = .ai
        case .subtitleAppearance: commandPanel = .appearance
        case .customizeControls: commandPanel = .layout
        case .keyboardHelp: commandPanel = .keyboardHelp
        case .toggleOnTop: controller.toggleWindowOnTop()
        case .fitToVideo: controller.fitWindowToVideo()
        }
        return true
    }
}
