import AppKit
import Combine
import SwiftUI
import SeatCore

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

/// A menu opened from the keyboard or accessibility can keep tracking with
/// neither focus nor hover on its button. The common-mode timer still fires.
@MainActor
final class HomeCarouselMenuTracking: NSObject, ObservableObject {
    private let menus = NSHashTable<NSMenu>(options: [.weakMemory, .objectPointerPersonality])
    var isTracking: Bool { !menus.allObjects.isEmpty }

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(opened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(closed(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func opened(_ note: Notification) {
        if let menu = note.object as? NSMenu { menus.add(menu) }
    }

    @objc private func closed(_ note: Notification) {
        if let menu = note.object as? NSMenu { menus.remove(menu) }
    }
}

struct HomeHeroCarousel: View {
    static let copyBottomInset: CGFloat = 46
    /// Share the gap with the shelf, stopping before its stationary heading.
    static let shelfGap: CGFloat = 28
    static let continuingCardWidth: CGFloat = 254
    // The skeleton and title button must reserve the same hit area
    // even when the clock and title use different fallback fonts.
    static let continuingCaptionHeight: CGFloat = 65
    static let shelfHeadingHeight: CGFloat = 22
    static let continuingSpacing: CGFloat = 16

    /// The scroll viewport already excludes any notice above it. Reserve the
    /// heading and half the image, keeping captions below the fold even while
    /// the first shelf loads. Very short panes still need room for the copy.
    static func height(for viewport: CGSize) -> CGFloat {
        let imageHeight = continuingCardWidth / ContinueCard.imageAspectRatio
        return max(320, viewport.height - shelfGap - shelfHeadingHeight - continuingSpacing - imageHeight / 2)
    }

    // A disappearing clock can still deliver a tick before SwiftUI removes
    // its subscription. Revalidate the live route before starting a new drive.
    static func acceptsRotationTick(model: ApplicationModel, scope: HomeArtworkScope?) -> Bool {
        guard model.page == "home", model.detail == nil, !model.isToolbarRefreshing,
              model.player == nil, !model.showLogin, model.recoveryPrompt == nil,
              model.applicationPreferences.showHomeRecommendations,
              model.applicationPreferences.autoRotateHomeRecommendations,
              model.canBrowseCurrentMedia, model.hasDisplayHomeLibrary,
              let scope, scope == HomeArtworkScope(model: model) else { return false }
        return true
    }

    @ObservedObject var model: ApplicationModel
    let items: [MediaItem]
    let libraryName: String
    let isVisible: Bool
    var toolbarInteracting = false
    var toolbarBottom = SeatSidebarMetrics.titlebarHeight
    var canvasHeight: CGFloat? = nil

    var body: some View {
        HomeCarouselSlides(model: model, items: items, libraryName: libraryName, isVisible: isVisible,
                           toolbarInteracting: toolbarInteracting, toolbarBottom: toolbarBottom, canvasHeight: canvasHeight,
                           scope: HomeArtworkScope(model: model), refreshing: model.isToolbarRefreshing,
                           allowsNavigation: model.player == nil && !model.showLogin && model.recoveryPrompt == nil,
                           autoRotate: model.applicationPreferences.autoRotateHomeRecommendations)
    }
}

/// The parent observes model changes. Give the slides their current inputs in
/// one update, instead of laying them out with the old route first.
private struct HomeCarouselSlides: View {
    let model: ApplicationModel
    let items: [MediaItem]
    let libraryName: String
    let isVisible: Bool
    let toolbarInteracting: Bool
    let toolbarBottom: CGFloat
    let canvasHeight: CGFloat?
    let scope: HomeArtworkScope?
    let refreshing: Bool
    let allowsNavigation: Bool
    let autoRotate: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @FocusState private var focusedStep: Int?
    @Environment(\.filmHeroLink) private var heroLink
    @StateObject private var menuTracking = HomeCarouselMenuTracking()
    @State private var position = HomeCarouselPosition()
    @State private var motion = HomeCarouselMotion()
    @State private var isHovered = false
    @State private var intersectsViewport = true
    @State private var entryFocused = false
    @State private var timer = Timer.publish(every: 8, on: .main, in: .common).autoconnect()
    private var ids: [String] { items.map(\.id) }
    private var displayedIndex: Int? {
        motion.currentID.flatMap { ids.firstIndex(of: $0) } ?? position.index(in: ids)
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
                                    HomeCarouselArtwork(
                                        model: model, item: item, size: geometry.size, canvasHeight: canvasHeight,
                                        isCurrent: id == currentID, isOutgoing: id == motion.outgoingID,
                                        isOrigin: id == motion.originID, progress: motion.progress,
                                        active: id == currentID && isVisible && intersectsViewport,
                                        refreshing: refreshing)
                                        .frame(width: geometry.size.width, height: geometry.size.height)
                                        // Travel as a single slide. Repositioning each glyph
                                        // and mask individually can redraw text mid-swipe.
                                        .geometryGroup()
                                        .offset(x: motion.offset(for: id) * geometry.size.width)
                                        .opacity(id == currentID || id == motion.outgoingID ? 1 : 0)
                                        .zIndex(id == motion.originID ? 1 : 0)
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
                        .background(BrowseNavigationFrame(id: "home-hero-image"))
                        .background {
                            if !refreshing {
                                HomeCarouselScrollInput(
                                    isEnabled: isVisible && heroLink == nil && intersectsViewport && items.count > 1
                                        && allowsNavigation,
                                    scope: String(reflecting: scope), coveredHeight: coveredHeight,
                                    onNavigate: { change(by: $0) })
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
                // Feather the complete moving pair into the stationary field.
                // A single continuous mask straddles the old horizontal seam.
                .padding(.bottom, HomeHeroCarousel.shelfGap)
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
                            .frame(height: HomeHeroCarousel.shelfGap * 2)
                    }
                }
                .padding(.bottom, -HomeHeroCarousel.shelfGap)
                // Keep controls independent of the moving slides and the
                // feathered image mask, including while a logo is loading.
                .overlay {
                    if items.count > 1 {
                        GeometryReader { geometry in
                            controls(index: index, size: geometry.size,
                                     coveredHeight: max(0, toolbarBottom - geometry.frame(in: .global).minY))
                        }
                        .modifier(FilmHeroSupportingCopy(detail: false, shieldsBanner: true))
                        .disabled(!isVisible || refreshing)
                    } else if entryFocused && isVisible && !refreshing {
                        // A one-film cover has no position control. Indicate
                        // keyboard focus in the same place, outside the title.
                        Capsule().fill(.primary)
                            .frame(width: 14, height: 8)
                            .background(SeatSidebarGeometry(id: "home-featured-keyboard-position"))
                            .padding(.bottom, 15)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .modifier(FilmHeroSupportingCopy(detail: false, shieldsBanner: true))
                    }
                }
                .transformPreference(HomeShelfArtworkKey.self) { artwork in
                    artwork.sidebarVisible = isVisible && intersectsViewport && !refreshing
                    artwork.sidebarSelection = motion.selectionID
                    artwork.movesSidebar = artwork.sidebarVisible && motion.isTransitioning && !reduceMotion
                    artwork.sidebarTravel = motion.travel
                    artwork.returning = motion.returning
                }
                // The window only receives a settled, visible recommendation.
                .transformPreference(HomeArtworkPreferenceKey.self) { artwork in
                    guard isVisible, intersectsViewport, !motion.isTransitioning,
                          artwork?.itemID == currentID else { artwork = nil; return }
                    artwork?.selectionID = motion.selectionID
                }
                .shelfRefreshRegion(cornerRadius: 0, isBackdrop: true)
                .onHover { isHovered = $0 }
                .onGeometryChange(for: Bool.self) { geometry in
                    geometry.frame(in: .named("home-scroll-viewport")).maxY > 0
                } action: { intersectsViewport = $0 }
                .onChange(of: ids, initial: true) { _, new in
                    position.reconcile(with: new)
                    settleMotion()
                }
                .onChange(of: scope) { _, _ in settleMotion() }
                .onChange(of: isVisible) { _, visible in if !visible { settleMotion() } }
                .onChange(of: reduceMotion) { _, reduced in if reduced { settleMotion() } }
                .onDisappear { settleMotion() }
                .onChange(of: autoRotate) { _, enabled in
                    position.automaticRotationPreferenceChanged(to: enabled)
                }
                .background {
                    if isVisible && autoRotate && !reduceMotion {
                        Color.clear.allowsHitTesting(false).onReceive(timer) { _ in
                            guard HomeHeroCarousel.acceptsRotationTick(model: model, scope: scope) else { return }
                            let allowed = isVisible && heroLink == nil && intersectsViewport && scenePhase == .active
                                && !reduceMotion && !motion.isTransitioning
                            let previousID = position.selectedID
                            position.advanceAutomatically(in: ids, isAllowed: allowed,
                                                          rotationEnabled: autoRotate,
                                                          controlsEngaged: isHovered || entryFocused || focusedStep != nil || toolbarInteracting
                                                              || menuTracking.isTracking)
                            if previousID != position.selectedID { presentRequestedPosition(input: .automatic) }
                        }
                        .transition(.identity)
                    }
                }
                .task(id: motion.generation) { [generation = motion.generation] in
                    guard motion.isTransitioning, !reduceMotion, isVisible else { return }
                    // The initial offsets must be laid out before animating them.
                    if motion.needsLayout { await Task.yield() }
                    guard !Task.isCancelled, generation == motion.generation else { return }
                    if motion.canDrive(generation) {
                        withAnimation(motion.travel.animation, completionCriteria: .removed) {
                            motion.drive(generation: generation)
                        } completion: {
                            withoutMotion { motion.completeDrive(generation) }
                        }
                    }
                    // Defer only speculative work. Moving the next offscreen
                    // neighbour on the input frame starts another image
                    // task, competing with the two visible surfaces.
                    guard items.count > 3 else { return }
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    guard !Task.isCancelled, generation == motion.generation, motion.isTransitioning,
                          isVisible, intersectsViewport, !reduceMotion else { return }
                    motion.prepareArrival(generation: generation)
                }
                // Keep the carousel's identifier on the group. Without a
                // group SwiftUI applies it to the detail button and every label.
                .accessibilityElement(children: .contain)
                .accessibilityLabel("片库精选 · \(libraryName)")
                .accessibilityIdentifier("home-featured-carousel")
        }
    }

    /// Keep the button mounted when the selected movie changes so keyboard
    /// navigation keeps its focus while the artwork slides beneath it.
    private func detailEntry(_ item: MediaItem) -> some View {
        DetailEntryButton(model: model, item: item, kind: "hero-detail",
            beforeOpen: { pause(at: item.id) }, focusChanged: { entryFocused = $0 },
            accessibilityName: "查看推荐 \(item.name) 详情", accessibilityID: "home-featured-detail",
            activationAllowed: isVisible && !motion.isTransitioning && !refreshing) {
                Color.clear.contentShape(Rectangle())
            }
            // Focus belongs to the full cover. Only the navigation controls
            // indicate it, including when Back restores the previous responder.
            .focusEffectDisabled()
            .allowsHitTesting(isVisible && !motion.isTransitioning)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                guard entryFocused, isVisible, items.count > 1,
                      key.modifiers.intersection([.shift, .control, .option, .command]).isEmpty else { return .ignored }
                change(by: key.key == .leftArrow ? -1 : 1)
                return .handled
            }
            .contextMenu { carouselActions }
            .accessibilityActions { carouselActions }
    }

    @ViewBuilder
    private func controls(index: Int, size: CGSize, coveredHeight: CGFloat) -> some View {
        // The visible slide owns the indicator, never a queued destination.
        if size.height - coveredHeight >= HomeHeroCarousel.copyBottomInset {
            HomeCarouselIndicator(current: index, count: items.count, focused: entryFocused, onSelect: select)
                .background(SeatSidebarGeometry(id: "home-featured-position"))
                .position(x: size.width / 2, y: size.height - 19)
        }
        // Clear two lines of the compact/regular title and synopsis.
        // Never move the click targets when the next title wraps.
        let clearance: CGFloat = size.width < 800 ? 248 : 280
        let photoHeight = min(size.height, canvasHeight ?? size.height)
        let y = min(photoHeight / 2, size.height - clearance)
        if y - 20 >= coveredHeight {
            HStack {
                stepButton(-1)
                Spacer()
                stepButton(1)
            }
            .padding(.horizontal, 12)
            .position(x: size.width / 2, y: y)
            .opacity(isHovered || entryFocused || focusedStep != nil || voiceOver || switchControl ? 1 : 0)
        }
    }

    private func stepButton(_ delta: Int) -> some View {
        let id = delta < 0 ? "home-featured-previous" : "home-featured-next"
        return Button { change(by: delta) } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 18, height: 18)
        }
        .seatGlassButton()
        .buttonBorderShape(.circle)
        .tint(nil)
        .controlSize(.large)
        .focused($focusedStep, equals: delta)
        .accessibilityLabel(delta < 0 ? "上一部推荐" : "下一部推荐")
        .accessibilityIdentifier(id)
        .background(SeatSidebarGeometry(id: id))
    }

    @ViewBuilder private var carouselActions: some View {
        if items.count > 1 {
            Button("上一部推荐") { change(by: -1) }
            Button("下一部推荐") { change(by: 1) }
            if autoRotate && !reduceMotion {
                Button(position.isPaused ? "继续自动轮播" : "暂停自动轮播") { position.isPaused.toggle() }
            }
        }
    }

    private func select(_ index: Int) {
        guard isVisible, heroLink == nil, !model.isToolbarRefreshing, items.indices.contains(index) else { return }
        position.select(items[index].id, in: ids, relativeTo: motion.currentID)
        presentRequestedPosition(input: .selection)
    }

    private func change(by delta: Int) {
        guard isVisible, heroLink == nil, !model.isToolbarRefreshing else { return }
        position.advance(by: delta, in: ids, relativeTo: motion.currentID)
        presentRequestedPosition()
    }
    private func pause(at id: String) {
        if !position.isPaused || position.selectedID != id { position.select(id, in: ids) }
        settleMotion()
    }
    private func presentRequestedPosition(input: HomeCarouselMotion.Input = .step) {
        guard let id = position.selectedID else { return }
        withoutMotion {
            _ = motion.request(id: id, direction: position.direction,
                               animated: !reduceMotion && isVisible, input: input)
        }
    }
    private func settleMotion() {
        guard motion.needsSettlement(at: position.selectedID) else { return }
        withoutMotion { motion.reset(to: position.selectedID) }
    }
    private func withoutMotion(_ action: () -> Void) {
        // Reset page offsets without suppressing the ambient backdrop's own
        // color crossfade when its active artwork preference changes.
        withTransaction(Transaction(animation: nil), action)
    }
}

/// A change in page visibility only affects the active poster. Adjacent
/// posters keep their loaded artwork without reading the carousel's input,
/// hover, focus or timer state.
private struct HomeCarouselArtwork: View {
    let model: ApplicationModel
    let item: MediaItem
    let size: CGSize
    let canvasHeight: CGFloat?
    let isCurrent: Bool
    let isOutgoing: Bool
    let isOrigin: Bool
    let progress: Double
    let active: Bool
    let refreshing: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        // Keep each slide's ink and soft focus attached to that slide, even
        // while two different works are crossing the viewport.
        MediaPoster(model: model, item: item, role: .landscape, requestWidth: 1600,
                    showsPlaceholder: false, reportsHomeArtwork: true, heroCanvasHeight: canvasHeight ?? size.height,
                    allowsManualRefresh: active)
            .accessibilityHidden(true)
            .overlayPreferenceValue(HomeArtworkPreferenceKey.self, alignment: .bottomLeading) { artwork in
                let visible = reduceTransparency || contrast == .increased ? nil : artwork
                FilmLogoHost(model: model, item: item, hasBackdrop: visible?.homeAppearance.hasArtwork == true,
                             active: active && !refreshing) { logo in
                    // Retain the adjacent slide's loaded logo even if NSCache
                    // evicts it. Only visible slides need titles and gradients.
                    if isCurrent || isOutgoing {
                        let reading = visible?.reading(ink: logo?.logoInk)
                        HomeCarouselCopy(item: item, size: size, canvasHeight: canvasHeight,
                                         appearance: reading?.homeAppearance ?? .neutral, logo: logo, isCurrent: isCurrent)
                            .shelfRefreshRegionsVisible(isCurrent)
                            .preference(key: HomeShelfArtworkKey.self, value: HomeShelfArtwork(
                                outgoing: isOrigin ? reading : nil,
                                incoming: !isOrigin ? reading : nil,
                                progress: progress))
                    }
                }
            }
            .transformPreference(HomeArtworkPreferenceKey.self) { artwork in
                if !isCurrent { artwork = nil }
            }
    }
}

private struct HomeCarouselCopy: View {
    let item: MediaItem
    let size: CGSize
    let canvasHeight: CGFloat?
    let appearance: DetailArtworkAppearance
    let logo: PosterCache.Entry?
    let isCurrent: Bool

    var body: some View {
        let inset: CGFloat = size.width < 760 ? 24 : 40
        return VStack(alignment: .leading, spacing: 10) {
            FilmHeroTitle(name: item.name, width: size.width, logo: logo, isLight: appearance.isLight,
                          isDetail: false, reportsFrame: isCurrent)
                .movingTitle(for: item.id, current: isCurrent)
                .background { if isCurrent { SeatSidebarGeometry(id: "home-hero-title") } }
                .shelfRefreshRegion()
            VStack(alignment: .leading, spacing: 10) {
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
                    .background { if isCurrent { SeatSidebarGeometry(id: "home-hero-metadata") } }
                if let overview = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                    // Keep the title and metadata anchored to the same copy
                    // block when resizing or showing a notice above the page.
                    Text(overview).font(.system(size: 14)).lineSpacing(4)
                        .lineLimit(3).shelfRefreshRegion()
                }
            }
            .modifier(FilmHeroSupportingCopy(detail: false))
        }
        .foregroundStyle(appearance.isLight ? Color.black.opacity(0.93) : .white)
        .frame(maxWidth: min(680, size.width * 0.68), alignment: .leading)
        .background {
            GeometryReader { copy in
                let top = size.height - HomeHeroCarousel.copyBottomInset - copy.size.height
                HomeArtworkWash(appearance: appearance, heroSize: size, canvasHeight: canvasHeight ?? size.height)
                    .frame(width: size.width, height: size.height + HomeHeroCarousel.shelfGap)
                    .mask {
                        HomeHeroFocusMask(copyTop: top, copyRight: inset + copy.size.width,
                                          canvasHeight: canvasHeight ?? size.height)
                    }
                    .offset(x: -inset, y: -top)
            }
        }
        .padding(.horizontal, inset)
        .padding(.bottom, HomeHeroCarousel.copyBottomInset)
    }
}

/// A single adjustable control avoids adding ten keyboard stops. Every
/// marker occupies a fixed slot so moving the highlight never moves its target.
private struct HomeCarouselIndicator: View {
    let current: Int
    let count: Int
    let focused: Bool
    let onSelect: (Int) -> Void
    @State private var hovered: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    private let slot: CGFloat = 15

    var body: some View {
        let inactive = contrast == .increased ? 0.7 : 0.42
        HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(.primary.opacity(index == current || index == hovered ? 1 : inactive))
                    .frame(width: index == current ? 14 : 5, height: focused && index == current ? 8 : 5)
                    .background {
                        if focused && index == current { SeatSidebarGeometry(id: "home-featured-keyboard-position") }
                    }
                    .frame(width: slot, height: 26)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { hovered = index }
                        else if hovered == index { hovered = nil }
                    }
            }
        }
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: current)
        // Gaps belong to the nearest marker, never to the cover behind them.
        .onTapGesture { point in
            onSelect(Int(point.x / slot))
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(current + 1) }, set: { onSelect(Int($0.rounded()) - 1) }),
                   in: 1...Double(count), step: 1) { Text("精选位置") }
                .accessibilityValue("第 \(current + 1) 部，共 \(count) 部")
                .accessibilityIdentifier("home-featured-position")
        }
    }
}

/// Fade to the prepared image behind the measured text first. The rest
/// stays in focus longer so the subject keeps its original highlights.
private struct HomeHeroFocusMask: View {
    let copyTop: CGFloat
    let copyRight: CGFloat
    let canvasHeight: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let height = max(1, geometry.size.height)
            // On a tall pane the colour field takes over before the sharp
            // image ends, even when the title sits well below the photograph.
            let photoHeight = min(height - HomeHeroCarousel.shelfGap, canvasHeight + HomeHeroCarousel.copyBottomInset)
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
