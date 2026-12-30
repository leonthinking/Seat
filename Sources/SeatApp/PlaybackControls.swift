import SwiftUI
import SeatCore
import SeatPlayback

private extension Text {
    /// A soft shadow just under the digits keeps the clock readable over
    /// bright footage without darkening the rest of the timeline.
    func playbackTimeShadow() -> some View {
        shadow(color: .black, radius: 1)
            .background {
                Capsule().fill(.black.opacity(0.72))
                    .padding(.horizontal, -6).padding(.vertical, -2)
                    .blur(radius: 4).allowsHitTesting(false).accessibilityHidden(true)
            }
    }
}

enum PlaybackTimeLabel {
    static func clock(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < 1_000_000_000 else { return "00:00" }
        let seconds = Int(value)
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    static func playhead(_ value: Double, dragging: Bool) -> String {
        dragging ? clock(value) : elapsedClock(value)
    }

    static func elapsedClock(_ value: Double) -> String {
        clock(value.rounded(.up))
    }

    static func trailing(elapsed: Double, duration: Double, display: PlaybackTimeDisplay) -> String {
        guard display == .remaining else { return clock(duration) }
        let duration = duration.isFinite && duration >= 0 ? duration : 0
        let elapsed = elapsed.isFinite ? min(duration, max(0, elapsed)) : 0
        return "−" + clock(duration - elapsed)
    }
}

enum PlaybackTrackLabel {
    static func text(_ track: LocalPlaybackTrack) -> String {
        text(id: track.id, kind: track.kind, title: track.title, language: track.language,
             codec: track.codec, channels: track.channelCount, external: track.isExternal, forced: track.isForced)
    }
    static func text(id: Int, kind: LocalPlaybackTrack.Kind, title: String?, language: String?, codec: String?, channels: Int?, external: Bool, forced: Bool) -> String {
        let languages = ["eng": "英语", "en": "英语", "chi": "中文", "zho": "中文", "cmn": "中文", "zh": "中文", "hin": "印地语", "hi": "印地语", "jpn": "日语", "ja": "日语", "kor": "韩语", "ko": "韩语"]
        var parts: [String] = []
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { parts.append(title) }
        if let language, !language.isEmpty, language != "und" {
            let name = languages[language.lowercased()] ?? language
            if !parts.contains(where: { $0.localizedCaseInsensitiveContains(name) }) { parts.append(name) }
        }
        if parts.isEmpty { parts.append("\(kind == .audio ? "音轨" : "字幕") \(id)") }
        if let codec, !codec.isEmpty {
            let codecs = ["subrip": "SRT", "hdmv_pgs_subtitle": "PGS", "pgssub": "PGS", "webvtt": "VTT", "ac3": "AC-3", "eac3": "E-AC-3"]
            parts.append(codecs[codec.lowercased()] ?? codec.uppercased())
        }
        if kind == .audio, let channels, channels > 0 { parts.append("\(channels) 声道") }
        if external { parts.append("外挂") }
        if forced { parts.append("强制") }
        return parts.joined(separator: " · ")
    }
}

/// Language defaults are captured at the start of a playback session, including
/// when returning to them after a manual choice in the same window.
struct PlaybackTrackMenuPresentation {
    let scope: String
    let defaults: ApplicationPreferences

    init(item: MediaItem, defaults: ApplicationPreferences) {
        scope = item.type == "Episode" ? "本集当前版本" : "本片当前版本"
        self.defaults = defaults
    }

    var audioDefault: String {
        "跟随应用默认（\(defaults.preferredAudioLanguage?.label ?? "媒体默认")）"
    }

    var subtitleDefault: String {
        let choice = defaults.subtitleMode == .preferredLanguage
            ? defaults.preferredSubtitleLanguage.label : defaults.subtitleMode.label
        return "跟随应用默认（\(choice)）"
    }
}

/// Pointing is read-only. Dragging previews live and seeks once on release.
/// Keyboard and accessibility actions commit immediately.
final class PlaybackSeekSlider: NSSlider {
    var preview: (Double?) -> Void = { _ in }
    var seek: (Double) -> Void = { _ in }
    var seekStep: ((PlaybackSeekDirection) -> Void)?
    var pendingPosition: () -> Double? = { nil }
    var preferences = ApplicationPreferences()
    private(set) var isDragging = false
    weak var timelinePreview: PlaybackPreviewController?
    var canHover: () -> Bool = { true }
    var canPreviewFrames: () -> Bool = { true }
    private var cancelledDrag = false
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // On macOS 14+ an unclipped control's visibleRect can extend
        // across the whole window. Limit tracking to the actual slider.
        let rect = bounds.intersection(visibleRect)
        guard hoverArea?.rect != rect else { return }
        if let hoverArea { removeTrackingArea(hoverArea) }
        hoverArea = nil
        endHover()
        guard !rect.isEmpty else { return }
        let area = NSTrackingArea(rect: rect, options: [.activeInKeyWindow,
            .mouseEnteredAndExited, .mouseMoved], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if event.trackingArea === hoverArea { point(at: event.locationInWindow) }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        point(at: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if event.trackingArea === hoverArea { endHover() }
    }

    private func point(at location: NSPoint) {
        let local = convert(location, from: nil)
        guard let window, window.isKeyWindow, window.attachedSheet == nil,
              !isDragging, isEnabled, !isHiddenOrHasHiddenAncestor,
              bounds.contains(local), visibleRect.contains(local), canHover(),
              let track = PlaybackPreviewTrack(self) else { endHover(); return }
        // preview() belongs to a drag and also changes the scrub position.
        // A hover must never touch doubleValue, the elapsed label, or seek().
        timelinePreview?.update(track.time(at: local.x), for: self, mode: canPreviewFrames() ? .hover : .hoverClock)
    }

    @objc private func endHover() { timelinePreview?.cancelHover(for: self) }

    // NSSlider tracks in a nested event loop. A window or episode can go
    // away before that loop returns. Never seek the replacement episode.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow {
            endHover()
            cancelDrag()
            let center = NotificationCenter.default
            for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
                         NSWindow.willStartLiveResizeNotification, NSWindow.willCloseNotification] {
                if let window { center.removeObserver(self, name: name, object: window) }
                if let newWindow { center.addObserver(self, selector: #selector(endHover), name: name, object: newWindow) }
            }
            center.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
            if newWindow != nil {
                center.addObserver(self, selector: #selector(endHover), name: NSMenu.didBeginTrackingNotification, object: nil)
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func cancelDrag() {
        guard isDragging, !cancelledDrag else { return }
        cancelledDrag = true
        preview(nil)
    }

    override func mouseDown(with event: NSEvent) {
        trackDrag { super.mouseDown(with: event) }
    }

    func trackDrag(_ track: () -> Void) {
        guard isEnabled, !isDragging else { return }
        endHover()
        isDragging = true
        cancelledDrag = false
        preview(doubleValue)
        track()
        let target = doubleValue
        isDragging = false
        guard !cancelledDrag else { return }
        preview(nil)
        if isEnabled { seek(target) }
    }

    @objc func valueChanged() {
        if isDragging {
            if !cancelledDrag { preview(doubleValue) }
        } else {
            endHover()
            seek(doubleValue)
        }
    }

    override func keyDown(with event: NSEvent) {
        // AppKit can deliver a key or VoiceOver action inside mouse tracking.
        // The release belongs to the original drag, including after cancellation.
        guard !isDragging else { return }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty, event.keyCode == 123 || event.keyCode == 124 else {
            super.keyDown(with: event)
            return
        }
        guard !event.isARepeat else { return }
        if event.keyCode == 123 { _ = accessibilityPerformDecrement() }
        else { _ = accessibilityPerformIncrement() }
    }

    override func accessibilityValue() -> Any? { doubleValue }
    override func accessibilityValueDescription() -> String? { PlaybackTimeLabel.playhead(doubleValue, dragging: isDragging) }
    override func setAccessibilityValue(_ value: Any?) {
        guard let value = value as? NSNumber else { return }
        _ = commit(value.doubleValue)
    }
    override func accessibilityPerformIncrement() -> Bool {
        step(.forward)
    }
    override func accessibilityPerformDecrement() -> Bool {
        step(.backward)
    }

    private func step(_ direction: PlaybackSeekDirection) -> Bool {
        guard isEnabled, !isDragging else { return false }
        guard let seekStep else {
            return commit(direction.target(from: pendingPosition() ?? doubleValue, preferences: preferences))
        }
        endHover()
        // Focused arrows belong to AppKit, so the window monitor has already
        // passed this event through. Do not also commit an absolute slider seek.
        seekStep(direction)
        if let pending = pendingPosition() { doubleValue = pending }
        return true
    }

    private func commit(_ value: Double) -> Bool {
        guard isEnabled, !isDragging, value.isFinite else { return false }
        endHover()
        doubleValue = min(maxValue, max(minValue, value))
        seek(doubleValue)
        return true
    }
}

/// Keep AppKit's tracking rect, focus ring, keyboard and VoiceOver behavior.
/// Only the painted rail and playhead differ from a system volume slider.
private final class PlaybackTimelineCell: NSSliderCell {
    private let accent = NSColor(srgbRed: 0.92, green: 0, blue: 0.23, alpha: 1)
    private var digits: NSAttributedString?
    private var expansion: CGFloat = 0

    func updateMarker(label: String?, expansion: CGFloat) {
        // Hold the outgoing digits while the playhead closes. A new step
        // during the animation can replace them without restarting the morph.
        let text = expansion > 0 ? label ?? digits?.string : nil
        guard text != digits?.string || expansion != self.expansion else { return }
        if text != digits?.string {
            digits = text.map {
                NSAttributedString(string: $0, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: NSColor.white
                ])
            }
        }
        self.expansion = expansion
        controlView?.needsDisplay = true
    }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let height: CGFloat = isHighlighted ? 5 : 3
        let rail = NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        let path = NSBezierPath(roundedRect: rail, xRadius: height / 2, yRadius: height / 2)
        // Confine contrast to the rail itself, including on bright video.
        NSColor.black.withAlphaComponent(0.68).setFill()
        path.fill()
        outline(path)
        NSColor.white.withAlphaComponent(isEnabled ? 0.36 : 0.22).setFill()
        path.fill()
        guard isEnabled else { return }
        let head = min(rail.maxX, max(rail.minX, knobRect(flipped: flipped).midX))
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        accent.setFill()
        NSRect(x: rail.minX, y: rail.minY, width: head - rail.minX, height: rail.height).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func drawKnob(_ knobRect: NSRect) {
        guard isEnabled, let slider = controlView as? PlaybackSeekSlider else { return }
        let fraction = slider.isDragging || digits == nil ? 0 : expansion
        let dot: CGFloat = isHighlighted ? 14 : 12
        let size = digits?.size() ?? .zero
        let fullWidth = max(44, ceil(size.width) + 18)
        let width = min(slider.bounds.width - 2, dot + (fullWidth - dot) * fraction)
        let height = min(slider.bounds.height - 2, dot + (24 - dot) * fraction)
        guard width > 0, height > 0 else { return }
        // Constrain only the paint. The native knob and preview track still
        // agree on the precise timestamp at both ends of the movie.
        let x = min(slider.bounds.maxX - width - 1, max(slider.bounds.minX + 1, knobRect.midX - width / 2))
        let y = min(slider.bounds.maxY - height - 1, max(slider.bounds.minY + 1, knobRect.midY - height / 2))
        let marker = NSRect(x: x, y: y, width: width, height: height)
        let path = NSBezierPath(roundedRect: marker, xRadius: height / 2, yRadius: height / 2)
        outline(path)
        accent.setFill()
        path.fill()
        guard let digits, fraction > 0, size.width > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let scale = min(fraction, (width - 4) / size.width)
        guard scale > 0 else { return }
        let transform = NSAffineTransform()
        transform.translateX(by: marker.midX, yBy: marker.midY)
        transform.scale(by: scale)
        transform.concat()
        digits.draw(at: NSPoint(x: -size.width / 2, y: -size.height / 2))
    }

    private func outline(_ path: NSBezierPath) {
        NSColor.black.withAlphaComponent(0.48).setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }
}

private extension EnvironmentValues {
    @Entry var playheadExpansion: CGFloat = 0
}

// Interpolate in SwiftUI and pass each frame to the existing native cell.
// An NSViewRepresentable only receives the destination of an animation.
private struct PlayheadExpansion: ViewModifier, Animatable {
    var animatableData: CGFloat

    func body(content: Content) -> some View {
        content.environment(\.playheadExpansion, animatableData)
    }
}

struct PlaybackTimelineSlider: NSViewRepresentable {
    let position: Double
    let duration: Double
    let timelinePreview: PlaybackPreviewController
    let canPreviewFrames: () -> Bool
    let canHover: () -> Bool
    let preferences: ApplicationPreferences
    let pendingPosition: () -> Double?
    let preview: (Double?) -> Void
    let seek: (Double) -> Void
    var seekStep: ((PlaybackSeekDirection) -> Void)?
    var feedback: String?
    @Environment(\.playheadExpansion) private var expansion
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> PlaybackSeekSlider {
        let slider = PlaybackSeekSlider()
        slider.cell = PlaybackTimelineCell()
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setContentHuggingPriority(.defaultLow, for: .vertical)
        slider.isVertical = false
        slider.isContinuous = true
        slider.target = slider
        slider.action = #selector(PlaybackSeekSlider.valueChanged)
        return slider
    }
    func updateNSView(_ slider: PlaybackSeekSlider, context: Context) {
        let known = duration.isFinite && duration > 0
        slider.isEnabled = isEnabled && known
        if !slider.isEnabled || slider.timelinePreview !== timelinePreview || !canHover()
            || slider.preferences.showSeekPreviews != preferences.showSeekPreviews {
            slider.timelinePreview?.cancelHover(for: slider)
        }
        if slider.isDragging && (!slider.isEnabled || slider.timelinePreview !== timelinePreview) {
            slider.cancelDrag()
        } else if slider.isDragging && !canPreviewFrames() {
            timelinePreview.update(nil, for: slider)
        }
        slider.timelinePreview = timelinePreview
        slider.canHover = canHover
        slider.canPreviewFrames = canPreviewFrames
        slider.maxValue = known ? duration : 1
        if !slider.isDragging { slider.doubleValue = min(slider.maxValue, max(0, position)) }
        slider.preferences = preferences
        slider.pendingPosition = pendingPosition
        slider.preview = { [weak slider] value in
            if let slider { timelinePreview.update(canPreviewFrames() ? value : nil, for: slider) }
            preview(value)
        }
        slider.seek = seek
        slider.seekStep = seekStep
        (slider.cell as? PlaybackTimelineCell)?.updateMarker(label: feedback,
            expansion: slider.isEnabled && !slider.isDragging ? expansion : 0)
    }
}

/// Measure the actual groups. The transport stays centered even when the utility
/// menus are wider than the volume controls, and can keep its own row in a narrow window.
private struct PlaybackActionLayout: Layout {
    private let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let ideal = singleRowWidth(sizes)
        let width = proposal.width ?? ideal
        let height: CGFloat
        if width >= ideal {
            height = sizes.map(\.height).max() ?? 0
        } else if sideGroupsFit(in: width, sizes: sizes) {
            height = sizes[1].height + spacing + max(sizes[0].height, sizes[2].height)
        } else {
            height = sizes.reduce(2 * spacing) { $0 + $1.height }
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        if !sideGroupsFit(in: bounds.width, sizes: sizes) {
            var y = bounds.minY
            for index in [1, 0, 2] {
                subviews[index].place(at: CGPoint(x: bounds.midX, y: y), anchor: .top, proposal: .unspecified)
                y += sizes[index].height + spacing
            }
            return
        }
        let stacked = bounds.width < singleRowWidth(sizes)
        let sideY = stacked ? bounds.maxY - max(sizes[0].height, sizes[2].height) / 2 : bounds.midY
        let middleY = stacked ? bounds.minY + sizes[1].height / 2 : bounds.midY
        subviews[0].place(at: CGPoint(x: bounds.minX, y: sideY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: middleY), anchor: .center, proposal: .unspecified)
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: sideY), anchor: .trailing, proposal: .unspecified)
    }

    private func singleRowWidth(_ sizes: [CGSize]) -> CGFloat {
        2 * (max(sizes[0].width, sizes[2].width) + spacing) + sizes[1].width
    }

    private func sideGroupsFit(in width: CGFloat, sizes: [CGSize]) -> Bool {
        sizes[0].width + spacing + sizes[2].width <= width
    }
}

enum PlaybackControlPanel: String, Identifiable {
    case appearance, ai, volume, keyboardHelp, layout
    var id: Self { self }
}

struct LocalPlaybackControls: View {
    @ObservedObject var controller: NativePlaybackController
    @ObservedObject var interaction: PlaybackInteractionController
    var availableWidth: CGFloat = .infinity
    var materialPolicy: SeatMaterialPolicy? = nil
    @Environment(\.seatMaterialPolicy) private var systemMaterial
    private typealias Item = PlaybackControlLayout.Item
    private typealias Panel = PlaybackControlPanel
    @State private var panel: Panel?
    @State private var showingCompactOptions = false
    @State private var aspectError: String?
    @State private var changingAspect = false
    @State private var savingFrame = false
    @State private var frameExportFailed = false
    @State private var scrubPosition: Double?
    @State private var timeDisplayOverride: PlaybackTimeDisplay?
    private var material: SeatMaterialPolicy { materialPolicy ?? systemMaterial }
    private var layout: PlaybackControlLayout { controller.interfacePreferences.controlLayout }
    private var placement: PlaybackControlLayout.Placement { layout.placement(width: availableWidth) }
    // The trailing group also owns More. Leave room for both named track
    // menus when a custom order puts the volume control on that side.
    private var trailingVolume: Bool {
        placement.end == .volume || placement.trailing.contains(.volume)
    }
    private var inlineVolume: Bool {
        !showingCompactOptions && availableWidth >= (trailingVolume ? 840 : 760)
    }
    private var timeDisplay: PlaybackTimeDisplay { timeDisplayOverride ?? controller.interfacePreferences.timeDisplay }
    private var position: Double { scrubPosition ?? controller.manualSeekTarget ?? controller.elapsedSeconds }
    private var hasDuration: Bool { controller.durationSeconds.isFinite && controller.durationSeconds > 0 }
    private var trackMenu: PlaybackTrackMenuPresentation {
        PlaybackTrackMenuPresentation(item: controller.item, defaults: controller.playbackDefaults)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            VStack(spacing: 4) {
                // Use the video width for precise scrubbing. Keep frequent actions
                // within reach of the center, even on a large external screen.
                timeline
                    .padding(.horizontal, 16).padding(.vertical, 2)
                    .background {
                        if usesOpaqueControls {
                            Color.clear.playbackControlGlass(cornerRadius: 14, policyOverride: materialPolicy)
                        }
                    }
                    .background {
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { interaction.activity() }.accessibilityHidden(true)
                    }
                    .background(SeatSidebarGeometry(id: "hud-timeline"))
                    .onHover { interaction.setControlsHovered($0, owner: "playback-timeline") }
                    .onDisappear { interaction.setControlsHovered(false, owner: "playback-timeline") }
                dock { controlRows.padding(.horizontal, 16) }
            }
            .frame(minWidth: 250, idealWidth: 250, maxWidth: .infinity)
            dock { compactControls }
        }
        // Keep the system style on Menu. A custom ButtonStyle applied to
        // its whole group adds a second, unnamed AX menu for each picker.
        .buttonStyle(.plain)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.bottom, 12)
        .disabled(controller.preparing || controller.stopping || controller.errorMessage != nil)
        // A menu or keyboard command can arrive with every optional button
        // hidden, even when the narrow dock has collapsed to two buttons.
        .popover(item: commandPanel, arrowEdge: interaction.controlsAtTop ? .top : .bottom, content: panelContent)
        .onChange(of: controller.interfacePreferences.timeDisplay) { _, _ in timeDisplayOverride = nil }
        .onChange(of: inlineVolume) { _, inline in
            if inline, panel == .volume, !layout.hidden.contains(.volume) { panel = nil }
        }
        .onChange(of: controller.canConfigureSubtitles) { _, allowed in
            if !allowed && (panel == .appearance || panel == .ai) { panel = nil }
            if !allowed, interaction.commandPanel != nil { interaction.commandPanel = nil }
        }
        .alert("未能存储当前画面", isPresented: $frameExportFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认已有可播放的画面，并检查存储位置和可用空间。")
        }
        .onChange(of: showingCompactOptions || panel != nil) { _, open in
            interaction.setPopoverOpen(open)
        }
        .onDisappear { interaction.setPopoverOpen(false); interaction.setScrubbing(false) }
    }

    private var usesOpaqueControls: Bool {
        material.surface == .opaque
    }

    private func dock<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.vertical, 6)
            .frame(maxWidth: trailingVolume || placement.leading.count >= 3 || chapterPlacement == .toolbar ? 814 : 756)
            .playbackControlGlass(cornerRadius: 22, policyOverride: materialPolicy)
            .background {
                Color.clear.contentShape(RoundedRectangle(cornerRadius: 22))
                    .onTapGesture { interaction.activity() }.accessibilityHidden(true)
            }
            .background(SeatSidebarGeometry(id: "hud-dock"))
            .onHover { interaction.setControlsHovered($0) }
            .onDisappear { interaction.setControlsHovered(false) }
    }

    private var commandPanel: Binding<Panel?> {
        Binding(get: { interaction.commandPanel }, set: { panel in
            if interaction.commandPanel != panel { interaction.commandPanel = panel }
        })
    }

    private var compactControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { playPauseButton; compactOptionsButton }
            VStack(spacing: 5) { playPauseButton; compactOptionsButton }
        }
    }

    private var compactOptionsButton: some View {
        Button { showingCompactOptions.toggle() } label: {
            toolbarIcon("更多播放选项", symbol: "ellipsis.circle")
        }
        .buttonStyle(SeatInsetButtonStyle(policy: material))
        .help("展开完整控制栏")
        .popover(isPresented: $showingCompactOptions) {
            // The header owns the episode picker and any pending resume choice,
            // even when both the dock and header use their compact presentation.
            VStack(spacing: 5) {
                timeline
                controlRows
            }
            .buttonStyle(.plain).menuStyle(.button).menuIndicator(.hidden)
            .padding(14).frame(width: 360)
            .playbackPreviewOverlay(controller.timelinePreview)
            .preferredColorScheme(.dark)
        }
    }

    private var controlRows: some View {
        VStack(spacing: 2) {
            PlaybackActionLayout {
                HStack(spacing: 3) {
                    ForEach(placement.leading) { control($0) }
                    // Keep Chapters opposite the inline volume slider. Putting
                    // both next to the two track menus would force a second row.
                    if chapterPlacement == .toolbar && trailingVolume { chapterMenu }
                }.background(SeatSidebarGeometry(id: "hud-leading"))
                transportControls
                    .buttonStyle(SeatInsetButtonStyle(policy: material))
                    .background(SeatSidebarGeometry(id: "hud-transport"))
                HStack(spacing: 4) {
                    if chapterPlacement == .toolbar && !trailingVolume { chapterMenu }
                    ForEach(placement.trailing) { control($0) }
                    if !placement.trailing.isEmpty {
                        Divider().frame(height: 18).accessibilityHidden(true)
                    }
                    settingsMenu
                    if let end = placement.end { control(end) }
                }.background(SeatSidebarGeometry(id: "hud-trailing"))
            }
            feedback(aspectError)
            feedback(controller.trackMessage)
            feedback(controller.playbackControlMessage)
            AISubtitleFeedback(session: controller.aiSubtitles)
        }
    }

    @ViewBuilder private func feedback(_ message: String?) -> some View {
        if let message {
            Text(message).font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var fullScreenTitle: String { interaction.isFullScreen ? "退出全屏" : "进入全屏" }

    private var pictureInPictureTitle: String {
        controller.isInPictureInPicture ? "退出画中画" : "进入画中画"
    }
    private var pictureInPictureSymbol: String { controller.isInPictureInPicture ? "pip.exit" : "pip.enter" }

    @ViewBuilder private func control(_ item: Item) -> some View {
        switch item {
        case .volume: volumeControl
        case .rate: rateMenu
        case .subtitles: subtitleMenu
        case .audio: audioMenu
        case .fullScreen:
            Button { interaction.toggleFullScreen() } label: {
                toolbarIcon(fullScreenTitle, symbol: interaction.isFullScreen
                            ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(SeatInsetButtonStyle(policy: material))
            .help("\(fullScreenTitle)（F）")
        case .pictureInPicture:
            Button { controller.togglePictureInPicture() } label: {
                toolbarIcon(pictureInPictureTitle, symbol: pictureInPictureSymbol)
            }
            .disabled(!controller.canTogglePictureInPicture)
            .buttonStyle(SeatInsetButtonStyle(policy: material))
            .help("\(pictureInPictureTitle)（P）")
        }
    }

    private var timeline: some View {
        let feedback = controller.seekFeedback?.label
        let elapsed = PlaybackTimeLabel.playhead(position, dragging: scrubPosition != nil)
        let trailing = hasDuration ? PlaybackTimeLabel.trailing(elapsed: position, duration: controller.durationSeconds,
                                                               display: timeDisplay) : "–:––"
        let alternate: PlaybackTimeDisplay = timeDisplay == .remaining ? .total : .remaining
        return HStack(spacing: 10) {
            Text(elapsed).playbackTimeShadow()
                .frame(minWidth: hasDuration && controller.durationSeconds >= 3600 ? 49 : 33, alignment: .leading)
                .accessibilityLabel("已播放").accessibilityValue(elapsed)
                .background(SeatSidebarGeometry(id: "hud-elapsed"))
            PlaybackTimelineSlider(position: position, duration: controller.durationSeconds,
                                   timelinePreview: controller.timelinePreview, canPreviewFrames: {
                controller.interfacePreferences.showSeekPreviews && !controller.isInPictureInPicture
                    && !controller.switchingEpisode && !controller.stopping
            }, canHover: {
                interaction.canHoverTimeline && panel == nil && controller.canSeek
                    && !controller.isInPictureInPicture && !controller.stopping
            }, preferences: controller.interfacePreferences, pendingPosition: { controller.manualSeekTarget }, preview: { value in
                if value != nil { controller.clearSeekFeedback() }
                scrubPosition = value
                interaction.setScrubbing(value != nil)
            }, seek: { value in controller.requestSeek(to: value) }, seekStep: { controller.requestSeek($0) },
            feedback: feedback)
            .modifier(PlayheadExpansion(animatableData: feedback == nil ? 0 : 1))
            .animation(material.allowsAnimation ? .easeInOut(duration: 0.16) : nil, value: feedback != nil)
            .disabled(!controller.canSeek)
            .accessibilityLabel("播放进度")
            .frame(height: 24)
            .background(SeatSidebarGeometry(id: "hud-seek"))
            Button {
                timeDisplayOverride = alternate
                interaction.activity()
            } label: {
                // Reserve the widest value so the seek track never shifts while
                // dragging through the one-hour boundary or switching modes.
                ZStack(alignment: .trailing) {
                    Text("−" + PlaybackTimeLabel.clock(controller.durationSeconds)).hidden().accessibilityHidden(true)
                    Text(trailing).playbackTimeShadow()
                }
                .lineLimit(1).padding(.horizontal, 6).frame(minHeight: 24)
            }
            .buttonStyle(SeatInsetButtonStyle(policy: material))
            .disabled(!hasDuration)
            .accessibilityIdentifier("playback-time-display")
            .accessibilityLabel(timeDisplay == .remaining ? "剩余时间" : "总时长")
            .accessibilityValue(hasDuration ? trailing : "未知")
            .accessibilityHint(hasDuration ? "在当前窗口显示\(alternate.label)" : "时长未知")
            .help(hasDuration ? "在当前窗口显示\(alternate.label)" : "时长未知")
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
    }

    @ViewBuilder private var volumeControl: some View {
        let symbol = controller.volume == 0 ? "speaker.slash.fill" : controller.volume <= 0.33 ? "speaker.wave.1.fill"
            : controller.volume <= 0.66 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        let percent = controller.volume.formatted(.percent.precision(.fractionLength(0)))
        if inlineVolume {
            HStack(spacing: 1) {
                let action = controller.volume > 0 ? "静音" : "恢复音量"
                Button { controller.toggleMute() } label: { toolbarIcon("音量", symbol: symbol) }
                    .buttonStyle(SeatInsetButtonStyle(policy: material))
                    .accessibilityLabel(action)
                    .help("\(action)（M）")
                volumeSlider(percent)
                    .controlSize(.small)
                    .frame(width: 74)
                    .background(SeatSidebarGeometry(id: "hud-volume-slider"))
                    .help("音量 \(percent)（↓ / ↑）")
            }
        } else {
            Button { panel = .volume } label: { toolbarIcon("音量", symbol: symbol) }
                .buttonStyle(SeatInsetButtonStyle(policy: material))
                .accessibilityValue(percent).help("音量 \(percent)（M 静音）")
                .popover(item: presentedPanel(at: .volume), arrowEdge: .bottom, content: panelContent)
        }
    }

    private func volumeSlider(_ percent: String) -> some View {
        Slider(value: Binding(get: { controller.volume }, set: { controller.setVolume($0) }),
               in: 0...1, onEditingChanged: interaction.setScrubbing)
            .accessibilityLabel("音量").accessibilityValue(percent)
    }

    private var volumePanel: some View {
        let percent = controller.volume.formatted(.percent.precision(.fractionLength(0)))
        return HStack {
            Button(controller.volume > 0 ? "静音" : "恢复音量") { controller.toggleMute() }
            volumeSlider(percent).frame(width: 130)
            Text(percent).monospacedDigit()
        }.padding(14)
    }

    private var transportControls: some View {
        let steps = controller.episodeNavigation
        return HStack(spacing: 5) {
            if layout.showEpisodeNavigation && steps.hasAdjacentEpisode { episodeStep(steps.previous, previous: true) }
            if layout.showSeeking { seekButton(.backward) }
            playPauseButton
            if layout.showSeeking { seekButton(.forward) }
            if layout.showEpisodeNavigation && steps.hasAdjacentEpisode { episodeStep(steps.next, previous: false) }
        }
    }

    private var playPauseButton: some View {
        Button { controller.togglePause() } label: {
            let title = controller.isPaused ? "播放" : "暂停"
            Label(title, systemImage: controller.isPaused ? "play.fill" : "pause.fill")
                .labelStyle(.iconOnly).font(.system(size: 15, weight: .bold))
                .foregroundStyle(SeatChrome.canvas)
                .frame(width: 36, height: 36)
                .background(SeatSidebarGeometry(id: title))
        }
        .buttonStyle(SeatPlayButtonStyle(policy: material))
        .help(controller.isPaused ? "播放（空格）" : "暂停（空格）")
    }

    @ViewBuilder private var rateActions: some View {
        ForEach(PlaybackRate.presets, id: \.self) { rate in
            Button { Task { await controller.setPlaybackRate(rate) } } label: {
                trackLabel(rateLabel(rate), selected: abs(controller.playbackRate - rate) < 0.001)
            }
        }
    }

    private var rateMenu: some View {
        Menu { rateActions } label: {
            HStack(spacing: 3) {
                Text(rateLabel(controller.playbackRate)).monospacedDigit()
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).accessibilityHidden(true)
            }.font(.system(size: 13, weight: .semibold)).frame(minWidth: 44, minHeight: 34)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("播放速度，\(rateLabel(controller.playbackRate))")
        }
        .fixedSize().disabled(controller.changingPlaybackRate)
        .background(SeatSidebarGeometry(id: "播放速度"))
        .help("播放速度（[ 减速、] 加速、0 恢复）")
    }

    private var chapters: [LocalPlaybackChapter] { controller.localEngine?.snapshot.chapters ?? [] }

    enum ChapterPlacement { case hidden, settings, toolbar }

    var chapterPlacement: ChapterPlacement {
        guard !chapters.isEmpty else { return .hidden }
        // The extra menu needs room on both sides of the centered transport.
        return availableWidth >= 800 ? .toolbar : .settings
    }

    private var chapterItems: some View {
        let current = chapters.last { $0.start <= position }?.id
        return ForEach(chapters) { chapter in
            let title = chapter.title.flatMap { $0.isEmpty ? nil : $0 } ?? "第 \(chapter.id + 1) 章"
            Button {
                guard chapters.contains(chapter) else { return }
                controller.requestSeek(to: chapter.start)
            } label: {
                trackLabel("\(PlaybackTimeLabel.clock(chapter.start))  \(title)", selected: current == chapter.id)
            }
        }
    }

    private var chapterMenu: some View {
        Menu { chapterItems } label: {
            Image(systemName: "book.closed")
                .frame(width: 34, height: 34).contentShape(Rectangle())
                .accessibilityLabel("章节")
        }
        .disabled(!controller.canSeek)
        .help("跳转到章节")
        .background(SeatSidebarGeometry(id: "hud-chapters"))
    }

    // Hidden tools must present the same inspector from More as the
    // corresponding toolbar button. Only one anchor may own a popover.
    private func presentedPanel(at item: Item?) -> Binding<Panel?> {
        func current() -> Panel? {
            let anchor: Item?
            switch panel {
            case .volume: anchor = layout.hidden.contains(.volume) ? nil : .volume
            case .appearance, .ai: anchor = layout.hidden.contains(.subtitles) ? nil : .subtitles
            default: anchor = nil
            }
            return anchor == item ? panel : nil
        }
        return Binding(get: current, set: { value in
            if current() != nil || value != nil { panel = value }
        })
    }

    @ViewBuilder private func panelContent(_ panel: Panel) -> some View {
        switch panel {
        case .volume: volumePanel
        case .appearance: SubtitleSettingsPanel(controller: controller)
        case .ai: AISubtitlePanel(controller: controller, session: controller.aiSubtitles)
        case .keyboardHelp: keyboardHelp
        case .layout:
            PlaybackControlLayoutEditor(selection: layout, save: controller.setControlLayout)
        }
    }

    @ViewBuilder private var additionalActions: some View {
        if !layout.showSeeking {
            ForEach(PlaybackSeekDirection.allCases, id: \.self) { direction in
                Button(direction.label(in: controller.interfacePreferences)) { controller.requestSeek(direction) }
                    .disabled(!controller.canSeek)
            }
        }
        if !layout.showEpisodeNavigation {
            if let previous = controller.episodeNavigation.previous {
                Button("上一集") { controller.selectEpisode(id: previous.id) }.disabled(!controller.canSelectEpisode)
            }
            if let next = controller.episodeNavigation.next {
                Button("下一集") { controller.selectEpisode(id: next.id) }.disabled(!controller.canSelectEpisode)
            }
        }
        ForEach(placement.overflow) { item in
            switch item {
            case .volume:
                Button("音量…") { panel = .volume }
            case .rate:
                Menu("播放速度") { rateActions }.disabled(controller.changingPlaybackRate)
            case .subtitles:
                Menu("字幕") { subtitleActions }.disabled(controller.changingTrack || !controller.canConfigureSubtitles)
            case .audio:
                Menu("音轨") { audioActions }.disabled(controller.changingTrack)
            case .fullScreen:
                Button(fullScreenTitle) { interaction.toggleFullScreen() }
            case .pictureInPicture:
                Button { controller.togglePictureInPicture() } label: {
                    Label(pictureInPictureTitle, systemImage: pictureInPictureSymbol)
                }.disabled(!controller.canTogglePictureInPicture)
            }
        }
    }

    private var settingsMenu: some View {
        Menu {
            additionalActions
            if chapterPlacement == .settings {
                Menu("章节") { chapterItems }.disabled(!controller.canSeek)
            }
            if controller.localEngine != nil { aspectMenu }
            if let engine = controller.localEngine {
                Button {
                    guard !savingFrame, controller.canExportFrame, let window = engine.videoView.window else { return }
                    savingFrame = true
                    Task {
                        defer { savingFrame = false }
                        do { try await PlaybackFrameExport.save(from: engine, in: window) }
                        catch is CancellationError {}
                        catch { frameExportFailed = true }
                    }
                } label: {
                    Label("存储当前画面…", systemImage: "camera")
                }
                .disabled(savingFrame || !controller.canExportFrame)
                .help(AISubtitleSupport.current.frameExportHelp)
            }
            Section("当前窗口") {
                if !interaction.isFullScreen, controller.canFitWindowToVideo {
                    Button("窗口适配画面") { controller.fitWindowToVideo() }
                }
                Button(interaction.controlsAtTop ? "将控制栏移到底部" : "将控制栏移到顶部") {
                    interaction.controlsAtTop.toggle()
                    interaction.activity()
                }
            }
            Divider()
            Button("自定义控制栏…") { panel = .layout }
            Button("播放帮助与键盘快捷键") { panel = .keyboardHelp }
        } label: {
            Image(systemName: "gearshape")
                .frame(width: 34, height: 34).contentShape(Rectangle())
                .accessibilityLabel("更多播放选项")
        }
        .background(SeatSidebarGeometry(id: "更多播放选项"))
        .help("更多播放选项")
        .popover(item: presentedPanel(at: nil), arrowEdge: .bottom, content: panelContent)
    }

    private var aspectMenu: some View {
        let engine = controller.localEngine
        let choices = ["原始比例", "16:9", "4:3", "2.35:1", "1:1"]
        return Menu("画面比例") {
            ForEach(choices.indices, id: \.self) { index in
                Button {
                    guard let engine, !changingAspect else { return }
                    changingAspect = true
                    Task {
                        defer { changingAspect = false }
                        do { try await engine.adjust(.aspect, to: Double(index)); aspectError = nil }
                        catch { aspectError = error.localizedDescription }
                    }
                } label: { trackLabel(choices[index], selected: Double(index) == (engine?.adjustments[.aspect] ?? 0)) }
            }
        }
        .disabled(engine == nil || changingAspect)
    }

    @ViewBuilder private func episodeStep(_ target: MediaItem?, previous: Bool) -> some View {
        let title = previous ? "上一集" : "下一集"
        if let target {
            Button { controller.selectEpisode(id: target.id) } label: {
                toolbarIcon(title, symbol: previous ? "backward.end.fill" : "forward.end.fill")
            }
            .disabled(!controller.canSelectEpisode)
            .help("\(title) · \(controller.episodeNavigation.number(target))")
        } else {
            // Leave the play button centered at either end of a series.
            Color.clear.frame(width: 34, height: 34).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func seekButton(_ direction: PlaybackSeekDirection) -> some View {
        let title = direction.label(in: controller.interfacePreferences)
        return Button {
            controller.requestSeek(direction)
        } label: { toolbarIcon(title, symbol: direction.symbol(in: controller.interfacePreferences)) }
        .disabled(!controller.canSeek)
        .help(title + (direction == .backward ? "（←）" : "（→）"))
    }

    private func toolbarIcon(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).labelStyle(.iconOnly)
            .frame(width: 34, height: 34).contentShape(Rectangle())
            .background(SeatSidebarGeometry(id: title))
    }

    private func trackMenuLabel(_ title: String, symbol: String) -> some View {
        // Keep the two readable names and a 34-point target. Omitting just the
        // icons lets the track and volume groups share a row in a portrait window.
        Group {
            if availableWidth < 380 && !showingCompactOptions {
                Text(title)
            } else {
                Label(title, systemImage: symbol).labelStyle(.titleAndIcon)
            }
        }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 4).frame(minWidth: 34, minHeight: 34).contentShape(Rectangle())
            .accessibilityElement(children: .ignore).accessibilityLabel(title)
    }
    private func rateLabel(_ rate: Double) -> String { String(format: "%g×", rate) }
    private var keyboardHelp: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("播放快捷键").font(.headline)
            shortcutRow("空格", "播放 / 暂停")
            shortcutRow("←", PlaybackSeekDirection.backward.label(in: controller.interfacePreferences))
            shortcutRow("→", PlaybackSeekDirection.forward.label(in: controller.interfacePreferences))
            shortcutRow("↓ / ↑", "音量减少 / 增加 5%")
            shortcutRow("M", "静音 / 恢复原音量")
            shortcutRow("[ / ]", "降低 / 提高一档速度")
            shortcutRow("0", "恢复 1× 速度")
            shortcutRow("F / Esc", "切换全屏 / 退出全屏")
            shortcutRow("P", "进入 / 退出画中画")
            if AISubtitleSupport.current != .none { shortcutRow("⇧⌘A", "AI 字幕设置") }
            if controller.item.type == "Episode" {
                shortcutRow("⇧⌘E", "选集，方向键选择，回车播放")
                shortcutRow("⌥⌘← / →", "上一集 / 下一集")
            }
            shortcutRow("单击画面", "播放 / 暂停")
            shortcutRow("双击画面", "切换全屏")
            shortcutRow("右键点按", "打开播放菜单")
            shortcutRow("悬停进度条", "预览时间或画面")
            Text("快捷键仅作用于当前播放窗口。菜单、输入框及对话框打开时保留其正常操作。").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.font(.system(size: 13)).padding(20).frame(width: 340)
    }
    private func shortcutRow(_ key: String, _ description: String) -> some View {
        HStack { Text(key).monospaced().frame(width: 90, alignment: .leading); Text(description) }
    }
    @ViewBuilder private var audioActions: some View {
        Section("\(trackMenu.scope) · 在此 Mac 记住选择") {
            Button { Task { await controller.useApplicationAudioSelection() } } label: {
                trackLabel(trackMenu.audioDefault, selected: controller.followsApplicationAudio)
            }
        }
        if controller.audioTracks.isEmpty { Text("没有可用音轨") }
        else {
            Section("可用音轨") {
                ForEach(controller.audioTracks) { track in
                    Button { Task { await controller.selectAudioTrack(track.id) } } label: {
                        trackLabel(PlaybackTrackLabel.text(track), selected: controller.selectedAudioTrackID == track.id)
                    }
                }
            }
        }
    }

    private var audioMenu: some View {
        Menu { audioActions } label: { trackMenuLabel("音轨", symbol: "waveform") }
        .fixedSize().disabled(controller.changingTrack)
        .background(SeatSidebarGeometry(id: "音轨"))
        .help("音轨 · \(trackMenu.scope)的选择会保存在此 Mac 上")
    }
    @ViewBuilder private var subtitleActions: some View {
        if AISubtitleSupport.current != .none {
            Button { panel = .ai } label: {
                Label("AI 字幕…", systemImage: "sparkles")
            }
            if controller.aiSubtitles.selection.enabled {
                Button("关闭 AI 字幕") { controller.aiSubtitles.disable() }
            }
        }
        Section("\(trackMenu.scope) · 在此 Mac 记住选择") {
            Button { Task { await controller.useApplicationSubtitleSelection() } } label: {
                trackLabel(trackMenu.subtitleDefault, selected: controller.followsApplicationSubtitle)
            }
        }
        Section("可用字幕") {
            Button { Task { await controller.selectSubtitleTrack(nil) } } label: {
                trackLabel(controller.aiSubtitles.selection.transcribe ? "关闭原字幕" : "关闭字幕",
                           selected: controller.selectedSubtitleTrackID == nil)
            }
            ForEach(controller.subtitleTracks) { track in
                Button { Task { await controller.selectSubtitleTrack(track.id) } } label: {
                    trackLabel(PlaybackTrackLabel.text(track), selected: controller.selectedSubtitleTrackID == track.id)
                }
            }
        }
        if !controller.serverSubtitles.isEmpty {
            Section("服务器外挂字幕") {
                ForEach(controller.serverSubtitles) { subtitle in
                    Button { Task { await controller.selectServerSubtitle(subtitle) } } label: {
                        trackLabel(subtitle.title, selected: controller.serverSubtitleIsSelected(subtitle))
                    }
                }
            }
        }
        Divider()
        Button("添加外挂字幕…") { Task { await controller.importExternalSubtitle() } }
        Button("字幕设置…") { panel = .appearance }
    }

    private var subtitleMenu: some View {
        Menu { subtitleActions } label: {
            trackMenuLabel("字幕", symbol: AISubtitleSupport.current != .none && controller.aiSubtitles.selection.enabled
                           ? "captions.bubble.fill" : "captions.bubble")
        }
        .fixedSize().disabled(controller.changingTrack || !controller.canConfigureSubtitles)
        .background(SeatSidebarGeometry(id: "字幕"))
        .help("字幕 · \(trackMenu.scope)的选择会保存在此 Mac 上")
        .popover(item: presentedPanel(at: .subtitles), arrowEdge: .bottom, content: panelContent)
    }
    @ViewBuilder private func trackLabel(_ text: String, selected: Bool) -> some View {
        if selected { Label(text, systemImage: "checkmark") } else { Text(text) }
    }
}


private struct SubtitleSettingsPanel: View {
    @ObservedObject var controller: NativePlaybackController
    private var settings: SubtitlePresentation { controller.subtitlePresentation }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("字幕设置").font(.headline)
                Spacer()
                Button("恢复默认外观") { Task { await controller.useApplicationSubtitleDefaults() } }
                    .help("字号和样式改为继承应用默认，保留时间偏移与音轨、字幕选择。")
            }
            let scope = PlaybackTrackMenuPresentation(item: controller.item, defaults: controller.playbackDefaults).scope
            Text("\(scope) · 调整立即生效，并在此 Mac 上记住。")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("字幕时间")
                    Spacer()
                    Text(delayLabel).monospacedDigit().accessibilityLabel("字幕时间偏移，\(delayLabel)")
                }
                HStack {
                    Button("提前 0.5 秒") { Task { await controller.setSubtitleDelay(settings.delaySeconds - 0.5) } }
                        .disabled(settings.delaySeconds <= -30)
                    Spacer()
                    Button("归零") { Task { await controller.setSubtitleDelay(0) } }
                    Spacer()
                    Button("延后 0.5 秒") { Task { await controller.setSubtitleDelay(settings.delaySeconds + 0.5) } }
                        .disabled(settings.delaySeconds >= 30)
                }
                Text("字幕比声音早出现时，选择延后；支持前后 30 秒。").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("字号")
                    Spacer()
                    Picker("字号", selection: Binding(get: { settings.fontSize }, set: { size in
                        Task { await controller.setSubtitleFontSize(size) }
                    })) {
                        Text("小 · 32").tag(32.0)
                        Text("标准 · 48").tag(48.0)
                        Text("大 · 60").tag(60.0)
                        Text("特大 · 72").tag(72.0)
                    }.labelsHidden().frame(width: 160)
                }
                Picker("样式", selection: Binding(get: { settings.style }, set: { style in
                    Task { await controller.setSubtitleStyle(style) }
                })) {
                    Text("保留原样式").tag(SubtitlePresentation.Style.original)
                    Text("白字描边").tag(SubtitlePresentation.Style.outlined)
                    Text("黑底白字").tag(SubtitlePresentation.Style.boxed)
                    Text("黄色描边").tag(SubtitlePresentation.Style.yellow)
                }
                Text(controller.selectedSubtitleIsBitmap
                     ? "当前为图片字幕，仅支持时间调整；字号和样式适用于文字字幕。"
                     : "保留原样式时按比例缩放；其他样式会覆盖 ASS 的字体和颜色。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.disabled(controller.selectedSubtitleIsBitmap)
            Text("恢复默认外观会沿用打开窗口时的默认字号和样式，保留时间偏移及字幕、音轨选择。").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = controller.trackMessage {
                Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }.font(.system(size: 13)).padding(20).frame(width: 370).disabled(controller.changingTrack || controller.preparing || controller.stopping)
    }
    private var delayLabel: String {
        if abs(settings.delaySeconds) < 0.01 { return "无偏移" }
        return String(format: "%@ %.1f 秒", settings.delaySeconds > 0 ? "延后" : "提前", abs(settings.delaySeconds))
    }
}
