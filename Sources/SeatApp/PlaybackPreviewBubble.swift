import AppKit

/// The endpoints of a horizontal slider are *knob centres*. Both hover
/// hit testing and the bubble use the same scale, in the slider's points.
/// Reading knobRect alone would anchor a hover to the live playhead.
struct PlaybackPreviewTrack {
    let centerY: CGFloat
    private let start: CGFloat
    private let span: CGFloat
    private let minimum: Double
    private let duration: Double

    @MainActor
    init?(_ slider: NSSlider) {
        guard !slider.isVertical, let cell = slider.cell as? NSSliderCell else { return nil }
        let track = cell.trackRect.insetBy(dx: cell.knobThickness / 2, dy: 0)
        guard !track.isEmpty, track.width.isFinite, track.midY.isFinite, slider.minValue.isFinite,
              slider.maxValue.isFinite, slider.minValue < slider.maxValue else { return nil }
        // The knob travels along trackRect, but drawBar(inside:flipped:)
        // paints barRect. Their Y centres can differ on a taller slider.
        let bar = cell.barRect(flipped: slider.isFlipped)
        guard bar.midY.isFinite else { return nil }
        centerY = bar.midY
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
    enum Direction { case above, below, automatic }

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
        guard let host = superview as? PlaybackPreviewSurface, let track = PlaybackPreviewTrack(slider) else {
            canShowThumbnail = false
            isHidden = true
            return
        }
        let anchor = slider.convert(NSPoint(x: track.x(at: seconds), y: track.centerY), to: host)
        let visible = host.bounds.intersection(host.visibleRect)
        clock.stringValue = PlaybackTimeLabel.clock(seconds)
        func placement(hasImage: Bool) -> NSRect {
            Self.placement(in: visible, flipped: host.isFlipped, anchor: anchor, direction: host.direction,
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
        // Keep the clock on the edge nearest the rail. The image grows
        // away from it, including when the controls are above the video.
        let above = host.isFlipped ? position.midY < anchor.y : position.midY > anchor.y
        clock.frame = NSRect(x: 0, y: above ? 6 : bounds.height - 23, width: bounds.width, height: 17)
        thumbnail.isHidden = !showsImage
        thumbnail.frame = NSRect(x: 6, y: above ? 26 : 6, width: max(0, bounds.width - 12), height: max(0, bounds.height - 32))
        let visibleImage = showsImage ? image : nil
        if visibleImage !== displayedImage {
            displayedImage = visibleImage
            thumbnail.image = visibleImage.map { NSImage(cgImage: $0, size: .zero) }
        }
    }

    static func placement(in rect: NSRect, flipped: Bool, anchor: NSPoint, direction: Direction = .automatic,
                          clockWidth: CGFloat, hasImage: Bool) -> NSRect {
        guard rect.width >= clockWidth + 20, rect.height >= 40 else { return .zero }
        let available = rect.insetBy(dx: 6, dy: 6)
        // Round the shared edge once. The top dock's button row can put
        // the track outside the host, so also respect the host boundary.
        let gap: CGFloat = 11.5
        let beforeEnd = min(available.maxY, (anchor.y - gap).rounded())
        let afterStart = max(available.minY, (anchor.y + gap).rounded())
        let before = beforeEnd - available.minY
        let after = available.maxY - afterStart
        let aboveRoom = flipped ? before : after
        let belowRoom = flipped ? after : before
        let maxImageWidth = min(144, available.width - 12)
        // Only the compact popover can choose either side. A short player
        // must shrink to a clock instead of crossing onto the button row.
        let above: Bool
        switch direction {
        case .above: above = true
        case .below: above = false
        case .automatic:
            let preferredHeight = 32 + floor(maxImageWidth * 9 / 16)
            above = aboveRoom >= preferredHeight || aboveRoom >= belowRoom
        }
        let capacity = above ? aboveRoom : belowRoom
        guard capacity >= 28 else { return .zero }
        let imageWidth = min(maxImageWidth, floor((capacity - 32) * 16 / 9))
        let fullHeight: CGFloat = imageWidth >= 64 ? 32 + floor(imageWidth * 9 / 16) : 28
        let show = hasImage && fullHeight > 28
        let width = min(available.width, max(clockWidth + 22, show ? imageWidth + 12 : 72))
        let height: CGFloat = show ? fullHeight : 28
        let x = min(available.maxX - width, max(available.minX, (anchor.x - width / 2).rounded()))
        let y = above == flipped ? beforeEnd - height : afterStart
        return NSRect(x: x, y: y, width: width, height: height)
    }
}
