import AppKit
import ImageIO
import SwiftUI
import SeatCore
import SeatPlayback

enum SeatStyle {
    static let accent = Color(red: 0.65, green: 0.87, blue: 0.78)
    static let background = Color(red: 0.065, green: 0.075, blue: 0.09)
    static let panel = Color(red: 0.105, green: 0.12, blue: 0.14)
    static let secondary = Color(red: 0.55, green: 0.60, blue: 0.66)
}

struct SeatMark: View {
    private static let artwork = loadArtwork(in: .main)

    static func loadArtwork(in bundle: Bundle) -> NSImage? {
        if let url = bundle.url(forResource: "Seat", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) { return icon }
        let thumbnail = bundle.url(forResource: "Seat_SeatApp", withExtension: "bundle")
            .flatMap(Bundle.init(url:))?
            .url(forResource: "SeatMark", withExtension: "png")
        return thumbnail.flatMap(NSImage.init(contentsOf:))
    }

    var body: some View {
        Group {
            if let artwork = Self.artwork {
                Image(nsImage: artwork).resizable().interpolation(.high)
            } else {
                Image(systemName: "ticket.fill").resizable()
            }
        }
        .scaledToFit()
        .accessibilityHidden(true)
    }
}

/// Navigation reads these measurements at the time of a keyboard or detail
/// action. Moving the divider must not rebuild the root for every card frame.
private final class BrowseNavigationGeometry {
    var contentFrame = CGRect.zero
    var sourceFrames: [String: CGRect] = [:]
    var homeBanner: CGRect?
    var hasCinematicDetail = false
    var tracksOpenDivider = false
}

/// Keep menu state current without rebuilding all browse routes on a toggle.
private struct NavigationCommandsModifier: ViewModifier {
    let actions: @MainActor (SeatNavigationActions.Target) -> SeatNavigationActions
    @State private var target = SeatNavigationActions.Target()

    func body(content: Content) -> some View {
        content.focusedSceneValue(\.seatNavigationActions, actions(target))
    }
}

/// The root's actions capture current geometry, motion preferences and focus.
/// Route events through a stable window-local target so a palette change
/// doesn't invalidate every card that reads these environment values.
struct DetailCommandsModifier: ViewModifier {
    let actions: DetailInteractionActions
    let focus: DetailFocusContext

    private final class Target {
        var actions = DetailInteractionActions()
        var focus = DetailFocusContext()
        lazy var commands = DetailInteractionActions(
            open: { [weak self] in self?.actions.open?($0, $1, $2) },
            goBack: { [weak self] in self?.actions.goBack?() },
            showSeries: { [weak self] in self?.actions.showSeries?($0, $1, $2) })
        lazy var events = DetailFocusContext(
            consume: { [weak self] in self?.focus.consume($0) ?? false },
            cancel: { [weak self] in self?.focus.cancel() })
    }

    @State private var target = Target()

    func body(content: Content) -> some View {
        target.actions = actions
        target.focus = focus
        // Cards fall back to their local action when a route isn't provided.
        var commands = target.commands
        if actions.open == nil { commands.open = nil }
        if actions.goBack == nil { commands.goBack = nil }
        if actions.showSeries == nil { commands.showSeries = nil }
        // Only the request is presentation state. A new request still has
        // to reach already-mounted and newly-visible controls.
        var context = target.events
        context.request = focus.request
        return content.environment(\.detailInteractionActions, commands)
            .environment(\.detailFocusContext, context)
    }
}

/// Retain a visited grid (and its native scroll view) for this library only.
/// Loading Home also loads the catalog, but must not instantiate its grid.
private struct RetainedLibraryGrid<Content: View>: View {
    let needed: Bool
    @ViewBuilder let content: () -> Content
    @State private var visited = false

    var body: some View {
        if needed || visited {
            content().onAppear { visited = true }
        }
    }
}

/// The pinned toolbar overlays the artwork, never the click targets below it.
private struct BrowseInteractionArea: Shape {
    func path(in rect: CGRect) -> Path {
        Path(rect.divided(atDistance: SeatSidebarMetrics.titlebarHeight, from: .minYEdge).remainder)
    }
}

private extension View {
    /// AppKit can extend a native scroll view beneath a unified title bar.
    /// Clip before reserving the toolbar so the window's ambient background
    /// stays visible there without tracking the scroll position on every frame.
    func browseViewport(_ insets: EdgeInsets) -> some View {
        clipped().contentShape(Rectangle()).padding(insets)
    }
}

// The toolbar and the shelves read the dominant slide at the crossover.
// Keep those updates local to the two consumers. Detail handoff still
// validates the exact frame at the time the user opens it.
@Observable private final class WindowInk {
    var artwork: HomeArtworkSnapshot?
    var sidebarTone: DetailArtworkTone?
    // The preference arrives after layout. Only the toolbar overlay needs
    // another pass when the detail takes over or gives back the title bar.
    var detailToolbarStyle: ArtworkToolbarStyle?
}

private struct HomeInkReader<Content: View>: View {
    let ink: WindowInk
    @ViewBuilder let content: (HomeArtworkSnapshot?) -> Content
    var body: some View { content(ink.artwork) }
}

// Track aggregate rows here, independently of the sidebar and the covered Home.
private struct ServerBrowseReader<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

// Consuming a focus request updates only the mounted field. The rest of the
// window already received the navigation event from ApplicationModel.
private struct SearchRequestReader<Content: View>: View {
    @ObservedObject var navigation: SeatNavigation
    @ViewBuilder let content: (UUID?) -> Content

    var body: some View { content(navigation.searchRequest?.id) }
}

struct SeatRootView: View {
    @ObservedObject var model: ApplicationModel
    @State private var removing: ServerConnection?
    @State private var initialLoginSource: ServerLoginSource = .emby
    @State private var revokingTrust: ServerConnection?
    @Environment(\.openSettings) private var openSettings
    @State private var filtersExpanded = false
    @State private var displayModes: [String: MediaDisplayMode] = [:]
    private func displayMode(for page: String) -> MediaDisplayMode {
        let key = BrowseDestination(rawValue: page)?.isSearch == true ? "search" : page
        return displayModes[key] ?? .posters
    }
    private var libraryMode: MediaDisplayMode { displayMode(for: "library") }
    private var browseCaption: Color {
        guard hasBrowsePoster else { return SeatStyle.secondary }
        return browseAppearance.hasArtwork ? browseAppearance.secondaryText : Color.white.opacity(0.95)
    }
    private var browseAppearance: DetailArtworkAppearance {
        guard let field = windowPalette?.sidebarField else { return .neutral }
        return DetailArtworkAppearance(colorField: field.image, isLight: field.tone == .light)
    }
    // The outgoing list remains visible under the detail during its entrance.
    // Its ink must follow its own background until the last frame.
    private var showsBrowseArtwork: Bool { model.page != "home" && hasBrowsePoster }

    @StateObject private var scrollMemory = BrowseScrollMemory()
    @State private var navigation: SeatNavigation
    @StateObject private var detailPresentation = DetailPresentation()
    @State private var heroTransition: (generation: UUID, itemID: String?)?
    @State private var windowInk = WindowInk()
    @State private var scrolledDetailID: String?
    @StateObject private var libraryKeyboard: LibraryKeyboardNavigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var toolbarFocused: Bool
    @State private var leadingHovered = false
    @State private var libraryPickerHovered = false
    @State private var trailingHovered = false
    @State private var shelfSlide = 0
    @State private var searchSlide = 0
    @FocusState private var searchFocused: Bool
    @State private var navigationGeometry = BrowseNavigationGeometry()
    @State private var rootBounds = CGRect.zero
    @State private var navigationError: String?
    private var searchPage: BrowseDestination? {
        BrowseDestination(rawValue: model.page).flatMap { $0.isSearch ? $0 : nil }
    }
    private var sidebarCollapsed: Bool { model.sidebarPreferences.sidebarCollapsed }
    private var detailContext: String {
        var parts = [model.page, model.browseLevel.category?.rawValue ?? "", libraryQueryScope]
        if searchPage != nil { parts += [model.searchSource?.rawValue ?? "", model.searchTerm] }
        return String(reflecting: parts)
    }
    private var presentationBounds: CGRect {
        let content = navigationGeometry.contentFrame
        return CGRect(x: content.minX, y: rootBounds.minY, width: content.width, height: rootBounds.height)
    }
    private var navigationAllowed: Bool {
        !model.showLogin && model.recoveryPrompt == nil && !model.launchingPlayback
    }
    private var browseScope: String { "\(model.connection?.id.uuidString ?? "")|\(model.libraryDisplayID)" }
    private var homeAtmosphereIsVisible: Bool {
        model.page == "home" && model.detail == nil && model.applicationPreferences.showHomeRecommendations
            && !model.homeRecommendations.isEmpty
    }
    private var windowPalette: WindowArtworkPalette? {
        !reduceTransparency && contrast != .increased ? model.visibleWindowPalette : nil
    }
    private var followsHomeArtwork: Bool {
        homeAtmosphereIsVisible && !model.isToolbarRefreshing && !reduceMotion &&
            !reduceTransparency && contrast != .increased && model.canBrowseCurrentMedia
    }
    private var sidebarTone: DetailArtworkTone {
        if followsHomeArtwork, let tone = windowInk.sidebarTone { return tone }
        let field = windowPalette?.sidebarField
        if !reduceMotion, field != nil, let movingSidebarTone = windowInk.sidebarTone { return movingSidebarTone }
        return field?.sidebarTone ?? .neutral
    }

    @ViewBuilder
    private func sidebarWash(_ artwork: HomeShelfArtwork, palette: WindowArtworkPalette?,
                             viewport: HomeSidebarViewport) -> some View {
        // Keep this blend mounted when a recommendation becomes a detail.
        // Only a visible carousel may preview an uncommitted selection.
        let retained = palette?.sidebarField
        let followsSlide = followsHomeArtwork && artwork.sidebarVisible
        if !reduceMotion && (palette != nil || followsSlide) {
            let travel: SeatMotion.Travel = followsSlide && artwork.movesSidebar ? artwork.sidebarTravel : .automatic
            let departing = artwork.returning ? artwork.incoming : artwork.outgoing
            let request = HomeSidebarRequest(retained: retained,
                incoming: followsSlide ? validHomeArtwork(artwork.returning ? artwork.outgoing : artwork.incoming)?.sidebarField : nil,
                moving: followsSlide && artwork.movesSidebar, selectionID: followsSlide ? artwork.sidebarSelection : nil,
                detailBackground: palette?.source == .detail && retained == nil ? palette?.field : nil,
                travel: travel, departing: travel == .redirect ? validHomeArtwork(departing)?.sidebarField : nil)
            HomeSidebarWash(request: request, viewport: viewport, inkChanged: { windowInk.sidebarTone = $0 })
                .id(HomeArtworkScope(model: model)).id(model.windowArtworkRevision)
                .transition(.identity)
        } else if let retained {
            HomeSidebarBlend(dissolve: HomeSidebarDissolve(retained: retained),
                             viewport: viewport, progress: 0, inkChanged: { _ in })
        }
    }

    private var hasBrowsePoster: Bool { windowPalette != nil }
    private var homeHasLibrarySection: Bool {
        !model.homeDisplayLibraries.isEmpty || (model.libraryListPending && model.connection?.libraryIDs.isEmpty == false)
    }
    private var homeHasHero: Bool {
        model.applicationPreferences.showHomeRecommendations &&
            (!model.homeRecommendations.isEmpty || (model.homeSnapshot == nil && homeHasLibrarySection && model.catalogContentPending && model.canBrowseCurrentMedia))
    }
    private var libraryScrollScope: String { libraryMode.rawValue + "|" + libraryQueryScope }
    private var libraryQueryScope: String {
        String(reflecting: [browseScope, model.query, model.filterYear.map(String.init) ?? "", model.filterGenre ?? "",
                           String(describing: model.watchFilter), String(model.favoritesOnly), String(describing: model.libraryGridSort)])
    }
    private var libraryKeyboardScope: String {
        // The remembered Home library can change as Views arrives even when
        // the visible grid has stayed on the same library throughout.
        let account = model.connection
        return String(reflecting: [account?.serverID, account?.userID, account?.baseURL.absoluteString,
                                   model.posterRevision.uuidString, libraryScrollScope])
    }
    private var libraryIDs: [String] { model.libraryGridItems.map(\.id) }
    private struct LibraryKeyboardState: Equatable {
        let scope: String
        let revision: UInt
        let isLoading: Bool
    }
    private var libraryKeyboardState: LibraryKeyboardState {
        // Only a selection can outlive a temporarily empty grid. A background
        // Home recheck mustn't subscribe the whole window to both load phases.
        .init(scope: libraryKeyboardScope, revision: model.libraryGridRevision,
              isLoading: libraryKeyboard.selectedID != nil && (model.catalogLoading || model.loading))
    }

    @MainActor init(model: ApplicationModel, scrollMemory: BrowseScrollMemory? = nil,
                    navigation: SeatNavigation? = nil, detailPresentation: DetailPresentation? = nil,
                    libraryKeyboard: LibraryKeyboardNavigation? = nil) {
        self.model = model
        _scrollMemory = StateObject(wrappedValue: scrollMemory ?? BrowseScrollMemory())
        _navigation = State(initialValue: navigation ?? SeatNavigation())
        _detailPresentation = StateObject(wrappedValue: detailPresentation ?? DetailPresentation())
        _libraryKeyboard = StateObject(wrappedValue: libraryKeyboard ?? LibraryKeyboardNavigation())
    }

    /// Only explicit drill-down and return commands move the content.
    /// Data refresh, permission changes and switching peer tabs never slide.
    private var browseDepth: Int {
        if searchPage != nil { return 2 }
        return model.browseLevel == .root ? 0 : 1
    }

    private func navigateBetweenLevels(_ action: () -> Void) {
        let previous = browseDepth
        action()
        let current = browseDepth
        guard !reduceMotion, previous != current else { return }
        if max(previous, current) == 2 { searchSlide &+= 1 }
        else { shelfSlide &+= 1 }
    }

    private func openShelf(_ destination: BrowseDestination, libraryID: String? = nil) {
        navigateBetweenLevels {
            if destination == .libraryRecent { model.openLibraryRecent() }
            else { model.navigate(to: destination.rawValue, libraryID: libraryID, level: .shelf) }
        }
    }

    private func cancelSearch() {
        navigation.invalidate()
        navigateBetweenLevels { model.cancelSearch() }
    }

    @ViewBuilder private var panelBackground: some View {
        if hasBrowsePoster {
            BrowseReadingSurface(appearance: browseAppearance)
                .background { HomeAtmosphereBackground(blurredBackground: windowPalette?.field) }
        } else {
            SeatStyle.background
        }
    }

    private func browseSurfaces(connection: ServerConnection, keepHomeOpaque: Bool, link: FilmHeroLink?) -> some View {
        let secondary = model.browseLevel != .root
        let libraryShelf = secondary && (model.page == "library" || model.searchSource == .library)
        let animation: Animation? = reduceMotion ? nil : .timingCurve(0.24, 0.75, 0.18, 1, duration: 0.28)
        // Search slides independently over its source. Keep the original grid
        // and its scroll view in place only while reading that same feed.
        let coveredList = model.coveredSearchList
        let coversList = coveredList != nil && model.detail == nil
        // An entering or leaving detail is the only animated layer. Keep its
        // source visible underneath until the transition has actually ended.
        let coveringDetail = detailPresentation.keepsBrowseSourceVisible && !detailPresentation.motion.stationary
        let searchCoversHome = searchPage != nil && model.searchSource == nil && model.detail == nil
        let retained = model.retainedFavorites
        let list: BrowseDestination? = retained != nil ? .favorites : coveredList ?? BrowseDestination(rawValue: model.page)
        return ZStack {
            ZStack {
                HomeInkReader(ink: windowInk) { artwork in homeContent(artwork) }
                    .browseViewport(pageInsets(immersive: homeHasHero))
                    .background {
                        if !homeHasHero && hasBrowsePoster { homeReadingGradient }
                    }
                    .id(connection.id)
                    .environment(\.filmHeroLink, link)
                    // Home derives its ink from the selected recommendation.
                    // Changing the list appearance must not restyle a hidden carousel.
                    .environment(\.colorScheme, .dark)
                    .tint(SeatStyle.accent)
                    .browseVisibility(model.page == "home" && model.detail == nil,
                                      keepOpaque: keepHomeOpaque || searchCoversHome || (coveringDetail && model.page == "home"))
                RetainedLibraryGrid(needed: model.page == "library" || model.searchSource == .library) {
                    libraryContent
                        .browseViewport(pageInsets())
                        .background { if libraryShelf { panelBackground } }
                        // The library reads against its own palette even while
                        // hidden. Toggling Home mustn't restyle its entire grid.
                        .environment(\.colorScheme, hasBrowsePoster && browseAppearance.isLight ? .light : .dark)
                        .tint(hasBrowsePoster ? browseAppearance.accentText : SeatStyle.accent)
                        .browseVisibility(model.page == "library" && model.detail == nil,
                                          keepOpaque: (coversList && model.searchSource == .library) || (coveringDetail && model.page == "library"))
                }
                .shelfRefreshPage()
                .geometryGroup()
                .id(browseScope + (libraryShelf ? "|shelf" : ""))
                .transition(libraryShelf ? .move(edge: .trailing) : .opacity)
                .zIndex(libraryShelf ? 1 : 0)
                if let list, !list.isSearch && (list.isServerBrowse || list == .libraryRecent) {
                    ServerBrowseReader { serverBrowseContent(list, retained: retained) }
                        .browseViewport(pageInsets())
                        .background { if secondary { panelBackground } }
                        .environment(\.colorScheme, hasBrowsePoster && browseAppearance.isLight ? .light : .dark)
                        .tint(hasBrowsePoster ? browseAppearance.accentText : SeatStyle.accent)
                        .browseVisibility(retained == nil && model.detail == nil && searchPage == nil,
                                          keepOpaque: retained == nil && (coversList || (coveringDetail && searchPage == nil)))
                        .shelfRefreshPage()
                        .geometryGroup()
                        .id("\(connection.id)|\(list.rawValue)|\(model.browseLevel.category?.rawValue ?? "")")
                        .transition(secondary ? .move(edge: .trailing) : .opacity)
                        .zIndex(retained != nil ? -1 : secondary ? 1 : 0)
                }
            }
            .animation(animation, value: shelfSlide)
            ZStack {
                if let searchPage {
                    searchContent(searchPage)
                        .browseViewport(pageInsets())
                        .background { panelBackground }
                        .browseVisibility(model.detail == nil, keepOpaque: coveringDetail)
                        .shelfRefreshPage()
                        .geometryGroup()
                        .id("\(connection.id)|\(searchPage.rawValue)")
                        // The first commit precedes activation of the native
                        // input method. Put the scope and suggestions in that
                        // frame, with just one content inset left to travel.
                        .transition(.asymmetric(insertion: .offset(x: 24, y: 0), removal: .move(edge: .trailing)))
                }
            }
            .animation(animation, value: searchSlide)
            .zIndex(2)
        }
    }

    private var rootLayout: some View {
        let preview = detailHeroPreview
        let returningToHero = model.page == "home" && model.detail == nil && detailPresentation.motion.stationary
        let link = movingHero(preview: preview)
        let keepHomeOpaque = detailPresentation.keepsBrowseSourceVisible && (preview != nil || returningToHero)
        return GeometryReader { geometry in
        // AppKit can resolve its own appearance inside split items. Pass the
        // window's accessibility settings to both panes before that boundary.
        SeatSidebarSplit(model: model, availableWidth: geometry.size.width, reduceMotion: reduceMotion,
            appearance: { .init(reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased,
                                reduceMotion: reduceMotion, tone: sidebarTone) },
            onError: { navigationError = $0 }) {
            VStack(spacing: 0) {
                if let error = model.presentedError { errorBanner(error).padding(.top, SeatSidebarMetrics.titlebarHeight) }
                ZStack {
                    // Keep the browse surfaces mounted while a detail is open. Their scroll
                    // views, focus and local presentation state belong to the browse route.
                    if let connection = model.connection {
                        browseSurfaces(connection: connection, keepHomeOpaque: keepHomeOpaque, link: link)
                    } else {
                        welcome.padding(pageInsets()).browseVisibility(model.page != "servers")
                    }
                    if model.page == "servers" { servers.browseViewport(pageInsets()) }
                    // Keep the environment outside the conditional so a
                    // departing detail receives the reverse handoff.
                    ZStack {
                        if model.page != "servers", let item = model.detail {
                            DetailArtworkHost(model: model, item: item, preview: preview, policyOverride: HomeAtmospherePolicy(
                                reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased,
                                reduceMotion: reduceMotion)) { loaded in
                                let artwork = loaded.reading(on: browseAppearance)
                                let titleOverPicture = scrolledDetailID != item.id && !model.seriesPresentation.showsAll
                                MediaDetailView(model: model, item: item, artwork: artwork, scrollMemory: scrollMemory,
                                                presentationScope: HomeArtworkScope(model: model))
                                    .environment(\.detailArtworkAppearance, artwork.appearance)
                                    .environment(\.colorScheme, artwork.appearance.isLight ? .light : .dark)
                                    .tint(artwork.appearance.accentText)
                                    .background {
                                        if loaded.appearance.hasArtwork || windowPalette == nil {
                                            artwork.background
                                        } else {
                                            // Don't let the retained list bleed through a
                                            // pending detail that has no artwork of its own.
                                            panelBackground
                                        }
                                    }
                                    .preference(key: DetailToolbarStyleKey.self, value: model.detail?.id == item.id
                                        ? artwork.toolbarStyle(itemID: item.id, overPicture: titleOverPicture) : nil)
                            }
                                .shelfRefreshPage()
                                .geometryGroup()
                                .id(String(reflecting: HomeArtworkScope(model: model)) + "|" + item.id)
                                .transition(detailPresentation.motion.transition)
                        }
                    }
                    .environment(\.filmHeroLink, link)
                    .zIndex(2)
                }
                .overlayPreferenceValue(FilmHeroBounds.self) { bounds in
                    FilmHeroOverlay(bounds: bounds, link: link)
                        .id(bounds.home?.itemID).id(HomeArtworkScope(model: model)).id(model.windowArtworkRevision)
                }
                .clipped()
                .background {
                    // Keep the whole reading surface in place while detail art is pending.
                    // A successful detail covers it with its own background.
                    if (model.page != "home" || model.detail != nil) && hasBrowsePoster {
                        BrowseReadingSurface(appearance: browseAppearance)
                    }
                }
                .environment(\.colorScheme, showsBrowseArtwork && browseAppearance.isLight ? .light : .dark)
                .tint(showsBrowseArtwork ? browseAppearance.accentText : SeatStyle.accent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A carousel handoff updates the palette. Only the active
            // refresh cover needs to know if it can reveal that background.
            .modifier(ToolbarRefreshCover(model: model, usesWindowPalette: model.isToolbarRefreshing && windowPalette != nil))
            .contentShape(.interaction, BrowseInteractionArea())
            .background(BrowseNavigationFrame(id: "content"))
        }
        .overlayPreferenceValue(SidebarEdgeAnchor.self) { sidebar in
            GeometryReader { window in
                let paneWidth = sidebar.map { max(0, window[$0].minX) } ?? 0
                ZStack(alignment: .topLeading) {
                    Color.clear.frame(width: paneWidth, height: window.size.height)
                        .background(SeatSidebarGeometry(id: "sidebar-pane"))
                        .allowsHitTesting(false).accessibilityHidden(true)
                    toolbar(paneWidth: paneWidth, windowSize: window.size, style: currentToolbarStyle(preview: preview))
                        // The title and Back replace the home menus in the same
                        // space. Only the underlying content should dissolve.
                        .transaction(value: model.detail?.id) { transaction in
                            transaction.animation = nil
                            transaction.disablesAnimations = true
                        }
                }
            }
        }
        .background { Color.clear.preference(key: NavigationLayoutKey.self, value: geometry.frame(in: .global)) }
        }
    }

    private func pageInsets(immersive: Bool = false) -> EdgeInsets {
        EdgeInsets(top: immersive || model.presentedError != nil ? 0 : SeatSidebarMetrics.titlebarHeight,
                   leading: 0, bottom: immersive ? 0 : 12, trailing: immersive ? 0 : 12)
    }

    private var navigationContent: some View {
        rootLayout
        .ignoresSafeArea(.container, edges: .top)
        .onPreferenceChange(NavigationLayoutKey.self) { rootBounds = $0 }
        .onPreferenceChange(BrowseNavigationFrameKey.self) { frames in
            navigationGeometry.homeBanner = frames["home-hero-image"]
            navigationGeometry.hasCinematicDetail = frames["detail-hero-info"] != nil
            guard let frame = frames["content"], frame != navigationGeometry.contentFrame else { return }
            let previous = presentationBounds
            navigationGeometry.contentFrame = frame
            if presentationBounds != previous { synchronizeDetail() }
        }
        .resolveDetailSourceFrames()
        .onPreferenceChange(DetailSourceFrameKey.self) { navigationGeometry.sourceFrames = $0 }
        .onPreferenceChange(DetailToolbarStyleKey.self) { windowInk.detailToolbarStyle = $0 }
        .onPreferenceChange(ScrolledDetailKey.self) { scrolledDetailID = $0 }
        .onPreferenceChange(DetailWindowPaletteKey.self) { palette in
            if let palette { model.acceptWindowPalette(palette) }
        }
        .modifier(DetailCommandsModifier(
            actions: DetailInteractionActions(open: openDetail, goBack: goBack, showSeries: showSeries),
            focus: DetailFocusContext(request: detailPresentation.returnFocusRequest,
                consume: { sourceID in
                    detailPresentation.consumeReturnFocus(sourceID: sourceID, scope: HomeArtworkScope(model: model),
                        context: detailContext, detailID: model.detail?.id, isVisible: navigationAllowed,
                        frame: navigationGeometry.sourceFrames[sourceID], viewport: presentationBounds)
                }, cancel: { detailPresentation.cancelReturnFocus() })))
        .modifier(NavigationCommandsModifier(actions: navigationActions))
        .onChange(of: HomeArtworkScope(model: model)) { _, _ in navigation.invalidateIfObsolete(model: model); synchronizeDetail() }
        .onChange(of: libraryKeyboardState) { _, state in
            let hasSelection = libraryKeyboard.selectedID != nil && libraryKeyboard.currentScope == state.scope
            libraryKeyboard.reconcile(ids: hasSelection ? libraryIDs : [], scope: state.scope, isLoading: state.isLoading)
        }
        .onChange(of: detailContext) { _, _ in
            if model.page != "library" && searchPage == nil { navigation.invalidate(); searchFocused = false; libraryKeyboard.invalidatePendingFocus() }
            synchronizeDetail()
        }
        .onChange(of: model.detail?.id) { _, value in
            if value != nil { libraryKeyboard.invalidatePendingFocus() }
            synchronizeDetail()
        }
        .onChange(of: rootBounds) { _, _ in synchronizeDetail() }
        .onChange(of: reduceMotion) { _, _ in synchronizeDetail() }
        .onChange(of: navigationAllowed) { _, allowed in
            if !allowed { navigation.invalidate(); detailPresentation.cancelReturnFocus(); searchFocused = false; libraryKeyboard.invalidatePendingFocus() }
        }
        .transaction { transaction in
            if reduceMotion {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .task(id: detailPresentation.generation) {
            let token = detailPresentation.generation
            // Actual banner navigation finishes with the animation, including
            // the return trip. Other transitions keep their own timer.
            guard token != heroTransition?.generation else { return }
            let duration = detailPresentation.motion.duration
            if duration > 0 { try? await Task.sleep(for: .seconds(duration)) }
            guard !Task.isCancelled else { return }
            detailPresentation.finish(generation: token)
        }
        .onChange(of: model.preferencesError) { _, error in
            if error == nil { navigationError = nil }
        }
        .overlay(alignment: .bottom) {
            if let navigationError, navigationError == model.preferencesError {
                HStack {
                    Label(navigationError, systemImage: "exclamationmark.circle").textSelection(.enabled)
                    Button("关闭") { self.navigationError = nil }.buttonStyle(.plain)
                }.font(.callout).padding(14).seatSurface(role: .popover)
                    .padding(20).accessibilityIdentifier("navigation-error")
                    .background(SeatSidebarGeometry(id: "navigation-error"))
            }
        }
    }

    var body: some View {
        navigationContent
        .transformPreference(HomeArtworkPreferenceKey.self) { artwork in
            if !homeAtmosphereIsVisible || model.isToolbarRefreshing || reduceTransparency || contrast == .increased {
                artwork = nil
            }
        }
        .onPreferenceChange(HomeArtworkPreferenceKey.self) { artwork in
            if let artwork = validHomeArtwork(artwork) { model.acceptHomeWindowPalette(artwork) }
        }
        .backgroundPreferenceValue(HomeShelfArtworkKey.self) { artwork in
            let palette = windowPalette
            ZStack {
                HomeAtmosphereBackground(blurredBackground: palette?.field)
                // The native split item can start below the title bar. Use
                // only its divider position and paint in window coordinates,
                // under the traffic lights as well as the navigation rows.
                // A missing first poster has no palette. Mount the neutral
                // surface at the first slide, not on an ordinary initial load.
                let firstSlide = artwork.sidebarVisible && artwork.sidebarSelection != nil &&
                    followsHomeArtwork && HomeArtworkScope(model: model) != nil
                if palette != nil || firstSlide, let anchor = artwork.contentBounds {
                    GeometryReader { window in
                        let width = min(window.size.width, max(0, window[anchor].minX))
                        if width > 0 {
                            let viewport = HomeSidebarViewport(windowSize: window.size, width: width)
                            sidebarWash(artwork, palette: palette, viewport: viewport)
                        }
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
                if model.page == "home" && model.detail == nil && model.connection != nil &&
                    !homeHasHero && !hasBrowsePoster && !reduceTransparency && contrast != .increased {
                    LinearGradient(colors: [Color(red: 0.15, green: 0.21, blue: 0.27),
                                            Color(red: 0.10, green: 0.125, blue: 0.16),
                                            Color(red: 0.09, green: 0.10, blue: 0.12)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }.ignoresSafeArea(.container, edges: .top)
        }
        .sheet(isPresented: $model.showLogin, onDismiss: {
            model.reauthenticate = nil
            initialLoginSource = .emby
        }) {
            #if SEAT_OFFLINE_DEMO
            VStack(spacing: 16) {
                Text("离线演示仅使用示例片库").font(.headline)
                Button("关闭") { model.showLogin = false }.keyboardShortcut(.defaultAction)
            }.padding(32)
            #else
            ServerLoginView(model: model, existing: model.reauthenticate, initialSource: initialLoginSource)
            #endif
        }
        .confirmationDialog("解除此服务器连接？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("解除连接", role: .destructive) {
                if let id = removing?.id { Task { await model.removeConnection(id) } }
                removing = nil
            }
            Button("取消", role: .cancel) { removing = nil }
        } message: {
            Text("将移除此 Mac 上的登录信息和本机续播记录，服务器上的媒体与观看记录会保留。")
        }
        .confirmationDialog("撤销对此证书的信任？", isPresented: Binding(get: { revokingTrust != nil }, set: { if !$0 { revokingTrust = nil } }), titleVisibility: .visible) {
            Button("撤销信任", role: .destructive) {
                if let id = revokingTrust?.id { Task { await model.revokeCertificateTrust(id) } }
                revokingTrust = nil
            }
            Button("取消", role: .cancel) { revokingTrust = nil }
        } message: {
            Text("将停止此服务器的播放并移除此 Mac 上的证书例外。再次连接时会重新验证证书，服务器上的媒体和观看记录会保留。")
        }
        .alert("选择续播位置", isPresented: Binding(get: { model.recoveryPrompt != nil }, set: { if !$0 { model.recoveryPrompt = nil } })) {
            Button("使用本机进度") { model.chooseRecovery(local: true) }
            Button("使用服务器进度") { model.chooseRecovery(local: false) }
            Button("取消", role: .cancel) { model.recoveryPrompt = nil }
        } message: {
            if let prompt = model.recoveryPrompt {
                Text("上次播放的同步未确认。本机：\(durationText(Double(prompt.localTicks) / 10_000_000))，服务器：\(durationText(Double(prompt.remoteTicks) / 10_000_000))。")
            }
        }
    }

    private func navigationActions(_ target: SeatNavigationActions.Target) -> SeatNavigationActions {
        // Keep the latest geometry, selection and motion policy even if the
        // menu items themselves haven't changed.
        target.refresh = model.refreshFromToolbar
        target.search = requestSearch
        target.goBack = goBack
        target.goForward = goForward
        target.toggleSidebar = toggleSidebar
        let compact = rootBounds.width > 0 && rootBounds.width < SidebarLayout.rightContentMin + SidebarLayout.minWidth
        return .init(canRefresh: navigationAllowed && !refreshDisabled,
              canSearch: navigation.canSearch(model: model), canGoBack: navigationAllowed && model.canNavigateBack,
              canGoForward: navigationAllowed && model.canNavigateForward,
              canToggleSidebar: navigationAllowed && !compact, sidebarVisible: !sidebarCollapsed && !compact,
              target: target)
    }

    private func requestSearch() {
        detailPresentation.cancelReturnFocus()
        libraryKeyboard.invalidatePendingFocus()
        navigateBetweenLevels { _ = navigation.requestSearch(model: model) }
    }

    private func moveLibrarySelection(_ delta: Int) {
        guard navigationAllowed, model.page == "library", model.detail == nil, !model.libraryGridItems.isEmpty else { return }
        searchFocused = false
        detailPresentation.cancelReturnFocus()
        libraryKeyboard.move(delta: delta, ids: libraryIDs, scope: libraryKeyboardScope)
    }

    private func moveLibrarySelection(_ direction: MoveCommandDirection) {
        let columns = libraryMode.columnCount(width: navigationGeometry.contentFrame.width - 12 - 48,
                                               minimum: model.applicationPreferences.posterSize.gridMinimum)
        switch direction {
        case .left: moveLibrarySelection(-1)
        case .right: moveLibrarySelection(1)
        case .up: moveLibrarySelection(-columns)
        case .down: moveLibrarySelection(columns)
        default: break
        }
    }

    private func toggleSidebar() {
        guard navigationAllowed else { return }
        detailPresentation.cancelReturnFocus()
        var preferences = model.applicationPreferences
        preferences.sidebarCollapsed.toggle()
        if !model.updateApplicationPreferences(preferences) { navigationError = model.preferencesError }
    }

    private func synchronizeDetail() {
        detailPresentation.synchronize(scope: HomeArtworkScope(model: model), context: detailContext,
            detailID: model.detail?.id, bounds: presentationBounds, reduceMotion: reduceMotion)
    }

    private func openDetail(_ item: MediaItem, sourceID: String, keyboardOrigin: Bool) {
        navigation.invalidate(); searchFocused = false
        detailPresentation.prepareOpen(itemID: item.id, from: model.detail?.id, sourceID: sourceID,
            scope: HomeArtworkScope(model: model), context: detailContext, sourceFrame: navigationGeometry.sourceFrames[sourceID],
            bounds: presentationBounds, reduceMotion: reduceMotion, restoreFocus: keyboardOrigin) { token, motion, publish in
            let fromHero = detailPresentation.openedFromHero
            if fromHero, model.detail == nil, let connection = model.connection {
                scrollMemory.beginRecommendation(connection, itemID: item.id)
            }
            let fromRecent = !fromHero && sourceID == DetailSourceKey(kind: "home-recent", itemID: item.id).id
            animateDetail(token: token, motion: motion, itemID: item.id, publish: publish) {
                model.showDetail(item, fromHero: fromHero, fromHomeRecent: fromRecent)
            }
        }
    }

    private func goBack() {
        guard navigationAllowed, model.canNavigateBack else { return }
        navigation.invalidate()
        guard let currentID = model.detail?.id else {
            navigateBetweenLevels { model.navigateBack() }
            return
        }
        detailPresentation.prepareBack(from: currentID, to: model.backNavigationDetailID,
            scope: HomeArtworkScope(model: model), context: detailContext, sourceFrames: navigationGeometry.sourceFrames,
            bounds: presentationBounds, reduceMotion: reduceMotion,
            returningToRecommendation: model.backReturnsToHomeRecommendation) { token, motion, publish in
            let originID = motion.stationary && scrolledDetailID == nil && navigationGeometry.hasCinematicDetail
                ? detailHeroPreview?.itemID : nil
            animateDetail(token: token, motion: motion, itemID: originID, publish: publish) { model.navigateBack() }
        }
    }

    // The outgoing and incoming surfaces must share a visible, unscrolled
    // picture. A stale account, reused ID or different crop cannot take part.
    private func movingHero(preview: HomeArtworkSnapshot?) -> FilmHeroLink? {
        guard let transition = heroTransition, let id = transition.itemID,
              detailPresentation.isTransitioning, transition.generation == detailPresentation.generation,
              !reduceMotion, model.page == "home", scrolledDetailID == nil,
              (model.detail != nil ? preview : validHomeArtwork(windowInk.artwork))?.itemID == id else { return nil }
        return FilmHeroLink(itemID: id, displayingDetail: model.detail != nil)
    }

    private func animateDetail(token: UUID, motion: DetailTransitionMotion, itemID: String?,
                               publish: () -> Void, change: () -> Void) {
        guard motion.stationary else {
            publish()
            withAnimation(motion.animation) { change() }
            return
        }
        let atTop = navigationGeometry.homeBanner.map { abs($0.minY - presentationBounds.minY) < 1 } ?? false
        // Layout can delay the first frame. Keep the underlying picture
        // opaque until the last rendered frame, not just the nominal duration.
        withAnimation(motion.animation, completionCriteria: .removed) {
            publish()
            heroTransition = (token, atTop ? itemID : nil)
            change()
        } completion: {
            guard heroTransition?.generation == token else { return }
            heroTransition = nil
            detailPresentation.finish(generation: token)
        }
    }

    private func goForward() {
        guard navigationAllowed, model.canNavigateForward else { return }
        navigation.invalidate()
        detailPresentation.cancelReturnFocus()
        navigateBetweenLevels { model.navigateForward() }
    }

    private func showSeries(_ episode: MediaItem, sourceID: String, keyboardOrigin: Bool) {
        guard let seriesID = episode.seriesID else { model.showSeries(for: episode); return }
        if let currentID = model.detail?.id, model.hasDetailHistory(itemID: seriesID) {
            detailPresentation.prepareBack(from: currentID, to: seriesID, scope: HomeArtworkScope(model: model),
                context: detailContext, sourceFrames: navigationGeometry.sourceFrames, bounds: presentationBounds, reduceMotion: reduceMotion)
            withAnimation(detailPresentation.motion.animation) { model.showSeries(for: episode) }
        } else {
            // Resolve the parent first. A failed or cancelled lookup must not
            // replace the current episode's committed return provenance.
            model.showSeries(for: episode) { series in
                openDetail(series, sourceID: sourceID, keyboardOrigin: keyboardOrigin)
            }
        }
    }

    private var showsHomeLibraryPicker: Bool { model.connection != nil && model.detail == nil && model.page == "home" }
    private var showsSearchToolbar: Bool { searchPage != nil && model.detail == nil }
    // The controls overlay the current picture. Their ink must match it
    // even while the sidebar is still dissolving to the same palette.
    private func currentToolbarStyle(preview: HomeArtworkSnapshot?) -> ArtworkToolbarStyle? {
        if let detail = model.detail {
            if let style = windowInk.detailToolbarStyle, style.itemID == detail.id { return style }
            // A preference from the newly mounted detail arrives one layout
            // later. Its first toolbar should already match the visible hero.
            if let preview { return ArtworkToolbarStyle(itemID: detail.id, appearance: preview.homeAppearance.toolbarAppearance) }
            if browseAppearance.hasArtwork {
                return ArtworkToolbarStyle(itemID: detail.id, appearance: browseAppearance)
            }
            return nil
        }
        guard homeAtmosphereIsVisible, let artwork = validHomeArtwork(windowInk.artwork) else { return nil }
        return ArtworkToolbarStyle(itemID: artwork.itemID, appearance: artwork.homeAppearance.toolbarAppearance)
    }

    private var toolbarTitle: String {
        if let item = model.detail {
            if model.seriesPresentation.showsAll {
                return EpisodeDisplay.allEpisodesTitle(series: item.name, seasons: model.seasons,
                                                       selectedSeasonID: model.selectedSeasonID,
                                                       hasSeasonPicker: model.hasSeasonPicker)
            }
            return item.name
        }
        guard let route = BrowseDestination(rawValue: model.page) else { return "" }
        if route == .favorites, let category = model.browseLevel.category { return "收藏的" + category.title }
        if route.isLibraryList, let library = model.libraryDisplayLibraries.first(where: { $0.id == model.libraryDisplayID }) {
            let title = model.libraryTitle(library)
            return route == .libraryRecent ? "最近添加 · \(title)" : "片库 · \(title)"
        }
        return route.title
    }

    private func toolbar(paneWidth: CGFloat, windowSize: CGSize, style: ArtworkToolbarStyle?) -> some View {
        let windowWidth = windowSize.width
        let leadingInset: CGFloat = 94
        let expandedWidth = SidebarLayout.effectiveWidth(preferredWidth: model.sidebarPreferences.sidebarWidth,
                                                        availableWidth: windowWidth)
        let leading = SidebarToolbarLeadingLayout(paneWidth: paneWidth, expandedPaneWidth: expandedWidth,
                                                 leadingInset: leadingInset, collapsed: sidebarCollapsed,
                                                 trackingOpenDivider: navigationGeometry.tracksOpenDivider)
        let lightArtwork = style?.isLight ?? (showsBrowseArtwork && browseAppearance.isLight)
        let showsTabs = model.connection?.kind.supportsFavorites == true && model.detail == nil
            && model.browseLevel == .root && (model.page == "home" || model.page == "favorites")
        let tabStart = (windowWidth + paneWidth - BrowseToolbarTabs.width) / 2
        let toggleOverArtwork = paneWidth < leadingInset + 18
        let separateSource = windowWidth >= (showsTabs || showsSearchToolbar ? 900 : 720)
        // When collapsed, the two menus share the space up to the centered tabs.
        // The library remains the first control next to the sidebar button.
        let maxMenus = (windowWidth - BrowseToolbarTabs.width) / 2 - leadingInset - 36 - 20 - 78 - 12
        let sourceLimit = showsHomeLibraryPicker && showsTabs ? min(200, max(78, maxMenus / 2))
            : min(200, max(84, windowWidth / 2 - leadingInset - 220))
        let foldedLimit = min(240, max(36, maxMenus - (separateSource ? sourceLimit : -8)))
        let openLimit = max(36, min(176, paneWidth - leadingInset - 36 - 20))
        let libraryLimit = openLimit + (foldedLimit - openLimit) * leading.sourceReveal
        let search = SearchToolbarLayout(window: windowWidth, pane: paneWidth,
            foldedLeading: leadingInset + 36 + 10 + (separateSource ? sourceLimit + 8 : 0) + 70,
            reveal: leading.sourceReveal, scopes: searchScopes.count)
        let centerStart = showsSearchToolbar ? search.scopeStart : tabStart
        // Use the baseline appearance over scrolled material and while the
        // title halo spans a transition between two different pictures.
        let onMaterial = model.detail != nil && scrolledDetailID == model.detail?.id
        let band = onMaterial || style?.titleBand == .full ? nil : style?.titleBand
        let controls = ToolbarControlAppearance(band: band,
            viewport: CGSize(width: windowWidth - paneWidth, height: windowSize.height), paneWidth: paneWidth)
        let fallback: ColorScheme = lightArtwork ? .light : .dark
        // The menus determine their own intrinsic width. Bound the whole group
        // so reading the artwork does not require a second layout pass.
        let librarySpace: CGFloat = showsHomeLibraryPicker ? libraryLimit + 10 : 0
        let serverSpace: CGFloat = model.connection != nil && separateSource ? sourceLimit + 8 : 0
        let leadingSpan = CGRect(x: leadingInset, y: 0, width: 36 + librarySpace + 10 + serverSpace + 70, height: 36)
        let leadingScheme = controls.scheme(in: leadingSpan, fallback: fallback)
        let trailingSpan = CGRect(x: windowWidth - 12 - 80, y: 0, width: 80, height: 36)
        let trailingScheme = controls.scheme(in: trailingSpan, fallback: fallback)
        return HStack(spacing: 12) {
            HStack(spacing: 12) {
                leading {
                    HStack(spacing: 10) {
                        SeatSidebarToggle(collapsed: sidebarCollapsed || expandedWidth == 0, toggle: toggleSidebar)
                            .disabled(expandedWidth == 0)
                            .focused($toolbarFocused)
                        if showsHomeLibraryPicker {
                            HomeToolbarLibraryPicker(model: model, maxWidth: libraryLimit) { id in
                                openShelf(.library, libraryID: id)
                            }
                                .onHover { libraryPickerHovered = $0 }
                                .onDisappear { libraryPickerHovered = false }
                                .focused($toolbarFocused)
                                .background(SeatSidebarGeometry(id: "toolbar-library"))
                        }
                    }
                    .environment(\.colorScheme, toggleOverArtwork ? leadingScheme : (sidebarTone == .light ? .light : .dark))
                    // A fully open sidebar already owns these destinations.
                    // Mount the menus as soon as the divider starts closing.
                    if leading.sourceReveal > 0 || sidebarCollapsed {
                        HStack(spacing: 8) {
                            if model.connection != nil, separateSource {
                                ToolbarSourcePicker(model: model, maxWidth: sourceLimit)
                                    .focused($toolbarFocused)
                                    .background {
                                        if leading.sourceIsAvailable { SeatSidebarGeometry(id: "toolbar-source") }
                                    }
                            }
                            ToolbarGoMenu(model: model, includesServers: !separateSource)
                                .focused($toolbarFocused)
                                .background {
                                    if leading.sourceIsAvailable { SeatSidebarGeometry(id: "toolbar-go") }
                                }
                        }
                        .environment(\.colorScheme, leadingScheme)
                        .opacity(leading.sourceReveal)
                        .disabled(!leading.sourceIsAvailable)
                        .allowsHitTesting(leading.sourceIsAvailable)
                        .accessibilityHidden(!leading.sourceIsAvailable)
                        .transition(.identity)
                    }
                }
                // Only the revealing menus need a trailing clip. Allow the
                // pressed glass to expand outside its stationary 36 pt hit box.
                .padding(6)
                .background(SeatSidebarGeometry(id: "toolbar-leading-viewport"))
                .clipped()
                .padding(-6)
                .onHover { leadingHovered = $0 }
                // Divider drags keep the source hidden and follow the user's width
                // before AppKit commits the new preference on mouse-up.
                .onChange(of: sidebarCollapsed, initial: true) { _, collapsed in
                    if collapsed { navigationGeometry.tracksOpenDivider = false }
                }
                .onChange(of: !sidebarCollapsed && abs(paneWidth - expandedWidth) < 0.5, initial: true) { _, atOpenEdge in
                    if atOpenEdge { navigationGeometry.tracksOpenDivider = true }
                }

                if model.displaysBackButton {
                    historyBack
                        .modifier(controls)
                        .frame(width: 36, height: 36)
                        .disabled(!model.canNavigateBack)
                        .background(SeatSidebarGeometry(id: "toolbar-history"))
                }
            }
            .frame(minWidth: showsTabs || showsSearchToolbar ? centerStart - leadingInset - 12 : nil, alignment: .leading)
            .fixedSize()

            if showsTabs {
                BrowseToolbarTabs(selection: Binding(get: { model.page }, set: { model.navigate(to: $0) }))
                    .frame(width: BrowseToolbarTabs.width, height: BrowseToolbarTabs.height)
                    .modifier(ToolbarCapsuleBackground())
                    // Keep one light native bezel behind both labels. Neither
                    // the current poster nor its successor should flip the ink.
                    .environment(\.colorScheme, .light)
                    .focused($toolbarFocused)
                    .background {
                        SeatSidebarGeometry(id: "toolbar-title")
                        SeatSidebarGeometry(id: "toolbar-tabs")
                    }
            } else if showsSearchToolbar {
                BrowseToolbarTabs(selection: Binding(get: { model.page }, set: {
                    if $0 != model.page { model.navigate(to: $0) }
                }), segments: searchScopes, label: "搜索范围", identifier: "search-scope")
                    .frame(width: search.scopeWidth, height: BrowseToolbarTabs.height)
                    .modifier(ToolbarCapsuleBackground())
                    .environment(\.colorScheme, .light)
                    .background(SeatSidebarGeometry(id: "search-scope"))
            } else {
                let title = toolbarTitle
                // Leave room between dense glyphs for the local contrast
                // treatment even at one device pixel per point.
                Text(title)
                    .font(.title3).tracking(0.5)
                    .lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel(title).help(title)
                    .foregroundStyle(lightArtwork ? Color.black : Color.white)
                    .modifier(ToolbarTitleContrast(band: model.detail != nil && scrolledDetailID == nil ? style?.titleBand : nil,
                                                    viewport: CGSize(width: windowWidth - paneWidth, height: windowSize.height),
                                                    paneWidth: paneWidth))
                    .background(SeatSidebarGeometry(id: "toolbar-title"))
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if showsSearchToolbar {
                    searchToolbar(layout: search)
                } else {
                    let inlineSearch = model.page == "library" && model.detail == nil && model.connection != nil
                    if model.connection != nil, model.detail == nil, let page = BrowseDestination(rawValue: model.page),
                       page.isSearchableList, page != .continuing {
                        displayModeButton(for: page.rawValue)
                    }
                    if showsHomeSearchButton {
                        toolbarButton(searchActionTitle, symbol: "magnifyingglass", action: requestSearch)
                            .disabled(!navigation.canSearch(model: model))
                            .focused($toolbarFocused)
                            .help("搜索当前片库（⌘F）")
                            .accessibilityIdentifier("toolbar-search")
                            .background(SeatSidebarGeometry(id: "toolbar-search"))
                    } else {
                        toolbarButton("刷新媒体库", symbol: "arrow.clockwise", action: model.refreshFromToolbar)
                            .disabled(refreshDisabled)
                            .focused($toolbarFocused)
                            .help("刷新媒体库（⌘R）")
                            .accessibilityIdentifier("toolbar-refresh")
                            .background(SeatSidebarGeometry(id: "toolbar-refresh"))
                    }
                    if inlineSearch {
                        librarySearchField.disabled(!model.hasSearchableLibrary)
                    } else {
                        moreMenu
                    }
                }
            }
            .environment(\.colorScheme, trailingScheme)
            .onHover { trailingHovered = $0 }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity)
        // Center in the reserved row even when the compact system title bar
        // places the window buttons closer to the top than our controls fit.
        .frame(height: SeatSidebarMetrics.titlebarHeight)
        .coordinateSpace(name: ToolbarTitleContrast.space)
        .background {
            if let item = model.detail, scrolledDetailID == item.id {
                Rectangle().fill(.regularMaterial)
                    .padding(.leading, paneWidth)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .disabled(!navigationAllowed)
        .foregroundStyle(.primary)
        .tint(nil)
        .environment(\.colorScheme, lightArtwork ? .light : .dark)
        .background(SeatSidebarGeometry(id: "navigation-toolbar"))
    }

    private var searchActionTitle: String {
        if searchPage != nil { return "返回搜索" }
        return BrowseDestination(rawValue: model.page)?.isSearchableList == true ? "在此列表查找" : "搜索当前片库"
    }

    private func displayModeButton(for page: String) -> some View {
        let isGrid = displayMode(for: page) == .posters
        let label = isGrid ? "切换到列表" : "切换到海报"
        return toolbarButton(label, symbol: isGrid ? "list.bullet" : "square.grid.2x2") {
            displayModes[page] = isGrid ? .list : .posters
        }
        .help(label)
        .accessibilityValue(isGrid ? "海报" : "列表")
        .disabled(model.isToolbarRefreshing)
        .accessibilityIdentifier("browse-display-mode")
        .focused($toolbarFocused)
        .background(SeatSidebarGeometry(id: "toolbar-display"))
    }

    private var searchScopes: [BrowseToolbarTabs.Segment] {
        var choices: [BrowseToolbarTabs.Segment] = []
        if model.searchSource != nil { choices.append(.init(id: "searchList", title: "此列表")) }
        if model.hasSearchableLibrary || searchPage == .searchLibrary {
            choices.append(.init(id: "searchLibrary", title: "当前片库"))
        }
        choices.append(.init(id: "searchServer", title: "服务器"))
        return choices
    }

    @ViewBuilder
    private func searchToolbar(layout: SearchToolbarLayout) -> some View {
        if layout.showsDisplayMode { displayModeButton(for: "search") }
        SearchRequestReader(navigation: navigation) { requestID in
            BrowseSearchField(text: Binding(get: { model.searchDraft }, set: model.editSearchDraft),
                              focusRequest: requestID,
                              consumeRequest: { navigation.consumeSearchRequest(model: model, requestID: $0) },
                              submit: { _ = model.submitSearchDraft() }, cancel: cancelSearch)
        }
            .frame(width: layout.fieldWidth, height: BrowseSearchField.height)
            .background(SeatSidebarGeometry(id: "search-query"))
        // A window-wide cancel shortcut can intercept Escape before the
        // native field editor or the active input method has handled it.
        Button("取消", action: cancelSearch)
            .navigationButton()
            .accessibilityIdentifier("search-cancel")
            .background(SeatSidebarGeometry(id: "search-cancel"))
    }

    private var showsHomeSearchButton: Bool { showsHomeLibraryPicker && model.browseLevel == .root }

    private var refreshDisabled: Bool {
        model.connection == nil || model.isToolbarRefreshing || model.userStateBusy
    }

    private var moreMenu: some View {
        Menu {
            if showsHomeSearchButton {
                Button("刷新媒体库", systemImage: "arrow.clockwise", action: model.refreshFromToolbar)
                    .disabled(refreshDisabled)
                    .accessibilityIdentifier("toolbar-refresh")
            } else {
                Button(searchActionTitle, systemImage: "magnifyingglass", action: requestSearch)
                    .disabled(!navigation.canSearch(model: model))
                    .accessibilityIdentifier("toolbar-search")
            }
            if model.hasForwardDestination {
                Button("前进", systemImage: "chevron.forward", action: goForward)
                    .disabled(!model.canNavigateForward)
                    .accessibilityIdentifier("toolbar-forward")
            }
            Divider()
            Button("管理服务器", systemImage: "externaldrive.connected.to.line.below") { model.navigate(to: "servers") }
            Button("设置…", systemImage: "gearshape") { openSettings() }
        } label: {
            Label("更多", systemImage: "ellipsis").navigationIconLabel()
                .frame(width: 36, height: 36).contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .labelStyle(.iconOnly)
        .navigationControlSize()
        .frame(width: 36, height: 36)
        .modifier(ToolbarCapsuleBackground(interactive: true))
        .accessibilityLabel("更多")
        .accessibilityIdentifier("toolbar-more")
        .help("更多")
        .focused($toolbarFocused)
        .background(SeatSidebarGeometry(id: "toolbar-more"))
    }

    private var historyBack: some View {
        toolbarButton("后退", symbol: "chevron.backward", action: goBack)
            .focused($toolbarFocused)
            .help("后退（⌘[）")
            .accessibilityIdentifier("toolbar-back")
    }

    private func toolbarButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).navigationIconLabel()
        }
        .navigationIconButton()
        .accessibilityLabel(title)
    }

    private var librarySearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            // Only the destination field consumes a search focus request.
            TextField("在此列表查找", text: $model.query)
                .textFieldStyle(.plain).font(.system(size: 12)).onChange(of: model.query) { _, _ in model.searchChanged() }
                .accessibilityLabel("在当前片库的筛选结果中查找")
                .accessibilityIdentifier("library-search")
                .focused($searchFocused)
                .onSubmit {
                    requestSearch()
                    if model.page == "searchList", model.searchSource == .library {
                        model.submitSearchDraft()
                    }
                }
                .help("按片名逐词查找，回车或 ⌘F 保留当前筛选和排序")
            if !model.query.isEmpty {
                Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("清除搜索关键词").help("清除搜索关键词，保留筛选条件")
            }
        }.padding(.horizontal, 11).frame(minWidth: 120, idealWidth: 240, maxWidth: 240).frame(height: 34)
            .modifier(ToolbarCapsuleBackground())
            .background(SeatSidebarGeometry(id: "toolbar-search"))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            Text(message).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if let connection = model.connection {
                Button("重新登录") { model.reauthenticate = connection; model.showLogin = true }
                    .foregroundStyle(SeatChrome.accent)
            }
            Button("重试") { model.refresh() }.foregroundStyle(SeatChrome.accent)
            Button { model.errorMessage = nil } label: { Image(systemName: "xmark") }
                .accessibilityLabel("关闭提示").help("关闭提示")
        }
        .buttonStyle(.plain)
        .foregroundStyle(SeatChrome.primaryText)
        .padding(14)
        .background(SeatChrome.raised)
    }

    private var welcome: some View {
        VStack(spacing: 17) {
            SeatMark().frame(width: 86, height: 86).accessibilityHidden(true)
            Text("欢迎使用 Seat").font(.system(size: 28, weight: .semibold))
            Text("连接媒体服务器，浏览你的片库，继续上次的播放。")
                .font(.body).lineSpacing(4).foregroundStyle(SeatChrome.secondaryText)
                .multilineTextAlignment(.center).frame(maxWidth: 320)
            Button {
                model.reauthenticate = nil
                model.showLogin = true
            } label: {
                Label("添加媒体服务器", systemImage: "plus").padding(.horizontal, 10)
            }
            .controlSize(.large).buttonStyle(.borderedProminent).padding(.top, 4)
            .accessibilityIdentifier("welcome-add-server")
            VStack(spacing: 9) {
                serverShortcuts([.emby, .jellyfin, .plex])
                serverShortcuts([.fnos, .zspace, .ugreen, .kinoflow])
            }
        }
        .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func serverShortcuts(_ sources: [ServerLoginSource]) -> some View {
        HStack(spacing: 8) {
            ForEach(sources) { source in
                Button {
                    initialLoginSource = source
                    model.reauthenticate = nil
                    model.showLogin = true
                } label: {
                    Label(source.name, systemImage: source.kind.symbol)
                }
                .buttonStyle(.bordered).controlSize(.small)
                .accessibilityLabel("添加" + source.name)
                .accessibilityIdentifier("welcome-add-" + source.rawValue)
            }
        }
    }

    private var detailHeroPreview: HomeArtworkSnapshot? {
        guard model.page == "home", model.detailFromHero,
              let item = model.detail, let preview = validHomeArtwork(windowInk.artwork),
              preview.itemID == item.id, let source = preview.original?.source,
              item.artworkSources(for: .detailBackdrop).contains(source) else { return nil }
        return preview
    }

    // A mounted or preloaded slide may outlive its original request. Only
    // current artwork may supply a preview or the returning home palette.
    private func validHomeArtwork(_ homeArtwork: HomeArtworkSnapshot?) -> HomeArtworkSnapshot? {
        guard !reduceTransparency, contrast != .increased, model.canBrowseCurrentMedia,
              model.applicationPreferences.showHomeRecommendations, let homeArtwork,
              homeArtwork.accessRevision == model.windowArtworkRevision,
              homeArtwork.matches(scope: HomeArtworkScope(model: model)),
              let item = model.homeRecommendations.first(where: { $0.id == homeArtwork.itemID }),
              homeArtwork.requestKey == MediaPoster.requestKey(model: model, item: item, role: .landscape,
                    requestWidth: 1600, libraryID: model.homeDisplayLibraryID) else { return nil }
        return homeArtwork
    }

    // A retained window tint can be almost white. Protect the whole scrolling
    // surface once, leaving the tint visible at the top and in the sidebar.
    private var homeReadingGradient: some View {
        let shade = SeatStyle.background.opacity(0.72)
        return VStack(spacing: 0) {
            if model.presentedError == nil {
                LinearGradient(colors: [.clear, shade], startPoint: .top, endPoint: .bottom)
                    .frame(height: SeatSidebarMetrics.titlebarHeight)
            }
            LinearGradient(colors: [shade, .clear], startPoint: .top, endPoint: .bottom)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private func homeCaption(_ appearance: DetailArtworkAppearance) -> Color {
        !homeHasHero && hasBrowsePoster ? SeatChrome.secondaryText : appearance.secondaryText
    }

    private func homeContent(_ artwork: HomeArtworkSnapshot?) -> some View {
        let appearance = validHomeArtwork(artwork)?.homeAppearance ?? .neutral
        // A moving divider changes insets and the banner size. Keep shelf
        // construction outside that callback.
        let shelves = VStack(alignment: .leading, spacing: HomeHeroCarousel.shelfGap) {
            homeShelves(appearance)
        }.modifier(FilmHeroSupportingCopy(detail: false))
        let libraryName = selectedLibraryTitle
        return GeometryReader { geometry in
            let contentInset: CGFloat = geometry.size.width < 760 ? 24 : 40
            let hero = FilmHeroLayout(viewport: geometry.size)
            ScrollView {
                VStack(alignment: .leading, spacing: HomeHeroCarousel.shelfGap) {
                    if homeHasHero {
                        Group {
                            if model.homeRecommendations.isEmpty {
                                ShelfRefreshSkeleton(.hero)
                                    .accessibilityRepresentation { Text("正在加载推荐影片") }
                            } else {
                                HomeHeroCarousel(model: model, items: model.homeRecommendations,
                                                 libraryName: libraryName,
                                                 isVisible: model.page == "home" && model.detail == nil,
                                                 toolbarInteracting: model.isToolbarRefreshing || toolbarFocused || libraryPickerHovered
                                                    || leadingHovered || trailingHovered,
                                                 toolbarBottom: rootBounds.minY + SeatSidebarMetrics.titlebarHeight,
                                                 canvasHeight: hero.canvasHeight)
                            }
                        }
                        .frame(height: hero.homeHeight)
                        .padding(.horizontal, -contentInset).padding(.top, -24)
                    } else if homeHasLibrarySection {
                      HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("开始观看").font(.system(size: 30, weight: .semibold)).shelfRefreshRegion()
                            Text("接着上次的故事，或挑一部新的。").font(.system(size: 14)).foregroundStyle(SeatChrome.secondaryText)
                        }
                        Spacer()
                        if model.hasDisplayHomeLibrary {
                            Button { openShelf(.library, libraryID: model.homeDisplayLibraryID) } label: {
                                Label("浏览片库", systemImage: "arrow.right")
                            }
                            .buttonStyle(.plain).foregroundStyle(appearance.accentText)
                        }
                      }
                    }
                    shelves
                }
                .environment(\.colorScheme, appearance.isLight ? .light : .dark)
                .padding(.horizontal, contentInset).padding(.vertical, 24)
                .backgroundPreferenceValue(HomeShelfArtworkKey.self, alignment: .top) { artwork in
                    // Even a missing or pending banner ends on the neutral canvas.
                    // Do not expose the previous film's window tint below that edge.
                    if homeHasHero {
                        let size = CGSize(width: geometry.size.width, height: hero.homeHeight)
                        let fields = HomeShelfArtwork(outgoing: validHomeArtwork(artwork.outgoing),
                                                      incoming: validHomeArtwork(artwork.incoming), progress: artwork.progress)
                        HomeShelfWash(heroSize: size, canvasHeight: hero.canvasHeight, artwork: fields,
                                      inkChanged: { windowInk.artwork = $0 })
                            .onDisappear { windowInk.artwork = nil }
                            // Only the wash fills unusually tall windows. Proposing
                            // a minimum document height stretches loading placeholders.
                            .frame(minHeight: geometry.size.height, alignment: .top)
                            // The hero paints this same field under its measured
                            // title. Leave the shared window header unobscured.
                            .padding(.top, HomeHeroCarousel.copyBottomInset - size.height)
                            .clipped()
                            .padding(.top, size.height - HomeHeroCarousel.copyBottomInset)
                    }
                }
                .background {
                    BrowseScrollRestoration(memory: scrollMemory, scope: "home|\(browseScope)",
                        provisionalScope: "home|\(model.connection?.id.uuidString ?? "")|",
                        isReady: { model.homeContentReady && !model.isToolbarRefreshing }, isVisible: { model.page == "home" && model.detail == nil })
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                }
            }.coordinateSpace(name: "home-scroll-viewport")
                .accessibilityIdentifier("home-scroll")
        }
    }

    private func homeContinuingRail(_ appearance: DetailArtworkAppearance) -> some View {
        let caption = homeCaption(appearance)
        let compatible = model.connection?.usesCatalogResume == true
        let scope = compatible ? selectedLibraryTitle : "已选片库"
        let continuing = model.displayedContinuing
        let pending = model.continuingContentPending && model.canBrowseCurrentMedia
        let failed = model.continuingContentFailed
        return VStack(alignment: .leading, spacing: HomeHeroCarousel.continuingSpacing) {
            HStack {
                Text("继续观看").font(.system(size: 18, weight: .semibold))
                    .fixedSize().shelfRefreshRegion()
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityValue(scope)
                // A confirmed empty rail leaves a glimpse of Recent without
                // moving the banner as the resume request completes.
                if continuing.isEmpty && !pending && !failed {
                    Label("开始观看后，有播放进度的内容会显示在这里。", systemImage: "play.circle")
                        .foregroundStyle(caption).fixedSize(horizontal: false, vertical: true)
                        .shelfRefreshRegion()
                }
                Spacer()
                if model.homeContinuingHasMultipleLibraries || !continuing.isEmpty {
                    ShelfLink(title: "查看", color: caption) {
                        openShelf(.continuing)
                    }
                    .accessibilityLabel(compatible ? "查看所有已选库的续看" : "查看全部续看")
                }
            }
            .frame(minHeight: HomeHeroCarousel.shelfHeadingHeight)
            if !continuing.isEmpty {
                MediaShelf(items: continuing, cardWidth: HomeHeroCarousel.continuingCardWidth, continuing: true) { item in
                    ContinueCard(model: model, item: item, kind: "home-continue", appearance: appearance)
                }
            } else if pending {
                ShelfRefreshSkeleton(.continuingRail)
                    .accessibilityRepresentation { Text("正在加载继续观看") }
            }
            if failed {
                let warning = compatible ? "片库未读完，观看记录可能不完整。" : "更新失败，显示上次读取的观看记录。"
                HStack {
                    Label(continuing.isEmpty ? "暂时无法读取继续观看" : warning,
                          systemImage: "exclamationmark.circle")
                        .foregroundStyle(caption)
                    Button("重新读取") { model.refreshFromToolbar() }
                        .buttonStyle(.plain).foregroundStyle(appearance.accentText)
                        .disabled(model.isToolbarRefreshing || model.userStateBusy)
                        .accessibilityLabel("重新读取继续观看")
                }.shelfRefreshRegion()
            }
        }.accessibilityIdentifier("home-continue-watching")
    }

    @ViewBuilder private func homeShelves(_ appearance: DetailArtworkAppearance) -> some View {
        let caption = homeCaption(appearance)
        // The home rail can be restored even while discovery is offline.
        // A cached rail alone must not imply a live library or a pending grid.
        if homeHasLibrarySection || model.hasCachedHomeContinuing {
            homeContinuingRail(appearance)
        }
        if homeHasLibrarySection {
            let libraries = model.homeDisplayLibraries
            if model.applicationPreferences.showRecentlyAdded {
                ServerBrowseReader { homeLibraryRail(appearance) }
            }
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("我的片库", caption: caption, subtitle: libraries.count > 1 ? "\(libraries.count) 个" : "")
                if libraries.isEmpty {
                    ShelfRefreshSkeleton(.libraryTiles(count: model.connection?.libraryIDs.count ?? 0))
                        .accessibilityRepresentation { Text("正在加载片库") }
                } else if libraries.count == 1, let library = libraries.first {
                    Button {
                        openShelf(.library, libraryID: library.id)
                    } label: {
                        HStack {
                            Text(library.name).lineLimit(1)
                            Spacer()
                            Label("打开当前片库", systemImage: "arrow.right")
                                .foregroundStyle(appearance.accentText).fixedSize()
                        }
                        .padding(12).background(appearance.panelFill, in: RoundedRectangle(cornerRadius: 12))
                        .shelfRefreshRegion(cornerRadius: 12)
                    }
                    .buttonStyle(.plain).help("打开片库 \(library.name)")
                    .accessibilityIdentifier("home-library-\(library.id)")
                } else {
                    HomeShelf(section: .libraries(count: libraries.count)) {
                        let titles = model.homeLibraryTitles
                        HomeLibraryTiles { height in
                            ForEach(libraries) { library in
                                let title = titles[library.id] ?? library.name
                                Button {
                                    openShelf(.library, libraryID: library.id)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: library.collectionType == "tvshows" ? "tv" : "film")
                                            .font(.system(size: 20)).foregroundStyle(appearance.accentText)
                                        Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(appearance.secondaryText)
                                    }.padding(.horizontal, 17).frame(height: height)
                                        .background(appearance.panelFill, in: RoundedRectangle(cornerRadius: 12))
                                        .shelfRefreshRegion(cornerRadius: 12)
                                }.buttonStyle(.plain).help("浏览 \(title)")
                                .accessibilityIdentifier("home-library-\(library.id)")
                            }
                        }
                        .shelfRefreshGrid()
                    }
                }
            }
        } else if model.catalogFailed {
            catalogStatusRow(caption: caption).tint(appearance.accentText)
        } else if !model.libraryListPending {
            VStack(spacing: 12) {
                Text("还没有可浏览的片库").font(.title3.weight(.semibold)).shelfRefreshRegion()
                Text("请重新登录服务器，为此连接选择片库。").foregroundStyle(caption)
                Button("选择片库") { model.reauthenticate = model.connection; model.showLogin = true }
            }.frame(maxWidth: .infinity).padding(.vertical, 75)
        }
    }

    private func homeLibraryRail(_ appearance: DetailArtworkAppearance) -> some View {
        let caption = homeCaption(appearance)
        let libraryName = selectedLibraryTitle
        // A partial catalog may still be missing its newest dated items.
        let complete = model.canOpenHomeLibraryRail
        let cached = model.showsCachedHome ? model.homeSnapshot : nil
        let recent = complete && cached == nil ? Array(model.browseItems(for: .libraryRecent).prefix(12)) : []
        let fallback = cached?.homeFallback ?? (complete && recent.isEmpty)
        let rail = cached?.items ?? (fallback ? Array(model.items.prefix(12)) : recent)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                sectionTitle(fallback ? "浏览片库" : "最近添加", caption: caption, subtitle: libraryName)
                    .lineLimit(1).help(libraryName)
                Spacer()
                if complete {
                    ShelfLink(title: fallback ? "打开片库" : "查看本库全部", color: caption) {
                        if fallback { openShelf(.library, libraryID: model.homeDisplayLibraryID) }
                        else { openShelf(.libraryRecent) }
                    }
                }
            }
            .frame(minHeight: HomeHeroCarousel.shelfHeadingHeight)
            if cached == nil && rail.isEmpty && model.catalogContentPending && model.canBrowseCurrentMedia {
                ShelfRefreshSkeleton(.posterRail, posterSize: model.applicationPreferences.posterSize)
                    .accessibilityRepresentation { Text("正在加载最近添加") }
            } else if rail.isEmpty && (complete || cached != nil) {
                Text("此片库暂无可展示的内容。")
                    .font(.system(size: 13)).foregroundStyle(caption).padding(.vertical, 20)
            } else if !rail.isEmpty {
                HomeShelf(section: .posters(width: model.applicationPreferences.posterSize.homeWidth)) {
                    MediaShelf(items: rail, cardWidth: model.applicationPreferences.posterSize.homeWidth, continuing: false) { item in
                        DetailEntryButton(model: model, item: item, kind: "home-recent") {
                            MovieCard(model: model, item: item, caption: caption)
                        }
                    }
                }
            }
            if model.showsHomeCatalogFailure { catalogStatusRow(caption: caption).tint(appearance.accentText) }
            if fallback && !rail.isEmpty {
                Text("服务器未提供添加时间，这里按片库顺序展示。").font(.caption).foregroundStyle(caption)
            }
        }
    }

    private var libraryPicker: some View {
        let titles = model.libraryTitles
        return Picker("片库", selection: Binding(get: { model.libraryDisplayID }, set: {
            model.navigate(to: "library", libraryID: $0, level: model.browseLevel)
        })) {
            if model.libraryDisplayID.isEmpty { Text("选择片库").tag("") }
            ForEach(model.libraryDisplayLibraries) { Text(titles[$0.id] ?? $0.name).tag($0.id) }
        }.labelsHidden().frame(maxWidth: 190)
            .accessibilityLabel("当前片库").help("切换当前浏览的片库")
    }

    private var libraryHeading: some View {
        let server = model.connection.map(model.serverTitle) ?? "当前服务器"
        return HStack(spacing: 12) {
            if model.libraryDisplayLibraries.isEmpty {
                Text("片库").font(.title2.weight(.semibold)).shelfRefreshRegion()
            } else {
                libraryPicker
                    .controlSize(.large)
                    .shelfRefreshRegion(cornerRadius: 9)
            }
            Text(server).font(.callout).foregroundStyle(browseCaption)
                .lineLimit(1).truncationMode(.middle).help(server)
            Spacer(minLength: 0)
        }
        .frame(height: 32)
    }

    private var libraryDisclosure: some View {
        VStack(alignment: .leading, spacing: 12) {
            DisclosureGroup(isExpanded: $filtersExpanded) {
                libraryFilters.padding(.top, 8)
            } label: {
                HStack(spacing: 12) {
                    Label("筛选与排序", systemImage: "line.3.horizontal.decrease.circle")
                        .font(.headline)
                    Spacer(minLength: 0)
                    Text(BrowsePresentation.filterSummary(query: "", year: nil, genre: nil, watched: .all,
                        favoritesOnly: false, sort: model.libraryGridSort))
                        .font(.callout).foregroundStyle(browseCaption).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            if model.hasActiveFilters { activeLibraryFilters }
        }
        .shelfRefreshRegion(cornerRadius: 8)
        .accessibilityIdentifier("library-filter-disclosure")
    }

    private var activeLibraryFilters: some View {
        HStack {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    if !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        removeFilter("片名 · " + model.query) { model.query = "" }
                    }
                    if let year = model.filterYear { removeFilter(String(year)) { model.filterYear = nil } }
                    if let genre = model.filterGenre { removeFilter(genre) { model.filterGenre = nil } }
                    if model.watchFilter != .all {
                        removeFilter(model.watchFilter == .watched ? "已看" : "未看") { model.watchFilter = .all }
                    }
                    if model.favoritesOnly { removeFilter("只看收藏") { model.favoritesOnly = false } }
                }
            }
            Button("清除筛选") { model.clearLibraryFilters() }.buttonStyle(.link).fixedSize()
                .help("清除关键词、年份、类型、观看状态和收藏筛选，保留排序方式")
        }.font(.system(size: 12))
    }

    private func removeFilter(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).lineLimit(1).frame(maxWidth: 160)
                Image(systemName: "xmark.circle.fill")
            }
        }.accessibilityLabel("移除筛选，" + title).help("移除筛选，" + title)
    }

    // Native text, the disclosure and status rows determine the actual grid origin.
    // Use their layout during a first refresh, including expanded or wrapping filters.
    private var libraryRefreshHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            libraryHeading.redacted(reason: .placeholder)
            libraryDisclosure.hidden().overlay {
                RoundedRectangle(cornerRadius: 8).fill(ShelfRefreshSkeleton.fill)
            }
            catalogStatus.hidden().overlay(alignment: .leading) {
                Capsule().fill(ShelfRefreshSkeleton.fill).frame(width: 136, height: 9)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func libraryCard(_ item: MediaItem) -> some View {
        // An inactive grid retains the scroll position, but has no keyboard
        // target. Don't issue new event handlers to its cells on every update.
        let active = model.page == "library" && model.detail == nil
        let request = active ? libraryKeyboard.focusRequest : nil
        return DetailEntryButton(model: model, item: item, kind: "library",
            focusChanged: active ? { focused in
                if focused { libraryKeyboard.select(itemID: item.id, ids: libraryIDs, scope: libraryKeyboardScope) }
            } : nil,
            keyboardFocusRequest: request?.itemID == item.id ? request : nil,
            consumeKeyboardFocus: active ? { id in
                guard model.page == "library", model.detail == nil, navigationAllowed else { return false }
                return libraryKeyboard.takeFocusRequest(itemID: item.id, id: id)
            } : nil, keyboardMove: active ? moveLibrarySelection : nil) {
                MovieCard(model: model, item: item, mode: libraryMode, caption: browseCaption)
            }
    }

    private var libraryContent: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if model.libraries.isEmpty && model.libraryListPending && !model.showsLibraryPreview {
                    libraryRefreshHeader
                    loadingGrid(label: "正在加载媒体库", identifier: "library-grid-loading")
                } else if model.libraries.isEmpty && model.catalogFailed && !model.showsLibraryPreview {
                    libraryHeading
                    catalogStatus
                } else if model.libraryDisplayLibraries.isEmpty {
                    libraryHeading
                    noAvailableLibraries
                } else {
                    libraryHeading
                    libraryDisclosure
                        .disabled(!model.hasSearchableLibrary)
                    catalogStatus
                    if model.libraryGridItems.isEmpty && model.catalogContentPending && !model.showsLibraryPreview {
                        loadingGrid(label: "正在读取媒体内容", identifier: "library-grid-loading")
                    } else if model.libraryGridItems.isEmpty {
                        libraryEmptyState
                    } else {
                        LazyVGrid(columns: libraryMode.columns(model.applicationPreferences.posterSize),
                                  alignment: .leading, spacing: libraryMode.rowSpacing) {
                            ForEach(model.libraryGridItems) { item in
                                libraryCard(item).id(item.id)
                            }
                        }
                        .shelfRefreshGrid()
                        .background(BrowseViewProbe(identifier: "library-results-grid"))
                    }
                }
            }.padding(24).background {
                BrowseScrollRestoration(memory: scrollMemory, scope: libraryScrollScope,
                    isReady: { (!model.catalogContentPending || model.showsLibraryPreview) && !model.isToolbarRefreshing },
                    isVisible: { model.page == "library" && model.detail == nil })
                    .frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .accessibilityIdentifier("library-scroll")
        .onChange(of: libraryKeyboard.focusRequest?.id) { _, _ in
            guard model.page == "library", model.detail == nil, let request = libraryKeyboard.focusRequest else { return }
            proxy.scrollTo(request.itemID)
        }
        }
    }

    private func loadingGrid(continuing: Bool = false, label: String, identifier: String) -> some View {
        let mode = displayMode(for: identifier == "library-grid-loading" ? "library" : model.page)
        return ShelfRefreshSkeleton(.grid(continuing: continuing), posterSize: model.applicationPreferences.posterSize, mode: mode)
            .background(BrowseViewProbe(identifier: identifier))
            .overlay {
                Color.clear.accessibilityElement(children: .ignore).accessibilityLabel(label)
                    .allowsHitTesting(false)
            }
    }

    private var selectedLibraryTitle: String {
        model.homeLibraryTitles[model.homeDisplayLibraryID] ?? "当前片库"
    }

    private var selectedLibrariesTitle: String {
        let server = model.connection.map(model.serverTitle) ?? "当前服务器"
        let count = model.serverBrowseLibraryIDs.count
        let scope = model.serverBrowseComplete || count > 0 ? "已选 \(count) 个片库" : "已选片库"
        return server + " · " + scope
    }

    private func searchScopeTitle(_ destination: BrowseDestination) -> String {
        if destination == .searchServer { return selectedLibrariesTitle }
        let library = "片库 · " + selectedLibraryTitle
        guard destination == .searchList, let source = model.searchSource else { return library }
        if source == .library {
            return library + " · " + BrowsePresentation.filterSummary(query: "", year: model.filterYear, genre: model.filterGenre,
                watched: model.watchFilter, favoritesOnly: model.favoritesOnly, sort: model.sortOrder)
        }
        let title = source == .favorites ? model.browseLevel.category.map { "收藏的" + $0.title } : nil
        let scope = (title ?? source.title) + " · " + (source == .libraryRecent ? library : selectedLibrariesTitle)
        guard source.supportsTypeSort else { return scope }
        return scope + " · " + BrowsePresentation.filterSummary(query: "", year: nil, genre: nil, watched: .all,
                                                                 favoritesOnly: false, sort: model.typeSort(for: source))
    }

    private func searchContent(_ destination: BrowseDestination) -> some View {
        let server = model.searchUsesServerFeed
        let list = destination == .searchList
        let query = model.searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let batch = model.searchPresentation()
        let results = batch.items
        let preview = model.searchUsesLibraryPreview
        let loading = batch.isPreparing || (server ? model.serverBrowseContentPending : model.catalogContentPending && !preview)
        let noLibraries = model.connection?.libraryIDs.isEmpty == true
        let canShowEmpty = server ? (model.serverBrowseComplete || noLibraries) && model.serverBrowseError == nil
                                  : preview || ((model.catalogComplete || noLibraries) && !model.catalogFailed)
        let scope = list ? model.searchSource ?? destination : destination
        // The visit changes on submission, clearing and changing batch.
        // Scroll restoration doesn't need to keep a copy of the search text.
        let scrollScope = "search|" + String(reflecting: [model.searchVisitID.uuidString,
            serverBrowseScope(scope), displayMode(for: destination.rawValue).rawValue])
        let title = searchScopeTitle(destination)
        let noMatches = canShowEmpty && !loading && !query.isEmpty && results.isEmpty
        // Keep the scope and the wider search action above the scrolling results.
        // Restoring an offset must never put either under the unified toolbar.
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(title).font(.callout).foregroundStyle(browseCaption).lineLimit(1).truncationMode(.middle).help(title)
                    .shelfRefreshRegion()
                    .accessibilityIdentifier("search-scope-title")
                    .background(BrowseViewProbe(identifier: "search-scope-title"))
                if noMatches && destination != .searchServer && !noLibraries {
                    Spacer(minLength: 0)
                    Button("搜索本服务器已选片库") { model.navigate(to: "searchServer") }
                        .fixedSize()
                        .accessibilityIdentifier("search-expand-to-server")
                }
            }
            .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !list, model.searchSource == .favorites, model.connection?.compatibilityMode == false {
                        Text("普通片库目录可能不包含已收藏的单集。").font(.callout).foregroundStyle(browseCaption)
                    }
                    if server, let error = model.serverBrowseError {
                        Text(error).foregroundStyle(browseAppearance.warningText).textSelection(.enabled)
                        Button("重新读取") { model.refreshServerBrowse() }
                    } else if !server && model.catalogFailed && (!preview || model.presentedError != nil) {
                        Button(preview ? "重新读取片库" : "片库未读完，重新读取") { model.refreshFromToolbar() }
                    }
                    if query.isEmpty, !model.recentSearches.isEmpty {
                        RecentSearchBar(terms: model.recentSearches, submit: { term in
                            model.repeatSearch(term)
                            searchFocused = false
                        }, remove: model.forgetSearch)
                        .id(model.searchVisitID)
                    }
                    if list && !noMatches {
                        let count = String(results.count)
                        let status = query.isEmpty ? count + " 项" : "匹配 " + count + " 项"
                        searchSectionHeading(canShowEmpty ? status : status + " · 结果尚不完整", loading: loading)
                    } else if query.isEmpty {
                        HStack {
                            searchSectionHeading("推荐观看", loading: loading)
                            Spacer()
                            Button(action: model.advanceSearchRecommendations) {
                                Label("换一批", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("search-recommendations-refresh")
                            .disabled(model.searchDirectory.count < 2)
                        }
                    }
                    if results.isEmpty {
                        if loading {
                            if !list && !query.isEmpty {
                                Text("搜索结果").font(.title2.bold()).redacted(reason: .placeholder).shelfRefreshRegion()
                                    .accessibilityHidden(true)
                            }
                            loadingGrid(label: "正在读取搜索内容", identifier: "search-grid-loading")
                        } else if canShowEmpty && query.isEmpty {
                            VStack(spacing: 14) {
                                Text("暂无内容").font(.title3.weight(.medium)).shelfRefreshRegion()
                                if destination != .searchServer && !noLibraries {
                                    Button("搜索本服务器已选片库") { model.navigate(to: "searchServer") }
                                }
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 62)
                            .background(BrowseViewProbe(identifier: "search-complete-empty"))
                        }
                    } else if !list && query.isEmpty && displayMode(for: destination.rawValue) == .posters {
                        RecommendationGrid(model: model, items: results, size: model.applicationPreferences.posterSize,
                                           caption: browseCaption, visit: model.searchVisitID,
                                           restoring: scrollMemory.position(for: scrollScope) != nil)
                    } else if list || query.isEmpty {
                        searchGrid(results, groups: batch.groups)
                    } else {
                        let groups = batch.groups
                        ForEach(groups, id: \.title) { group in
                            searchSectionHeading(group.title, loading: loading && group.title == groups.first?.title)
                            searchGrid(group.items)
                        }
                    }
                }.padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        BrowseScrollRestoration(memory: scrollMemory, scope: scrollScope,
                            isReady: { !batch.isPreparing && (server ? model.serverBrowseComplete : model.catalogComplete || model.searchUsesLibraryPreview)
                                && !model.isToolbarRefreshing },
                            isVisible: { model.page == destination.rawValue && model.detail == nil })
                            .frame(width: 0, height: 0).accessibilityHidden(true)
                        BrowseViewProbe(identifier: "server-browse-scroll-probe-\(destination.rawValue)")
                            .frame(width: 0, height: 0).accessibilityHidden(true)
                    }
            }
            .overlay {
                if noMatches {
                    Text("未找到影片").font(.title3.weight(.medium)).foregroundStyle(browseCaption)
                        .background(BrowseViewProbe(identifier: "search-complete-empty"))
                        .allowsHitTesting(false)
                }
            }
            .accessibilityIdentifier("search-results")
            .task(id: batch.pendingID) { await model.prepareSearch(batch.pendingID) }
        }
    }

    private func searchSectionHeading(_ title: String, loading: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.title2.bold()).shelfRefreshRegion()
            if loading {
                ProgressView().controlSize(.mini).accessibilityLabel("正在读取媒体")
            }
        }
    }

    private func searchGrid(_ items: [MediaItem], groups: [SearchPresentation.Group] = []) -> some View {
        let mode = displayMode(for: model.page)
        return LazyVGrid(columns: mode.columns(model.applicationPreferences.posterSize),
                         alignment: .leading, spacing: mode.rowSpacing) {
            if searchPage == .searchList, model.searchSource == .favorites, model.browseLevel.category == nil {
                favoriteSections(groups, mode: mode, kind: "search")
            } else {
                ForEach(items) { item in
                    DetailEntryButton(model: model, item: item, kind: "search") {
                        MovieCard(model: model, item: item, mode: mode, caption: browseCaption)
                    }
                }
            }
        }
        .shelfRefreshGrid()
        .background(BrowseViewProbe(identifier: "search-results-grid"))
    }

    private func orderPicker(_ order: Binding<LibrarySortOrder>) -> some View {
        Picker("排序", selection: order) {
            Text("名称 · 升序").tag(LibrarySortOrder.nameAscending)
            Text("名称 · 降序").tag(LibrarySortOrder.nameDescending)
            Text("年份 · 从新到旧").tag(LibrarySortOrder.yearDescending)
            Text("年份 · 从旧到新").tag(LibrarySortOrder.yearAscending)
        }
        .labelsHidden()
    }

    private func serverBrowseScope(_ destination: BrowseDestination) -> String {
        let ids = destination.isServerBrowse ? (model.connection?.libraryIDs.sorted() ?? []) : [model.selectedLibraryID]
        let order = destination.supportsTypeSort ? model.typeSort(for: destination).rawValue : ""
        return String(reflecting: [destination.rawValue, displayMode(for: destination.rawValue).rawValue, order,
                                   model.browseLevel.category?.rawValue ?? "",
                                   model.connection?.id.uuidString ?? "",
                                   model.connection?.serverID ?? "", model.connection?.userID ?? ""] + ids)
    }

    // A background check keeps the entire previously verified list on screen.
    // The list can restore its scroll offset as soon as the rail can open it.
    private var libraryRecentPending: Bool {
        model.catalogContentPending && !model.canOpenHomeLibraryRail
    }

    private func serverBrowseContent(_ destination: BrowseDestination, retained: ServerBrowseFeed.Catalog?) -> some View {
        let items = retained?.entry.items ?? model.browseItems(for: destination)
        let isContinuing = destination == .continuing
        let mode = displayMode(for: destination.rawValue)
        let seriesGrid = destination == .series && mode == .posters ? model.seriesListGrid : nil
        let local = destination == .libraryRecent
        let loading = local ? libraryRecentPending : model.serverBrowseContentPending
        let complete = local ? model.catalogComplete || model.canOpenHomeLibraryRail : model.serverBrowseComplete
        let error = local ? (model.catalogFailed ? model.presentedError ?? "片库未读完，当前结果可能有遗漏。" : nil) : model.serverBrowseError
        let scope = serverBrowseScope(destination)
        let overview = destination == .favorites && model.browseLevel.category == nil
        // The first page and the last page must reserve the same vertical space.
        let showSummary = !overview
        let scopeTitle = local ? "片库 · " + selectedLibraryTitle : selectedLibrariesTitle
        var status = complete ? "共 \(items.count) 项" : "已读取 \(items.count) 项 · 结果尚不完整"
        if let seriesGrid, !seriesGrid.seasonsByPosterID.isEmpty {
            status += " · 以 \(seriesGrid.posters.count) 张海报展示"
        }
        if items.isEmpty && loading {
            status = isContinuing ? "正在读取全部观看记录…" : (local ? "正在读取当前片库…" : "正在读取已选片库…")
        }
        let missingDateCount = local && model.hasSearchableLibrary ? ServerBrowseFeed.missingDateCount(model.items)
            : (destination == .recent ? model.serverBrowseMissingDateCount : 0)
        if missingDateCount > 0 {
            status += " · \(missingDateCount) 项未提供添加时间，未列入最近添加。"
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if showSummary {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(scopeTitle).lineLimit(1).truncationMode(.middle).help(scopeTitle)
                            .font(.headline).shelfRefreshRegion()
                        Spacer(minLength: 0)
                        if loading || !items.isEmpty || missingDateCount > 0 {
                            Text(status).font(.callout).foregroundStyle(browseCaption)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if destination.supportsTypeSort {
                            orderPicker(Binding(get: { model.typeSort(for: destination) },
                                                set: { model.setTypeSort($0, for: destination) }))
                                .fixedSize()
                                .accessibilityLabel(destination.title + "排序")
                                .accessibilityIdentifier("browse-type-sort")
                                .help("按名称或年份排列。当前分类和在此列表查找使用相同顺序。")
                                .disabled(model.isToolbarRefreshing)
                                .background(SeatSidebarGeometry(id: "browse-type-sort"))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                }

                if let error {
                    VStack(alignment: .leading, spacing: 10) {
                        let fallback = isContinuing ? "更新失败，显示上次的观看记录" : "更新失败，显示上次的内容"
                        Label(complete && !items.isEmpty ? fallback : "内容未能完整读取", systemImage: "exclamationmark.circle")
                            .font(.headline).foregroundStyle(browseAppearance.warningText)
                        Text(error).font(.system(size: 12)).foregroundStyle(browseCaption)
                        Button("重新读取") { if local { model.refresh() } else { model.refreshServerBrowse() } }
                            .buttonStyle(.link).disabled(loading || model.userStateBusy)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                        .background(BrowseViewProbe(identifier: "server-browse-state-\(destination.rawValue)-error"))
                }

                if items.isEmpty && loading {
                    loadingGrid(continuing: isContinuing, label: "正在读取\(destination.title)",
                                identifier: "server-browse-state-\(destination.rawValue)-loading")
                } else if items.isEmpty && error == nil && (complete || model.connection?.libraryIDs.isEmpty == true) {
                    browseListEmptyState(destination)
                        .background(BrowseViewProbe(identifier: "server-browse-state-\(destination.rawValue)-empty"))
                } else if !items.isEmpty {
                    LazyVGrid(columns: mode.columns(model.applicationPreferences.posterSize, continuing: isContinuing),
                              alignment: .leading, spacing: mode.rowSpacing) {
                        if overview {
                            favoriteSections(retained?.favoriteGroups ?? model.favoriteGroups, mode: mode,
                                             kind: "server-favorites", loadArtworkOn: .favorites)
                        } else {
                            browseCards(seriesGrid?.posters ?? items, destination: destination, mode: mode, seriesGrid: seriesGrid)
                        }
                    }
                    .shelfRefreshGrid()
                    .background(BrowseViewProbe(identifier: "server-browse-grid-\(destination.rawValue)"))
                }
            }.padding(.horizontal, 24).padding(.bottom, 24).padding(.top, showSummary ? 24 : 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    BrowseScrollRestoration(memory: scrollMemory, scope: "server|\(scope)",
                        isReady: { !(local ? libraryRecentPending : model.serverBrowseContentPending) && !model.isToolbarRefreshing },
                        isVisible: { model.page == destination.rawValue && model.detail == nil })
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                    BrowseViewProbe(identifier: "server-browse-scroll-probe-\(destination.rawValue)")
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                }
        }.accessibilityIdentifier("server-\(destination.rawValue)-scroll")
    }

    private func favoriteSections(_ groups: [SearchPresentation.Group], mode: MediaDisplayMode, kind: String,
                                  loadArtworkOn: BrowseDestination? = nil) -> some View {
        ForEach(groups, id: \.title) { group in
            Section {
                browseCards(group.items, destination: .favorites, mode: mode, kind: kind, loadArtworkOn: loadArtworkOn)
            } header: {
                HStack(spacing: 12) {
                    let title = "收藏的" + group.title
                    Text(title).font(.title3.bold()).shelfRefreshRegion()
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityValue("\(group.items.count) 项")
                        .background(BrowseViewProbe(identifier: "favorites-heading-\(group.title)"))
                    if kind == "server-favorites", model.serverBrowseContentPending,
                       group.category == groups.first?.category {
                        ProgressView().controlSize(.mini).accessibilityLabel("正在读取收藏")
                    }
                    Spacer(minLength: 0)
                    if kind == "server-favorites" {
                        Button {
                            navigateBetweenLevels {
                                model.navigate(to: "favorites", level: .favorites(group.category))
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("查看全部")
                                Image(systemName: "chevron.forward").font(.caption.bold())
                            }
                        }
                        .buttonStyle(.plain).foregroundStyle(browseCaption)
                        .accessibilityLabel("查看全部" + title)
                        .accessibilityIdentifier("favorites-all-" + group.category.rawValue)
                    }
                }.frame(maxWidth: .infinity)
            }
        }
    }

    private func browseCards(_ items: [MediaItem], destination: BrowseDestination, mode: MediaDisplayMode,
                             kind: String? = nil, seriesGrid: SeriesPosterGrid? = nil, loadArtworkOn: BrowseDestination? = nil) -> some View {
        ForEach(items) { item in
            Group {
                if let seriesGrid, let seasons = seriesGrid.seasonsByPosterID[item.id] {
                    SeriesSeasonButton(model: model, poster: item, seasons: seasons, gridID: seriesGrid.id, caption: browseCaption)
                        .id(seriesGrid.id)
                } else if destination == .continuing {
                    ContinueCard(model: model, item: item, kind: "server-\(destination.rawValue)-continue",
                                 appearance: browseAppearance)
                } else {
                    DetailEntryButton(model: model, item: item, kind: kind ?? "server-\(destination.rawValue)") {
                        MovieCard(model: model, item: item, mode: mode, caption: browseCaption, loadArtworkOn: loadArtworkOn)
                    }
                }
            }
            .id(item.id)
            .background {
                if item.id == items.last?.id {
                    BrowseViewProbe(identifier: "server-browse-last-item-\(destination.rawValue)-\(item.id)")
                }
            }
        }
    }

    @ViewBuilder
    private func browseListEmptyState(_ destination: BrowseDestination) -> some View {
        if destination == .libraryRecent ? model.selectedLibrary == nil : model.serverBrowseLibraryIDs.isEmpty {
            noAvailableLibraries
        } else if destination == .favorites {
            emptyState(icon: "heart", title: "暂无收藏", text: model.connection?.compatibilityMode == true
                ? "在电影或剧集详情中添加的收藏会显示在这里。" : "在电影、剧集或单集详情中添加的收藏会显示在这里。")
        } else if destination == .continuing {
            emptyState(icon: "play.circle", title: "暂无续看记录", text: "有未看完的内容后，会在这里显示。")
        } else if destination == .recent || destination == .libraryRecent {
            emptyState(icon: "calendar", title: "暂无最近添加内容", text: "服务器提供添加时间后，内容会按时间从新到旧排列。")
        } else {
            emptyState(icon: "rectangle.stack", title: "暂无此类内容", text: "当前已选片库中没有此类型的内容。")
        }
    }

    private var noAvailableLibraries: some View {
        VStack(spacing: 12) {
            emptyState(icon: "rectangle.stack", title: "还没有可浏览的片库", text: "此连接未选择片库，或服务器尚未建立片库。可重新登录后调整选择。")
            Button("选择片库") { model.reauthenticate = model.connection; model.showLogin = true }
        }
    }

    private var libraryFilters: some View {
        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14, alignment: .leading)], alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    filterLabel("年份")
                    Picker("年份", selection: $model.filterYear) {
                        Text("全部年份").tag(Int?.none)
                        ForEach(selectableYears, id: \.self) { year in
                            Text(String(year)).tag(Optional(year))
                        }
                    }.labelsHidden().accessibilityLabel("年份筛选")
                        .accessibilityIdentifier("library-year-filter")
                        .help("按影片或剧集的发行年份筛选")
                }
                VStack(alignment: .leading, spacing: 6) {
                    filterLabel("类型")
                    Picker("类型", selection: $model.filterGenre) {
                        Text("全部类型").tag(String?.none)
                        ForEach(selectableGenres, id: \.self) { genre in
                            Text(genre).tag(Optional(genre))
                        }
                    }.labelsHidden().accessibilityLabel("类型筛选")
                        .accessibilityIdentifier("library-genre-filter")
                        .help("按服务器提供的题材分类筛选，例如剧情、动作或喜剧")
                }
                VStack(alignment: .leading, spacing: 6) {
                    filterLabel("观看状态")
                    Picker("观看状态", selection: $model.watchFilter) {
                        Text("全部状态").tag(LibraryWatchFilter.all)
                        Text("已看").tag(LibraryWatchFilter.watched)
                        Text("未看").tag(LibraryWatchFilter.unwatched)
                    }.labelsHidden().accessibilityLabel("观看状态筛选")
                        .accessibilityIdentifier("library-watch-filter")
                        .help("按服务器记录的已看或未看状态筛选")
                }
                VStack(alignment: .leading, spacing: 6) {
                    filterLabel("排序")
                    orderPicker(Binding(get: { model.libraryGridSort }, set: { model.sortOrder = $0 }))
                        .accessibilityLabel("片库排序")
                        .accessibilityIdentifier("library-sort-order")
                        .help("对当前片库的全部匹配结果排序，没有年份的内容排在最后")
                }
                if model.connection?.kind.supportsFavorites != false {
                    VStack(alignment: .leading, spacing: 6) {
                        filterLabel("收藏")
                        Toggle("只看收藏", isOn: $model.favoritesOnly)
                            .toggleStyle(.checkbox)
                            .accessibilityLabel("收藏筛选")
                            .accessibilityIdentifier("library-favorites-filter")
                            .help("只显示当前片库中已在服务器收藏的内容，可与其他筛选条件组合使用")
                    }
                }
            }
        }
        .padding(14).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 11))
    }

    private func filterLabel(_ title: String) -> some View {
        Text(title).font(.system(size: 11)).foregroundStyle(browseCaption)
    }

    private var selectableYears: [Int] {
        var years = model.libraryGridFacets.years
        if let selected = model.filterYear, !years.contains(selected) { years.append(selected) }
        return years.sorted(by: >)
    }

    private var selectableGenres: [String] {
        var genres = model.libraryGridFacets.genres
        if let selected = model.filterGenre, !genres.contains(selected) { genres.append(selected) }
        return genres.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var catalogStatus: some View { catalogStatusRow(caption: nil) }

    private func catalogStatusRow(caption: Color?) -> some View {
        let preview = caption == nil && model.showsLibraryPreview
        let complete = model.catalogComplete || preview
        return HStack(alignment: .center, spacing: 9) {
            if model.catalogLoading && !preview {
                ProgressView().controlSize(.small)
            } else if preview {
                Image(systemName: "square.grid.2x2").foregroundStyle(browseCaption)
            } else {
                Image(systemName: complete ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(complete ? caption ?? browseCaption : browseAppearance.warningText)
            }
            Text(caption == nil && complete ? libraryResultCount : model.catalogStatus)
                .font(.system(size: 12)).foregroundStyle(caption ?? browseCaption)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-catalog-status")
            Spacer(minLength: 8)
            if model.catalogFailed && (!preview || model.presentedError != nil) {
                Button("重新读取片库") { model.refreshFromToolbar() }
                    .buttonStyle(.link).font(.system(size: 11))
                    .disabled(model.catalogLoading)
                    .help("重新读取当前片库的全部内容，完成后获得完整的搜索和筛选结果")
            }
        }
    }

    private var libraryResultCount: String {
        let count = model.libraryGridItems.count
        if model.catalogComplete || model.showsLibraryPreview {
            return model.hasActiveFilters ? "\(count) 项匹配 · 共 \(model.libraryGridCount) 项" : "共 \(count) 项"
        }
        return model.catalogStatus
    }

    @ViewBuilder
    private var libraryEmptyState: some View {
        if model.catalogComplete || model.showsLibraryPreview {
            emptyState(icon: "film", title: model.hasActiveFilters ? "没有匹配内容" : "片库中暂无内容",
                       text: model.hasActiveFilters ? "试试其他关键词、清除筛选或切换片库。" : "可切换片库，或在服务器添加媒体后刷新。")
        } else {
            emptyState(icon: "exclamationmark.circle", title: "片库尚未读取完整",
                       text: "目前已读取的内容中暂无匹配项。请重新读取片库后查看最终结果。")
        }
    }

    private var servers: some View {
        let connections = model.saved.connections
        let titles = model.serverTitles
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("媒体服务器").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { model.reauthenticate = nil; model.showLogin = true } label: {
                        Label("添加服务器", systemImage: "plus")
                    }
                    .controlSize(.large).accessibilityIdentifier("servers-add")
                }
                if connections.isEmpty {
                    emptyState(icon: "server.rack", title: "尚未添加服务器", text: "添加媒体服务器后，可以在这里切换账号和选择片库。")
                } else {
                    VStack(spacing: 0) {
                        ForEach(connections) { connection in
                            if connection.id != connections.first?.id { Divider().padding(.leading, 74) }
                            serverRow(connection, title: titles[connection.id] ?? connection.name)
                        }
                    }
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .frame(maxWidth: 880, alignment: .leading)
            .padding(24).frame(maxWidth: .infinity)
        }
    }

    private func serverRow(_ connection: ServerConnection, title: String) -> some View {
        let current = model.connection?.id == connection.id
        return HStack(spacing: 14) {
            serverIcon(connection.kind, size: 42).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                        .lineLimit(2).truncationMode(.middle).accessibilityLabel(title).help(title)
                        .background(SeatSidebarGeometry(id: "server-name-\(connection.id)"))
                    if current {
                        Label("当前", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium)).foregroundStyle(browseAppearance.accentText).fixedSize()
                    }
                }
                Text("\(connection.kind.name) · \(connection.username) · \(connection.libraryIDs.count) 个片库")
                Text(connection.baseURL.absoluteString).textSelection(.enabled)
                if connection.directPlayOnly {
                    Text(connection.kind == .plex ? "仅支持原片直放" : "兼容接口 · 仅支持原片直放")
                        .foregroundStyle(browseAppearance.accentText)
                }
                if let pin = connection.certificatePin {
                    Label("使用你确认的自定义证书", systemImage: "lock.trianglebadge.exclamationmark")
                        .foregroundStyle(browseAppearance.warningText)
                    Text("SHA-256  " + pin.sha256Fingerprint).font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout).foregroundStyle(browseCaption)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("打开") {
                if current { model.navigate(to: "home") }
                else { model.switchConnection(connection.id) }
            }
            .accessibilityLabel("打开服务器，\(title)")
            ContentOverflowMenu(name: "更多服务器操作，\(title)", side: 28) {
                Button("重新登录 / 选择媒体库") { model.reauthenticate = connection; model.showLogin = true }
                if connection.certificatePin != nil {
                    Button("撤销证书信任…", role: .destructive) { revokingTrust = connection }
                }
                Button("解除连接…", role: .destructive) { removing = connection }
            }
        }
        .padding(18)
        .shelfRefreshRegion(cornerRadius: 10)
    }
}

private extension SeatRootView {
    func sectionTitle(_ title: String, caption: Color? = nil, subtitle: String) -> some View {
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.system(size: 18, weight: .semibold)).shelfRefreshRegion()
            Text(subtitle).font(.system(size: 11)).foregroundStyle(caption ?? browseCaption)
        }
    }

    func emptyState(icon: String, title: String, text: String, caption: Color? = nil) -> some View {
        return VStack(spacing: 13) {
            Image(systemName: icon).font(.system(size: 34, weight: .light)).foregroundStyle(caption ?? browseCaption)
            Text(title).font(.system(size: 17, weight: .medium)).shelfRefreshRegion()
            Text(text).font(.system(size: 12)).foregroundStyle(caption ?? browseCaption).multilineTextAlignment(.center).frame(maxWidth: 420)
        }.frame(maxWidth: .infinity).padding(.vertical, 75)
    }
}

private func serverIcon(_ kind: ServerKind, size: CGFloat) -> some View {
    Image(systemName: kind.symbol)
        .font(.system(size: size * 0.42, weight: .medium))
        .foregroundStyle(kind.tint.opacity(0.85))
        .frame(width: size, height: size)
        .background(kind.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
}

func durationText(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "00:00" }
    let value = Int(seconds), hours = value / 3600, minutes = value / 60 % 60
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, value % 60) : String(format: "%02d:%02d", minutes, value % 60)
}
