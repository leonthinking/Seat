import SwiftUI

/// The original bounds preserve rounded edges when part of a card is scrolled out of view.
struct ShelfRefreshRegion: Equatable {
    let frame: CGRect
    let visibleFrame: CGRect
    let cornerRadius: CGFloat
    let isBackdrop: Bool
    let detailTone: DetailArtworkTone

    init?(frame: CGRect, viewport: CGRect, scrollClips: [CGRect], cornerRadius: CGFloat,
          isBackdrop: Bool = false, detailTone: DetailArtworkTone = .neutral) {
        guard !frame.isInfinite, !frame.isNull, frame.width > 0, frame.height > 0 else { return nil }
        let visible = scrollClips.reduce(frame.intersection(viewport)) { $0.intersection($1) }
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
        self.frame = frame
        self.visibleFrame = visible
        self.cornerRadius = cornerRadius
        self.isBackdrop = isBackdrop
        self.detailTone = detailTone
    }
}

struct ShelfRefreshRegionsKey: PreferenceKey {
    static var defaultValue: [ShelfRefreshRegion] { [] }
    static func reduce(value: inout [ShelfRefreshRegion], nextValue: () -> [ShelfRefreshRegion]) {
        value.append(contentsOf: nextValue())
    }
}

private enum ShelfViewportKey: EnvironmentKey {
    static let defaultValue: CGSize? = nil
}

private enum CollectGridRegions: EnvironmentKey {
    static let defaultValue = false
}

private struct GridRegion {
    let bounds: Anchor<CGRect>
    let radius: CGFloat
    let backdrop: Bool
    let tone: DetailArtworkTone
}

private struct GridRegionsKey: PreferenceKey {
    static var defaultValue: [GridRegion] { [] }
    static func reduce(value: inout [GridRegion], nextValue: () -> [GridRegion]) {
        value.append(contentsOf: nextValue())
    }
}

private enum RefreshCoordinates: Hashable { case viewport, page }

private extension EnvironmentValues {
    var collectGridRegions: Bool {
        get { self[CollectGridRegions.self] }
        set { self[CollectGridRegions.self] = newValue }
    }
    var shelfViewportSize: CGSize? {
        get { self[ShelfViewportKey.self] }
        set { self[ShelfViewportKey.self] = newValue }
    }
}

extension View {
    func shelfRefreshViewport(_ size: CGSize) -> some View {
        coordinateSpace(name: RefreshCoordinates.viewport).environment(\.shelfViewportSize, size)
    }

    /// A full-page transition changes the page's position in the window,
    /// but not the final location of the refresh placeholders within it.
    func shelfRefreshPage() -> some View {
        coordinateSpace(name: RefreshCoordinates.page)
    }

    /// A flat grid shares its enclosing scroll clips. Resolve all the card
    /// and caption anchors against a single reader as the grid scrolls.
    func shelfRefreshGrid() -> some View {
        environment(\.collectGridRegions, true)
            .backgroundPreferenceValue(GridRegionsKey.self) { regions in
                GridRefreshMeasurement(regions: regions)
            }
    }

    func shelfRefreshRegionsVisible(_ visible: Bool) -> some View {
        // Suppress the contribution of a covered route at its boundary.
        // Switching tabs shouldn't dismantle and remount the measurement
        // views for every poster and label on the retained page.
        transformPreference(ShelfRefreshRegionsKey.self) { if !visible { $0 = [] } }
            .transformPreference(GridRegionsKey.self) { if !visible { $0 = [] } }
    }

    func shelfRefreshRegion(cornerRadius: CGFloat = 6, isBackdrop: Bool = false) -> some View {
        modifier(ShelfRegionMeasurement(cornerRadius: cornerRadius, isBackdrop: isBackdrop))
    }
}

private struct GridRefreshMeasurement: View {
    @Environment(\.shelfViewportSize) private var size
    let regions: [GridRegion]

    var body: some View {
        if let size, !regions.isEmpty {
            GeometryReader { grid in
                let context = RefreshLayout(grid, size: size)
                Color.clear.preference(key: ShelfRefreshRegionsKey.self, value: regions.compactMap { region in
                    context.region(grid[region.bounds], radius: region.radius, backdrop: region.backdrop, tone: region.tone)
                })
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct RefreshLayout {
    let frame: CGRect
    let viewport: CGRect
    let clips: [CGRect]

    init(_ geometry: GeometryProxy, size: CGSize) {
        // Pages below an error banner still need the viewport's origin.
        let page = geometry.bounds(of: .named(RefreshCoordinates.page))
        let space: RefreshCoordinates = page?.size == size ? .page : .viewport
        let frame = geometry.frame(in: .named(space))
        self.frame = frame
        viewport = CGRect(origin: .zero, size: size)
        clips = [Axis.horizontal, .vertical].compactMap { axis in
            geometry.bounds(of: .scrollView(axis: axis))?.offsetBy(dx: frame.minX, dy: frame.minY)
        }
    }

    func region(_ bounds: CGRect? = nil, radius: CGFloat, backdrop: Bool, tone: DetailArtworkTone) -> ShelfRefreshRegion? {
        ShelfRefreshRegion(frame: bounds?.offsetBy(dx: frame.minX, dy: frame.minY) ?? frame,
                           viewport: viewport, scrollClips: clips, cornerRadius: radius,
                           isBackdrop: backdrop, detailTone: tone)
    }
}

private struct ShelfRegionMeasurement: ViewModifier {
    @Environment(\.detailArtworkAppearance) private var appearance
    @Environment(\.shelfViewportSize) private var size
    @Environment(\.collectGridRegions) private var collectsGrid
    let cornerRadius: CGFloat
    let isBackdrop: Bool

    func body(content: Content) -> some View {
        if collectsGrid {
            content.anchorPreference(key: GridRegionsKey.self, value: .bounds) { bounds in
                [GridRegion(bounds: bounds, radius: cornerRadius, backdrop: isBackdrop, tone: appearance.tone)]
            }
        } else {
            content.background {
                if let size {
                    GeometryReader { geometry in
                        if let region = RefreshLayout(geometry, size: size)
                            .region(radius: cornerRadius, backdrop: isBackdrop, tone: appearance.tone) {
                            Color.clear.preference(key: ShelfRefreshRegionsKey.self, value: [region])
                        }
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
    }
}

/// Draw the pre-refresh viewport; the original scroll view remains mounted behind it.
struct ShelfRefreshSnapshot: View {
    let regions: [ShelfRefreshRegion]
    var keepsDetailBackground = false
    var revealsWindowPalette = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Canvas { context, _ in
            for backdrop in [true, false] {
                for region in regions where region.isBackdrop == backdrop {
                    let tone = keepsDetailBackground && !reduceTransparency && contrast != .increased ? region.detailTone : .neutral
                    let color = backdrop ? (tone == .neutral ? ShelfRefreshSkeleton.backdrop : tone.panelFill) : tone.placeholderFill
                    var clipped = context
                    clipped.clip(to: Path(region.visibleFrame))
                    let path = Path(roundedRect: region.frame, cornerRadius: region.cornerRadius, style: .continuous)
                    clipped.fill(path, with: .color(color))
                }
            }
        }
        .background {
            if !keepsDetailBackground && !revealsWindowPalette { SeatStyle.background }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Place these inside the existing page's scroll hierarchy when the first load
/// has no cards to measure. The caller supplies the page's padding and headings.
struct ShelfRefreshSkeleton: View {
    enum Layout {
        case hero, continuingRail, libraryTiles(count: Int), posterRail, grid(continuing: Bool)
    }

    static let backdrop = Color(red: 0.105, green: 0.12, blue: 0.148)
    static let fill = Color(red: 0.16, green: 0.18, blue: 0.21)
    let layout: Layout
    let posterSize: PosterSize
    let mode: MediaDisplayMode

    init(_ layout: Layout, posterSize: PosterSize = .standard, mode: MediaDisplayMode = .posters) {
        self.layout = layout
        self.posterSize = posterSize
        self.mode = mode
    }

    var body: some View {
        Group {
            switch layout {
            case .hero:
                Rectangle().fill(Self.backdrop)
                    .shelfRefreshRegion(cornerRadius: 0, isBackdrop: true)
                    .overlay(alignment: .bottomLeading) {
                        GeometryReader { geometry in
                            VStack(alignment: .leading, spacing: 12) {
                                bar(width: min(320, geometry.size.width * 0.54), height: 36)
                                bar(width: 112, height: 12)
                                bar(width: min(480, geometry.size.width * 0.66), height: 12)
                            }
                            .padding(.leading, geometry.size.width < 760 ? 24 : 40)
                            .padding(.bottom, HomeHeroCarousel.copyBottomInset)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
            case .continuingRail:
                rail(continuing: true)
            case .posterRail:
                rail(continuing: false)
            case .libraryTiles(let count):
                if count == 1 {
                    // The single library opens from a full-width action, not a grid tile.
                    Label("打开当前片库", systemImage: "arrow.right")
                        .padding(12).hidden().frame(maxWidth: .infinity)
                        .overlay { shape(12) }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
                        ForEach(0..<max(0, count), id: \.self) { _ in
                            shape(12).frame(height: 56)
                        }
                    }
                }
            case .grid(let continuing):
                LazyVGrid(columns: mode.columns(posterSize, continuing: continuing), alignment: .leading,
                          spacing: mode.rowSpacing) {
                    ForEach(0..<18, id: \.self) { _ in
                        if mode == .list {
                            HStack(spacing: 15) {
                                shape(9).frame(width: 74, height: 111)
                                VStack(alignment: .leading, spacing: 8) {
                                    bar(width: 120, height: 14)
                                    bar(width: 85, height: 10)
                                }
                            }
                        } else {
                            card(continuing: continuing)
                        }
                    }
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func rail(continuing: Bool) -> some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: continuing ? 16 : 18) {
                ForEach(0..<12, id: \.self) { _ in
                    card(continuing: continuing).frame(width: continuing ? HomeHeroCarousel.continuingCardWidth : posterSize.homeWidth)
                }
            }
            .fixedSize(horizontal: false, vertical: continuing)
            .padding(.bottom, continuing ? 4 : 6)
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func card(continuing: Bool) -> some View {
        if continuing {
            VStack(alignment: .leading, spacing: 0) {
                shape(0).aspectRatio(ContinueCard.imageAspectRatio, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    DetailPlaceholderLine(width: 100, font: .system(size: 13, weight: .semibold))
                    DetailPlaceholderLine(width: 68, font: .system(size: 11))
                }
                .padding(.horizontal, 5)
                .frame(minHeight: HomeHeroCarousel.continuingCaptionHeight)
            }
        } else {
            VStack(alignment: .leading, spacing: 7) {
                shape(9).aspectRatio(2 / 3, contentMode: .fit)
                VStack(alignment: .leading, spacing: 3) {
                    DetailPlaceholderLine(width: 92, font: .system(size: 12, weight: .semibold))
                    DetailPlaceholderLine(width: 48, font: .system(size: 11))
                }.padding(.horizontal, 4)
            }
        }
    }

    private func shape(_ radius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Self.fill)
            .shelfRefreshRegion(cornerRadius: radius)
    }

    private func bar(width: CGFloat, height: CGFloat) -> some View {
        Capsule().fill(Color.white.opacity(0.12)).frame(width: width, height: height)
            .shelfRefreshRegion(cornerRadius: height / 2)
    }
}
