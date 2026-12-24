import AppKit

/// The endpoints of a horizontal slider are *knob centres*. Both hover
/// hit testing and the bubble use the same scale, in the slider's points.
/// Reading knobRect alone would anchor a hover to the live playhead.
struct PlaybackPreviewTrack {
    private let start: CGFloat
    private let span: CGFloat
    private let minimum: Double
    private let duration: Double

    @MainActor
    init?(_ slider: NSSlider) {
        guard !slider.isVertical, let cell = slider.cell as? NSSliderCell else { return nil }
        let track = cell.trackRect.insetBy(dx: cell.knobThickness / 2, dy: 0)
        guard !track.isEmpty, track.width.isFinite, slider.minValue.isFinite,
              slider.maxValue.isFinite, slider.minValue < slider.maxValue else { return nil }
        let rtl = slider.userInterfaceLayoutDirection == .rightToLeft
        start = rtl ? track.maxX : track.minX
        span = rtl ? -track.width : track.width
        minimum = slider.minValue
        duration = slider.maxValue - minimum
    }

    func time(at x: CGFloat) -> Double { minimum + min(1, max(0, (x - start) / span)) * duration }
    func x(at time: Double) -> CGFloat { start + min(1, max(0, (time - minimum) / duration)) * span }
}

/// A non-interactive sibling of the controls. Its frame never participates in
/// SwiftUI sizing, even for a timeline inside the compact controls popover.
@MainActor
final class PlaybackPreviewBubble: NSView {
    private let clock = NSTextField(labelWithString: "")
    private let thumbnail = NSImageView()
    private let content = NSView()
    private var displayedImage: CGImage?
    private(set) var canShowThumbnail = false

    init() {
        super.init(frame: .zero)
        let workspace = NSWorkspace.shared
        let opaque = workspace.accessibilityDisplayShouldReduceTransparency || workspace.accessibilityDisplayShouldIncreaseContrast
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(workspace.accessibilityDisplayShouldIncreaseContrast ? 0.8 : 0.2).cgColor
        layer?.backgroundColor = NSColor(white: 0.08, alpha: opaque ? 1 : 0.72).cgColor
        content.autoresizingMask = [.width, .height]
        if opaque {
            addSubview(content)
        } else {
            let surface: NSView
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView()
                glass.style = .clear
                glass.cornerRadius = 14
                glass.contentView = content
                surface = glass
            } else {
                let material = NSVisualEffectView()
                material.material = .hudWindow
                material.blendingMode = .withinWindow
                material.state = .active
                material.addSubview(content)
                surface = material
            }
            surface.autoresizingMask = [.width, .height]
            addSubview(surface)
        }
        clock.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        clock.alignment = .center
        clock.textColor = .white
        clock.maximumNumberOfLines = 1
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.wantsLayer = true
        thumbnail.layer?.cornerRadius = 9
        thumbnail.layer?.masksToBounds = true
        content.addSubview(thumbnail)
        content.addSubview(clock)
        setAccessibilityElement(false)
        clock.setAccessibilityElement(false)
        thumbnail.setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func present(at seconds: Double, on slider: NSSlider, image: CGImage?) {
        guard let host = superview else { return }
        let track = slider.convert(slider.bounds, to: host)
        let x = PlaybackPreviewTrack(slider)?.x(at: seconds) ?? slider.bounds.midX
        let anchor = slider.convert(NSPoint(x: x, y: slider.bounds.midY), to: host).x
        clock.stringValue = PlaybackTimeLabel.clock(seconds)
        func placement(hasImage: Bool) -> NSRect {
            Self.placement(in: host.bounds, flipped: host.isFlipped, track: track, anchor: anchor,
                           clockWidth: clock.intrinsicContentSize.width, hasImage: hasImage)
        }
        let expanded = placement(hasImage: true)
        canShowThumbnail = expanded.height > 28
        let position = canShowThumbnail && image == nil ? placement(hasImage: false) : expanded
        // Tracking requires the bubble to follow the knob without interpolation.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if frame != position { frame = position }
        isHidden = position.isEmpty
        let showsImage = bounds.height > 28
        clock.frame = NSRect(x: 0, y: showsImage ? 5 : 6, width: bounds.width, height: 17)
        thumbnail.isHidden = !showsImage
        thumbnail.frame = NSRect(x: 6, y: 26, width: max(0, bounds.width - 12), height: max(0, bounds.height - 32))
        let visibleImage = showsImage ? image : nil
        if visibleImage !== displayedImage {
            displayedImage = visibleImage
            thumbnail.image = visibleImage.map { NSImage(cgImage: $0, size: .zero) }
        }
    }

    static func placement(in rect: NSRect, flipped: Bool, track: NSRect,
                          anchor: CGFloat, clockWidth: CGFloat, hasImage: Bool) -> NSRect {
        guard rect.width >= clockWidth + 20, rect.height >= 40 else { return .zero }
        let available = rect.insetBy(dx: 6, dy: 6)
        let gap: CGFloat = 5
        // In the main player the track is outside the safe area between the
        // captions and the dock. In the compact popover it is inside.
        let beforeEnd = min(available.maxY, track.minY - gap)
        let afterStart = max(available.minY, track.maxY + gap)
        let before = beforeEnd - available.minY
        let after = available.maxY - afterStart
        let capacity = max(before, after)
        guard capacity >= 28 else { return .zero }
        let imageWidth = min(144, available.width - 12, floor((capacity - 32) * 16 / 9))
        // Pick the side for the full bubble while the clock is still waiting
        // for its first frame, so the preview never jumps across the slider.
        let fullHeight: CGFloat = imageWidth >= 64 ? 32 + floor(imageWidth * 9 / 16) : 28
        let show = hasImage && fullHeight > 28
        let width = min(available.width, max(clockWidth + 22, show ? imageWidth + 12 : 72))
        let height: CGFloat = show ? fullHeight : 28
        let onLowerAxis = flipped ? before >= fullHeight : after < fullHeight
        let x = min(available.maxX - width, max(available.minX, anchor - width / 2))
        let y = onLowerAxis ? beforeEnd - height : afterStart
        return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }
}
