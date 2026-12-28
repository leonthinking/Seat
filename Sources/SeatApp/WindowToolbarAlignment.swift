import SwiftUI

/// One system selector owns both labels, the selected lens and keyboard focus.
struct BrowseToolbarTabs: NSViewRepresentable {
    static let width: CGFloat = 100
    static let height: CGFloat = 36
    struct Segment: Equatable {
        let id: String
        let title: String
    }

    @Binding var selection: String
    var segments: [Segment] = [.init(id: "home", title: "首页"), .init(id: "favorites", title: "收藏")]
    var label = "浏览视图"
    var identifier = "toolbar-tabs"
    @Environment(\.isEnabled) private var isEnabled

    final class Tabs: NSSegmentedControl {
        var choices: [Segment] = []
        var select: ((String) -> Void)?

        @objc func choose() {
            guard isEnabled, choices.indices.contains(selectedSegment) else { return }
            select?(choices[selectedSegment].id)
        }

        // In a content overlay AppKit can move only the key segment. Select
        // immediately on an unmodified arrow, as in the previous tab bar.
        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard modifiers.isEmpty, event.specialKey == .leftArrow || event.specialKey == .rightArrow else {
                super.keyDown(with: event)
                return
            }
            let previous = (event.specialKey == .leftArrow) == (userInterfaceLayoutDirection == .leftToRight)
            let destination = selectedSegment + (previous ? -1 : 1)
            guard isEnabled, choices.indices.contains(destination) else { return }
            selectedSegment = destination
            sendAction(action, to: target)
        }
    }

    func makeNSView(context: Context) -> Tabs {
        // updateNSView configures labels and accessibility together on
        // the first pass, including when the selector returns from a detail.
        let tabs = Tabs(frame: .zero)
        tabs.trackingMode = .selectOne
        tabs.target = tabs
        tabs.action = #selector(Tabs.choose)
        tabs.segmentDistribution = .fillEqually
        if #available(macOS 26, *) { tabs.borderShape = .capsule }
        #if compiler(>=6.4)
        if #available(macOS 27, *) { tabs.role = .tabs }
        #endif
        return tabs
    }

    static func dismantleNSView(_ tabs: Tabs, coordinator: ()) {
        // A retained accessibility element must not be able to activate a
        // search scope after its toolbar has been removed.
        tabs.select = nil
    }

    private func configure(_ tabs: Tabs) {
        tabs.choices = segments
        tabs.segmentCount = segments.count
        for (index, choice) in segments.enumerated() { tabs.setLabel(choice.title, forSegment: index) }
        // AppKit exposes the segmented cell and native radio buttons.
        // Preserve automation IDs without replacing those elements or labels.
        if let cell = tabs.cell as? NSSegmentedCell {
            cell.setAccessibilityIdentifier(identifier)
            cell.setAccessibilityLabel(label)
            for (index, segment) in (cell.accessibilityChildren() ?? []).enumerated() {
                guard segments.indices.contains(index) else { continue }
                (segment as? NSAccessibilityElement)?.setAccessibilityIdentifier("toolbar-" + segments[index].id)
            }
        }
    }

    func updateNSView(_ tabs: Tabs, context: Context) {
        let size: NSControl.ControlSize = if #available(macOS 26, *) { .extraLarge } else { .large }
        if tabs.controlSize != size { tabs.controlSize = size }
        if tabs.choices != segments { configure(tabs) }
        tabs.select = { if selection != $0 { selection = $0 } }
        if tabs.isEnabled != isEnabled { tabs.isEnabled = isEnabled }
        let selected = segments.firstIndex { $0.id == selection } ?? -1
        if tabs.selectedSegment != selected { tabs.selectedSegment = selected }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView tabs: Tabs, context: Context) -> CGSize? {
        let width = proposal.width ?? Self.width
        // Both toolbars already propose the exact height of the large lens.
        // Querying its intrinsic size here can trigger another AppKit layout.
        if #available(macOS 26, *), proposal.height == Self.height, tabs.controlSize == .extraLarge {
            return CGSize(width: width, height: Self.height)
        }
        return CGSize(width: width, height: tabs.intrinsicContentSize.height)
    }
}

struct ToolbarTitleBand: Equatable {
    let aspect: CGFloat
    let columns: [Bool]
    static let full = Self(aspect: 1, columns: [true])

    /// Match FilmHeroImage's top-centred aspect fill, including narrow panes.
    @MainActor
    private func samples(in frame: CGRect, viewport: CGSize) -> ArraySlice<Bool> {
        let width = max(viewport.width, FilmHeroLayout(viewport: viewport).canvasHeight * aspect)
        guard width > 0, width.isFinite, frame.width > 0 else { return [] }
        let offset = (width - viewport.width) / 2
        let scale = CGFloat(columns.count) / width
        let first = max(0, Int(floor((frame.minX + offset) * scale)))
        let end = min(columns.count, Int(ceil((frame.maxX + offset) * scale)))
        return first < end ? columns[first..<end] : []
    }

    @MainActor
    func needsContrast(in title: CGRect, viewport: CGSize) -> Bool {
        samples(in: title, viewport: viewport).contains(true)
    }

    // Switch the system appearance only when every column under this control
    // disagrees with the overall picture. A small patch should not flip a lens.
    @MainActor
    func needsOppositeInk(in frame: CGRect, viewport: CGSize) -> Bool {
        let region = samples(in: frame, viewport: viewport)
        return !region.isEmpty && !region.contains(false)
    }
}

/// Apply before a fixed-size frame. Read its position during layout so the
/// system control can adapt immediately without a state change or a new layer.
struct ToolbarControlAppearance: ViewModifier {
    let band: ToolbarTitleBand?
    let viewport: CGSize
    let paneWidth: CGFloat
    @Environment(\.colorScheme) private var fallback

    func scheme(in frame: CGRect, fallback: ColorScheme) -> ColorScheme {
        let region = frame.offsetBy(dx: -paneWidth, dy: 0)
        guard region.minX >= 0, region.maxX <= viewport.width,
              band?.needsOppositeInk(in: region, viewport: viewport) == true else { return fallback }
        return fallback == .light ? .dark : .light
    }

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let frame = geometry.frame(in: .named(ToolbarTitleContrast.space))
            content
                .environment(\.colorScheme, scheme(in: frame, fallback: fallback))
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }
}

struct ToolbarTitleContrast: ViewModifier {
    static let space = "toolbar-row"
    let band: ToolbarTitleBand?
    let viewport: CGSize
    let paneWidth: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.background {
            if let band {
                GeometryReader { geometry in
                    let title = geometry.frame(in: .named(Self.space)).offsetBy(dx: -paneWidth, dy: 0)
                    if band.needsContrast(in: title, viewport: viewport) {
                        let shade = scheme == .light ? Color.white : Color.black
                        Canvas { context, size in
                            guard let glyphs = context.resolveSymbol(id: 0) else { return }
                            context.addFilter(.blur(radius: 0.9))
                            context.addFilter(.alphaThreshold(min: 0.04, color: shade))
                            context.addFilter(.blur(radius: 2))
                            context.draw(glyphs, at: CGPoint(x: size.width / 2, y: size.height / 2))
                        } symbols: {
                            content.tag(0)
                        }
                        // Reserve a point of clear leading on each side.
                        // At 1× the line can sit halfway across a pixel.
                        .mask(LinearGradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.02),
                            .init(color: .black, location: 0.98),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom))
                        .padding(.vertical, 1)
                        .padding(.horizontal, -4)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

/// A visible toolbar needs an item for AppKit to use its unified height.
/// The spacer leaves all actions in the overlay that tracks the split view.
struct WindowToolbarAlignment: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content
                .toolbar { ToolbarSpacer(.flexible) }
                .toolbarVisibility(.visible, for: .windowToolbar)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}

/// Menus use interactive glass directly. Segmented controls and search fields
/// keep their own native tracking, so only their backdrop gets a material.
struct ToolbarCapsuleBackground: ViewModifier {
    var interactive = false
    @Environment(\.seatMaterialPolicy) private var policy
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if #available(macOS 26, *), interactive, policy.surface == .liquidGlass {
            content.glassEffect(.regular.interactive(isEnabled && policy.allowsAnimation), in: Capsule())
        } else {
            content.background { backdrop.allowsHitTesting(false).accessibilityHidden(true) }
        }
    }

    @ViewBuilder private var backdrop: some View {
        if policy.surface == .opaque {
            Capsule().fill(Color(nsColor: .windowBackgroundColor))
                .overlay {
                    if policy.emphasizesBoundary {
                        Capsule().strokeBorder(.primary.opacity(0.65), lineWidth: 1)
                    }
                }
        } else if #available(macOS 26, *) {
            Color.clear.glassEffect(.regular, in: Capsule())
        } else {
            Capsule().fill(.regularMaterial)
        }
    }
}
