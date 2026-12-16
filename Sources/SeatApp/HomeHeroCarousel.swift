import Combine
import SwiftUI
import SeatCore

/// A banner can be visible before its artwork finishes loading.
struct HomeBannerSelection: Equatable {
    let scope: HomeArtworkScope
    let itemID: String
    let selectionID: UUID?

    func matches(scope: HomeArtworkScope, itemID: String, selectionID: UUID?) -> Bool {
        self.scope == scope && self.itemID == itemID && (selectionID == nil || self.selectionID == selectionID)
    }
}

/// Keeps the selected work stable across detail visits and harmless metadata updates.
struct HomeCarouselPosition {
    private(set) var selectedID: String?
    private(set) var direction = 1
    var isPaused = false

    func index(in ids: [String]) -> Int? {
        guard !ids.isEmpty else { return nil }
        return selectedID.flatMap { ids.firstIndex(of: $0) } ?? 0
    }

    mutating func select(_ id: String, in ids: [String], relativeTo displayedID: String? = nil) {
        guard let target = ids.firstIndex(of: id) else { return }
        let origin = displayedID.flatMap { ids.firstIndex(of: $0) } ?? index(in: ids)
        if let current = origin, target != current { direction = target > current ? 1 : -1 }
        selectedID = id; isPaused = true
    }

    mutating func reconcile(with ids: [String]) {
        if selectedID.map({ ids.contains($0) }) != true { selectedID = ids.first }
    }

    mutating func advance(by delta: Int, in ids: [String], relativeTo displayedID: String? = nil) {
        isPaused = true
        move(by: delta, in: ids, relativeTo: displayedID)
    }

    mutating func automaticRotationPreferenceChanged(to enabled: Bool) {
        if enabled { isPaused = false }
    }

    mutating func advanceAutomatically(in ids: [String], isAllowed: Bool, rotationEnabled: Bool = true,
                                       controlsEngaged: Bool = false) {
        guard rotationEnabled, isAllowed, !controlsEngaged, !isPaused, ids.count > 1 else { return }
        move(by: 1, in: ids)
    }

    private mutating func move(by delta: Int, in ids: [String], relativeTo displayedID: String? = nil) {
        guard let current = index(in: ids) else { selectedID = nil; return }
        let offset = delta % ids.count
        var travel = offset
        if let displayed = displayedID.flatMap({ ids.firstIndex(of: $0) }) {
            // Requests accumulate while the visible pair finishes. Undoing one
            // queued step must not reverse a journey still ahead of that pair.
            // Unwrap along the previous intent so first/last wrap keeps its path.
            let pending = direction > 0
                ? (current - displayed + ids.count) % ids.count
                : -((displayed - current + ids.count) % ids.count)
            travel += pending
        }
        if travel != 0 { direction = travel > 0 ? 1 : -1 }
        selectedID = ids[(current + offset + ids.count) % ids.count]
    }
}

struct HomeHeroCarousel: View {
    static let copyBottomInset: CGFloat = 28
    /// Share the gap with the shelf, stopping before its stationary heading.
    static let shelfGap: CGFloat = 28
    static let continuingCardWidth: CGFloat = 254
    static let continuingSpacing: CGFloat = 16

    /// Reserve the same room before and after Resume arrives. Keep the cover's
    /// title and synopsis intact in short windows where the row must scroll.
    static func height(for viewport: CGSize) -> CGFloat {
        let heading = shelfGap + 22 + continuingSpacing
        let image = ceil(continuingCardWidth * 9 / 16)
        let progressAndCaption: CGFloat = 2 + 16 + 6 + 13 + 28
        let railAndBottomInsets: CGFloat = 4 + 24
        let available = viewport.height - heading - image - progressAndCaption - railAndBottomInsets
        return max(440, min(780, viewport.width * 9 / 16, available))
    }

    @ObservedObject var model: ApplicationModel
    let items: [MediaItem]
    let libraryName: String
    let isVisible: Bool
    var toolbarInteracting = false
    var toolbarBottom = SeatSidebarMetrics.titlebarHeight
    var canvasHeight: CGFloat? = nil
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var position = HomeCarouselPosition()
    @State private var motion = HomeCarouselMotion()
    @State private var isHovered = false
    @State private var intersectsViewport = true
    @State private var entryFocused = false
    private let timer = Timer.publish(every: 8, on: .main, in: .common).autoconnect()
    private var ids: [String] { items.map(\.id) }
    private var scope: HomeArtworkScope? { HomeArtworkScope(model: model) }
    private var displayedIndex: Int? {
        motion.currentID.flatMap { ids.firstIndex(of: $0) } ?? position.index(in: ids)
    }

    private var visibleSelection: HomeBannerSelection? {
        guard isVisible, intersectsViewport, !motion.isTransitioning, !model.isToolbarRefreshing,
              let scope, let index = displayedIndex else { return nil }
        return HomeBannerSelection(scope: scope, itemID: items[index].id, selectionID: motion.selectionID)
    }

    var body: some View {
        if let index = displayedIndex {
            let currentID = items[index].id
            let renderedIDs = motion.currentID == nil ? [currentID] : motion.renderedIDs(in: ids)
            Rectangle().fill(.clear)
                .overlay {
                    GeometryReader { geometry in
                        let coveredHeight = min(geometry.size.height, max(0, toolbarBottom - geometry.frame(in: .global).minY))
                        ZStack(alignment: .bottomLeading) {
                            // Stable IDs retain loaded adjacent posters. Only the two
                            // moving pages are visible, and only the current one acts.
                            ForEach(renderedIDs, id: \.self) { id in
                                if let item = items.first(where: { $0.id == id }) {
                                    slide(item, geometry: geometry, isCurrent: id == currentID)
                                        .frame(width: geometry.size.width, height: geometry.size.height)
                                        .offset(x: motion.offset(for: id) * geometry.size.width)
                                        .opacity(id == currentID || id == motion.outgoingID ? 1 : 0)
                                        .zIndex(id == motion.outgoingID ? 1 : 0)
                                        .allowsHitTesting(id == currentID && !motion.isTransitioning)
                                        .disabled(id != currentID || motion.isTransitioning)
                                        .accessibilityHidden(id != currentID)
                                }
                            }
                            detailEntry(items[index])
                                .accessibilityHidden(coveredHeight >= geometry.size.height)
                                .padding(.top, coveredHeight)
                                .zIndex(2)
                        }
                        .preference(key: HeroVisibilityKey.self,
                                    value: geometry.frame(in: .named("home-scroll-viewport")).maxY > 0)
                    }
                }
                // Feather the complete moving pair into the stationary field.
                // A single continuous mask straddles the old horizontal seam.
                .padding(.bottom, Self.shelfGap)
                .mask {
                    VStack(spacing: 0) {
                        Color.white
                        // Ease only the ends, where a first step away from
                        // near-black can become a visible band at 1×.
                        LinearGradient(stops: [
                            .init(color: .white, location: 0),
                            .init(color: .white.opacity(0.94), location: 0.10),
                            .init(color: .white.opacity(0.06), location: 0.90),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                            .frame(height: Self.copyBottomInset + Self.shelfGap)
                    }
                }
                .padding(.bottom, -Self.shelfGap)
                .transformPreference(HomeShelfArtworkKey.self) { artwork in
                    artwork.sidebarVisible = isVisible && intersectsViewport && !model.isToolbarRefreshing
                    artwork.sidebarSelection = motion.selectionID
                    artwork.movesSidebar = artwork.sidebarVisible && motion.isTransitioning && !reduceMotion
                }
                // The window only receives a settled, visible recommendation.
                .transformPreference(HomeArtworkPreferenceKey.self) { artwork in
                    guard isVisible, intersectsViewport, !motion.isTransitioning,
                          artwork?.itemID == currentID else { artwork = nil; return }
                    artwork?.selectionID = motion.selectionID
                }
                .shelfRefreshRegion(cornerRadius: 0, isBackdrop: true)
                .background {
                    if !model.isToolbarRefreshing {
                        HomeCarouselScrollInput(
                            isEnabled: isVisible && intersectsViewport && items.count > 1
                                && model.player == nil && !model.showLogin && model.recoveryPrompt == nil,
                            scope: String(reflecting: scope), onNavigate: { change(by: $0) })
                            .accessibilityHidden(true)
                    }
                }
                .onHover { isHovered = $0 }
                .onPreferenceChange(HeroVisibilityKey.self) { intersectsViewport = $0 }
                .onChange(of: visibleSelection, initial: true) { _, selection in
                    if let selection { model.recordVisibleHomeBanner(selection) }
                }
                .onChange(of: ids, initial: true) { _, new in
                    position.reconcile(with: new)
                    settleMotion()
                }
                .onChange(of: scope) { _, _ in settleMotion() }
                .onChange(of: isVisible) { _, visible in if !visible { settleMotion() } }
                .onChange(of: reduceMotion) { _, reduced in if reduced { settleMotion() } }
                .onDisappear { settleMotion() }
                .onChange(of: model.applicationPreferences.autoRotateHomeRecommendations) { _, enabled in
                    position.automaticRotationPreferenceChanged(to: enabled)
                }
                .onReceive(timer) { _ in
                    let allowed = isVisible && intersectsViewport && scenePhase == .active && !reduceMotion
                        && model.player == nil && !model.showLogin && model.recoveryPrompt == nil && !motion.isTransitioning
                    position.advanceAutomatically(in: ids, isAllowed: allowed,
                                                  rotationEnabled: model.applicationPreferences.autoRotateHomeRecommendations,
                                                  controlsEngaged: isHovered || entryFocused || toolbarInteracting)
                    presentRequestedPosition()
                }
                .task(id: motion.generation) {
                    let generation = motion.generation
                    guard motion.isTransitioning, !reduceMotion, isVisible else { return }
                    // The initial offsets must be laid out before animating them.
                    await Task.yield()
                    guard !Task.isCancelled, generation == motion.generation else { return }
                    withAnimation(SeatMotion.posterDissolve, completionCriteria: .removed) {
                        motion.setProgress(1, generation: generation)
                    } completion: {
                        withoutMotion { _ = motion.finish(generation: generation) }
                    }
                }
                .accessibilityIdentifier("home-featured-carousel")
        }
    }

    private func slide(_ item: MediaItem, geometry: GeometryProxy, isCurrent: Bool) -> some View {
        // Keep each slide's ink and soft focus attached to that slide, even
        // while two different works are crossing the viewport.
        let size = geometry.size
        let maskHeight = max(100, size.height)
        return MediaPoster(model: model, item: item, role: .landscape, requestWidth: 1600,
                           showsPlaceholder: false, reportsHomeArtwork: true, heroCanvasHeight: canvasHeight ?? size.height)
            .accessibilityHidden(true)
            .mask {
                LinearGradient(stops: [
                    // Leave the retained window colour intact through the
                    // eighth point, including subpixel sampling on 1× screens.
                    .init(color: .clear, location: 10 / maskHeight),
                    .init(color: .white, location: 16 / maskHeight)
                ], startPoint: .top, endPoint: .bottom)
            }
            .overlayPreferenceValue(HomeArtworkPreferenceKey.self, alignment: .bottomLeading) { artwork in
                let appearance = reduceTransparency || contrast == .increased
                    ? .neutral : (artwork?.homeAppearance ?? .neutral)
                heroCopy(item, size: size, appearance: appearance, isCurrent: isCurrent)
                    .shelfRefreshRegionsVisible(isCurrent)
                    .preference(key: HomeShelfArtworkKey.self, value: HomeShelfArtwork(
                        outgoing: item.id == motion.outgoingID ? artwork : nil,
                        incoming: isCurrent ? artwork : nil,
                        progress: motion.progress))
            }
            .transformPreference(HomeArtworkPreferenceKey.self) { artwork in
                if !isCurrent { artwork = nil }
            }
    }

    private func heroCopy(_ item: MediaItem, size: CGSize, appearance: DetailArtworkAppearance, isCurrent: Bool) -> some View {
        let inset: CGFloat = size.width < 760 ? 24 : 40
        let ink = appearance.isLight ? Color.black.opacity(0.93) : Color.white
        return VStack(alignment: .leading, spacing: 10) {
            Text("片库精选 · \(libraryName)")
                .font(.system(size: 12, weight: .semibold)).tracking(0.7)
                .lineLimit(1)
            FilmLogoHost(model: model, item: item, hasBackdrop: appearance.hasArtwork,
                         active: isCurrent && isVisible && intersectsViewport && !model.isToolbarRefreshing) { logo in
                FilmHeroTitle(name: item.name, width: size.width, logo: logo, isLight: appearance.isLight,
                              isDetail: false, reportsFrame: isCurrent)
                    .background { if isCurrent { SeatSidebarGeometry(id: "home-hero-title") } }
                    .shelfRefreshRegion()
            }
            HStack(spacing: 12) {
                if let rating = item.communityRating {
                    HStack(spacing: 5) {
                        Image(systemName: "star.fill")
                            .foregroundStyle(appearance.isLight ? Color(red: 0.58, green: 0.32, blue: 0) : .yellow)
                        Text(rating, format: .number.precision(.fractionLength(1))).bold()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("评分 \(rating.formatted())")
                }
                if let year = item.productionYear { Text(String(year)) }
                Text(item.type == "Series" ? "剧集" : "影片")
                if item.durationSeconds > 0 { Text("\(Int(item.durationSeconds / 60)) 分钟") }
            }.font(.system(size: 13, weight: .semibold))
            if let overview = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                Text(overview).font(.system(size: 14)).lineSpacing(4)
                    .lineLimit(2).shelfRefreshRegion()
            }
            Text("查看详情").font(.system(size: 13, weight: .semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(ink)
        .frame(maxWidth: min(680, size.width * 0.68), alignment: .leading)
        .background {
            GeometryReader { copy in
                let top = size.height - Self.copyBottomInset - copy.size.height
                HomeArtworkWash(appearance: appearance, heroSize: size, canvasHeight: canvasHeight ?? size.height)
                    .frame(width: size.width, height: size.height + Self.shelfGap)
                    .mask {
                        HomeHeroFocusMask(copyTop: top, copyRight: inset + copy.size.width)
                    }
                    .offset(x: -inset, y: -top)
            }
        }
        .padding(.horizontal, inset)
        .padding(.bottom, Self.copyBottomInset)
    }

    /// Keep the button mounted when the selected movie changes so keyboard
    /// navigation keeps its focus while the artwork slides beneath it.
    private func detailEntry(_ item: MediaItem) -> some View {
        DetailEntryButton(model: model, item: item, kind: "hero-detail",
            beforeOpen: { pause(at: item.id) }, focusChanged: { entryFocused = $0 },
            accessibilityName: "查看推荐 \(item.name) 详情", accessibilityID: "home-featured-detail",
            activationAllowed: isVisible && !motion.isTransitioning && !model.isToolbarRefreshing) {
                Color.clear.contentShape(Rectangle())
            }
            .allowsHitTesting(isVisible && !motion.isTransitioning)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                guard entryFocused, isVisible, items.count > 1,
                      key.modifiers.intersection([.shift, .control, .option, .command]).isEmpty else { return .ignored }
                change(by: key.key == .leftArrow ? -1 : 1)
                return .handled
            }
            .contextMenu { carouselActions }
            .accessibilityActions { carouselActions }
            .help(items.count > 1 ? "查看详情，横向滑动或按左右方向键切换推荐" : "查看详情")
    }

    @ViewBuilder private var carouselActions: some View {
        if items.count > 1 {
            Button("上一部推荐") { change(by: -1) }
            Button("下一部推荐") { change(by: 1) }
            if model.applicationPreferences.autoRotateHomeRecommendations && !reduceMotion {
                Button(position.isPaused ? "继续自动轮播" : "暂停自动轮播") { position.isPaused.toggle() }
            }
        }
    }

    private func change(by delta: Int) {
        position.advance(by: delta, in: ids, relativeTo: motion.currentID)
        presentRequestedPosition()
    }
    private func pause(at id: String) { position.select(id, in: ids); settleMotion() }
    private func presentRequestedPosition() {
        guard let id = position.selectedID else { return }
        withoutMotion { _ = motion.request(id: id, direction: position.direction, animated: !reduceMotion && isVisible) }
    }
    private func settleMotion() { withoutMotion { motion.reset(to: position.selectedID) } }
    private func withoutMotion(_ action: () -> Void) {
        // Reset page offsets without suppressing the ambient backdrop's own
        // color crossfade when its active artwork preference changes.
        withTransaction(Transaction(animation: nil), action)
    }
}

/// Fade to the prepared image behind the measured text first. The rest
/// stays in focus longer so the subject keeps its original highlights.
private struct HomeHeroFocusMask: View {
    let copyTop: CGFloat
    let copyRight: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let height = max(1, geometry.size.height)
            let photoHeight = max(1, height - HomeHeroCarousel.shelfGap)
            let width = max(1, geometry.size.width)
            ZStack {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.52 * photoHeight / height),
                    .init(color: .white.opacity(0.16), location: 0.72 * photoHeight / height),
                    .init(color: .white, location: (photoHeight - HomeHeroCarousel.copyBottomInset) / height)
                ], startPoint: .top, endPoint: .bottom)
                LinearGradient(stops: [
                    .init(color: .clear, location: max(0, copyTop - 180) / height),
                    .init(color: .white, location: max(0, copyTop) / height)
                ], startPoint: .top, endPoint: .bottom)
                .mask {
                    LinearGradient(stops: [
                        .init(color: .white, location: copyRight / width),
                        .init(color: .clear, location: min(1, copyRight / width + 0.25))
                    ], startPoint: .leading, endPoint: .trailing)
                }
            }
        }
    }
}

private struct HeroVisibilityKey: PreferenceKey {
    static var defaultValue = true
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() }
}
