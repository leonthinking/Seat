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

extension View {
    /// A small backing follows the label and blends into the canvas as the poster fades.
    @ViewBuilder
    func posterCaptionBacking(_ isEnabled: Bool) -> some View {
        if isEnabled {
            self.foregroundStyle(.white)
                .background {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(SeatStyle.background.opacity(0.82))
                        .padding(.horizontal, -3).padding(.vertical, -1)
                        .allowsHitTesting(false)
                }
        } else {
            self
        }
    }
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
    var tracksOpenDivider = false
}

/// Keep menu state current without rebuilding all browse routes on a toggle.
private struct NavigationCommandsModifier: ViewModifier {
    let actions: @MainActor () -> SeatNavigationActions

    func body(content: Content) -> some View {
        content.focusedSceneValue(\.seatNavigationActions, actions())
    }
}

struct SeatRootView: View {
    @ObservedObject var model: ApplicationModel
    @State private var removing: ServerConnection?
    @State private var initialLoginSource: ServerLoginSource = .emby
    @State private var revokingTrust: ServerConnection?
    @State private var filtersExpanded = false
    @StateObject private var scrollMemory = BrowseScrollMemory()
    @StateObject private var navigation = SeatNavigation()
    @StateObject private var detailPresentation = DetailPresentation()
    @State private var heroEntrance: UUID?
    @State private var homeArtwork: HomeArtworkSnapshot?
    @State private var movingSidebarTone: DetailArtworkTone?
    @State private var detailToolbarStyle: ArtworkToolbarStyle?
    @State private var scrolledDetailID: String?
    @StateObject private var libraryKeyboard = LibraryKeyboardNavigation()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var toolbarFocused: Bool
    @State private var leadingHovered = false
    @State private var libraryPickerHovered = false
    @State private var trailingHovered = false
    @FocusState private var searchFocused: Bool
    @State private var navigationGeometry = BrowseNavigationGeometry()
    @State private var rootBounds = CGRect.zero
    @State private var navigationError: String?
    @State private var searchRecommendationOffset = 0
    private var searchPage: BrowseDestination? {
        BrowseDestination(rawValue: model.page).flatMap { $0.isSearch ? $0 : nil }
    }
    private var sidebarCollapsed: Bool { model.sidebarPreferences.sidebarCollapsed }
    private var detailContext: String {
        var parts = [model.page, libraryScrollScope]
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
    private var browseScope: String { "\(model.connection?.id.uuidString ?? "")|\(model.selectedLibraryID)" }
    private var homeAtmosphereIsVisible: Bool {
        model.page == "home" && model.detail == nil && model.applicationPreferences.showHomeRecommendations
            && !model.homeRecommendations.isEmpty
    }
    private var windowPalette: WindowArtworkPalette? {
        !reduceTransparency && contrast != .increased ? model.windowPalette : nil
    }
    private var followsHomeArtwork: Bool {
        homeAtmosphereIsVisible && !model.isToolbarRefreshing && !reduceMotion &&
            !reduceTransparency && contrast != .increased && model.canBrowseCurrentMedia
    }
    private var sidebarTone: DetailArtworkTone {
        let field = windowPalette?.sidebarField
        if !reduceMotion, field != nil || followsHomeArtwork, let movingSidebarTone { return movingSidebarTone }
        return field?.tone ?? .neutral
    }

    @ViewBuilder
    private func sidebarWash(_ artwork: HomeShelfArtwork, retained: HomeSidebarField?,
                             viewport: HomeSidebarViewport) -> some View {
        // Keep this blend mounted when a recommendation becomes a detail.
        // Only a visible carousel may preview an uncommitted selection.
        let followsSlide = followsHomeArtwork && artwork.sidebarVisible
        if !reduceMotion && (retained != nil || followsSlide) {
            let request = HomeSidebarRequest(retained: retained,
                incoming: followsSlide ? validHomeArtwork(artwork.incoming)?.sidebarField : nil,
                moving: followsSlide && artwork.movesSidebar, selectionID: followsSlide ? artwork.sidebarSelection : nil)
            HomeSidebarWash(request: request, viewport: viewport,
                            detailBackground: windowPalette?.source == .detail ? windowPalette?.field : nil,
                            inkChanged: { movingSidebarTone = $0 })
                .id(HomeArtworkScope(model: model)).id(model.windowArtworkRevision)
                .transition(.identity)
        } else if let retained {
            HomeSidebarBlend(dissolve: HomeSidebarDissolve(retained: retained),
                             viewport: viewport, progress: 0, inkChanged: { _ in })
        }
    }

    private var toolbarOverBrowseArtwork: Bool {
        model.detail == nil && (homeAtmosphereIsVisible || windowPalette != nil)
    }
    private var hasBrowsePoster: Bool { windowPalette != nil }
    private var homeHasLibrarySection: Bool {
        !model.libraries.isEmpty || (model.libraryListPending && model.connection?.libraryIDs.isEmpty == false)
    }
    private var homeHasHero: Bool {
        model.applicationPreferences.showHomeRecommendations &&
            (!model.homeRecommendations.isEmpty || (homeHasLibrarySection && model.catalogContentPending && model.canBrowseCurrentMedia))
    }
    private var libraryScrollScope: String {
        String(reflecting: [browseScope, model.query, model.filterYear.map(String.init) ?? "", model.filterGenre ?? "",
                           String(describing: model.watchFilter), String(model.favoritesOnly), String(describing: model.sortOrder)])
    }
    private var libraryKeyboardScope: String { String(reflecting: HomeArtworkScope(model: model)) + libraryScrollScope }
    private var libraryIDs: [String] { model.displayedItems.map(\.id) }

    @MainActor init(model: ApplicationModel, scrollMemory: BrowseScrollMemory? = nil,
                    navigation: SeatNavigation? = nil, detailPresentation: DetailPresentation? = nil) {
        self.model = model
        _scrollMemory = StateObject(wrappedValue: scrollMemory ?? BrowseScrollMemory())
        _navigation = StateObject(wrappedValue: navigation ?? SeatNavigation())
        _detailPresentation = StateObject(wrappedValue: detailPresentation ?? DetailPresentation())
    }

    private var rootLayout: some View {
        let preview = detailHeroPreview
        let toolbarStyle = currentToolbarStyle(preview: preview)
        let returningToHero = model.page == "home" && model.detail == nil && detailPresentation.motion.stationary
        let keepHomeOpaque = detailPresentation.isTransitioning && (preview != nil || returningToHero)
        return GeometryReader { geometry in
        // AppKit can resolve its own appearance inside split items. Pass the
        // window's accessibility settings to both panes before that boundary.
        SeatSidebarSplit(model: model, availableWidth: geometry.size.width,
            appearance: .init(reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased,
                              reduceMotion: reduceMotion, tone: sidebarTone),
            onError: { navigationError = $0 }) {
            VStack(spacing: 0) {
                if let error = model.errorMessage { errorBanner(error).padding(.top, SeatSidebarMetrics.titlebarHeight) }
                ZStack {
                    // Keep the browse surfaces mounted while a detail is open. Their scroll
                    // views, focus and local presentation state belong to the browse route.
                    if model.connection != nil {
                        homeContent
                            .padding(pageInsets(immersive: homeHasHero))
                            .background {
                                if !homeHasHero && hasBrowsePoster { homeReadingGradient }
                            }
                            .id(model.connection?.id)
                            .browseVisibility(model.page == "home" && model.detail == nil,
                                              keepOpaque: keepHomeOpaque)
                        libraryContent
                            .padding(pageInsets())
                            .id("\(model.connection!.id)|\(model.selectedLibraryID)")
                            .browseVisibility(model.page == "library" && model.detail == nil)
                        if let searchPage {
                            searchContent(searchPage)
                                .padding(pageInsets())
                                .id("\(model.connection!.id)|\(searchPage.rawValue)")
                                .browseVisibility(model.detail == nil)
                        } else if let destination = BrowseDestination(rawValue: model.page),
                                  destination.isServerBrowse || destination == .libraryRecent {
                            serverBrowseContent(destination)
                                .padding(pageInsets())
                                .id("\(model.connection!.id)|\(destination.rawValue)")
                                .browseVisibility(model.detail == nil)
                        }
                    } else {
                        welcome.padding(pageInsets()).browseVisibility(model.page != "servers")
                    }
                    if model.page == "servers" { servers.padding(pageInsets()) }
                    if model.page != "servers", let item = model.detail {
                        DetailArtworkHost(model: model, item: item, preview: preview, policyOverride: HomeAtmospherePolicy(
                            reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased,
                            reduceMotion: reduceMotion)) { artwork in
                            MediaDetailView(model: model, item: item, artwork: artwork, scrollMemory: scrollMemory,
                                            presentationScope: HomeArtworkScope(model: model))
                                .environment(\.detailArtworkAppearance, artwork.appearance)
                                .environment(\.colorScheme, artwork.appearance.isLight ? .light : .dark)
                                .tint(artwork.appearance.accentText)
                                .background {
                                    if artwork.appearance.hasArtwork || windowPalette == nil { artwork.background }
                                }
                                .preference(key: DetailToolbarStyleKey.self, value: model.detail?.id == item.id
                                    ? ArtworkToolbarStyle(itemID: item.id, appearance: artwork.appearance) : nil)
                        }
                            .id(String(reflecting: HomeArtworkScope(model: model)) + "|" + item.id)
                            .transition(detailPresentation.motion.transition)
                            .zIndex(2)
                    }
                }
                .clipped()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(ToolbarRefreshCover(model: model, usesWindowPalette: windowPalette != nil))
            .background(SeatSidebarGeometry(id: "content"))
        }
        .overlayPreferenceValue(SidebarEdgeAnchor.self) { sidebar in
            GeometryReader { window in
                let paneWidth = sidebar.map { max(0, window[$0].minX) } ?? 0
                ZStack(alignment: .topLeading) {
                    Color.clear.frame(width: paneWidth, height: window.size.height)
                        .background(SeatSidebarGeometry(id: "sidebar-pane"))
                        .allowsHitTesting(false).accessibilityHidden(true)
                    toolbar(paneWidth: paneWidth, windowSize: window.size, style: toolbarStyle)
                }
            }
        }
        .background { Color.clear.preference(key: NavigationLayoutKey.self, value: geometry.frame(in: .global)) }
        }
    }

    private func pageInsets(immersive: Bool = false) -> EdgeInsets {
        EdgeInsets(top: immersive || model.errorMessage != nil ? 0 : SeatSidebarMetrics.titlebarHeight,
                   leading: 0, bottom: immersive ? 0 : 12, trailing: immersive ? 0 : 12)
    }

    private var navigationContent: some View {
        rootLayout
        .ignoresSafeArea(.container, edges: .top)
        .onPreferenceChange(NavigationLayoutKey.self) { rootBounds = $0 }
        .onPreferenceChange(SeatSidebarFrameKey.self) { frames in
            guard let frame = frames["content"], frame != navigationGeometry.contentFrame else { return }
            let previous = presentationBounds
            navigationGeometry.contentFrame = frame
            if presentationBounds != previous { synchronizeDetail() }
        }
        .onPreferenceChange(DetailSourceFrameKey.self) { navigationGeometry.sourceFrames = $0 }
        .onPreferenceChange(DetailToolbarStyleKey.self) { detailToolbarStyle = $0 }
        .onPreferenceChange(ScrolledDetailKey.self) { scrolledDetailID = $0 }
        .onPreferenceChange(DetailWindowPaletteKey.self) { palette in
            if let palette { model.acceptWindowPalette(palette) }
        }
        .environment(\.detailInteractionActions, DetailInteractionActions(open: openDetail, goBack: goBack, showSeries: showSeries))
        .environment(\.detailFocusContext, DetailFocusContext(request: detailPresentation.returnFocusRequest,
            consume: { sourceID in
                detailPresentation.consumeReturnFocus(sourceID: sourceID, scope: HomeArtworkScope(model: model),
                    context: detailContext, detailID: model.detail?.id, isVisible: navigationAllowed,
                    frame: navigationGeometry.sourceFrames[sourceID], viewport: presentationBounds)
            }, cancel: { detailPresentation.cancelReturnFocus() }))
        .modifier(NavigationCommandsModifier(actions: { navigationActions }))
        .onChange(of: HomeArtworkScope(model: model)) { _, _ in navigation.invalidateIfObsolete(model: model); synchronizeDetail() }
        .onChange(of: libraryKeyboardScope) { _, _ in reconcileLibraryKeyboard() }
        .onChange(of: libraryIDs) { _, _ in reconcileLibraryKeyboard() }
        .onChange(of: model.catalogLoading) { _, _ in reconcileLibraryKeyboard() }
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
            // Only a real hero press has an animation completion. Other
            // entrances and programmatic preparations keep their own timer.
            guard token != heroEntrance else { return }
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
        let retained = windowPalette?.sidebarField
        navigationContent
        .transformPreference(HomeArtworkPreferenceKey.self) { artwork in
            if !homeAtmosphereIsVisible || model.isToolbarRefreshing || reduceTransparency || contrast == .increased {
                artwork = nil
            }
        }
        .onPreferenceChange(HomeArtworkPreferenceKey.self) { artwork in
            if let artwork { model.acceptHomeWindowPalette(artwork) }
        }
        .backgroundPreferenceValue(HomeShelfArtworkKey.self) { artwork in
            ZStack {
                HomeAtmosphereBackground(blurredBackground: windowPalette?.field)
                // The native split item can start below the title bar. Use
                // only its divider position and paint in window coordinates,
                // under the traffic lights as well as the navigation rows.
                // A missing first poster has no palette. Mount the neutral
                // surface at the first slide, not on an ordinary initial load.
                let firstSlide = artwork.sidebarVisible && artwork.sidebarSelection != nil &&
                    followsHomeArtwork && HomeArtworkScope(model: model) != nil
                if windowPalette != nil || firstSlide, let anchor = artwork.contentBounds {
                    GeometryReader { window in
                        let width = min(window.size.width, max(0, window[anchor].minX))
                        if width > 0 {
                            let viewport = HomeSidebarViewport(windowSize: window.size, width: width)
                            sidebarWash(artwork, retained: retained, viewport: viewport)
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
            ServerLoginView(model: model, existing: model.reauthenticate, initialSource: initialLoginSource)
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

    private var navigationActions: SeatNavigationActions {
        let compact = rootBounds.width > 0 && rootBounds.width < SidebarLayout.rightContentMin + SidebarLayout.minWidth
        return .init(canRefresh: navigationAllowed && model.connection != nil && !model.userStateBusy && !model.isToolbarRefreshing,
              refresh: model.refreshFromToolbar, canSearch: navigation.canSearch(model: model), canGoBack: navigationAllowed && model.canNavigateBack,
              canGoForward: navigationAllowed && model.canNavigateForward,
              canToggleSidebar: navigationAllowed && !compact, sidebarVisible: !sidebarCollapsed && !compact,
              search: requestSearch, goBack: goBack, goForward: goForward, toggleSidebar: toggleSidebar)
    }

    private func requestSearch() {
        detailPresentation.cancelReturnFocus()
        libraryKeyboard.invalidatePendingFocus()
        _ = navigation.requestSearch(model: model)
    }

    private func reconcileLibraryKeyboard() {
        libraryKeyboard.reconcile(ids: libraryIDs, scope: libraryKeyboardScope, isLoading: model.catalogLoading || model.loading)
    }

    private func moveLibrarySelection(_ delta: Int) {
        guard navigationAllowed, model.page == "library", model.detail == nil, !libraryIDs.isEmpty else { return }
        searchFocused = false
        detailPresentation.cancelReturnFocus()
        libraryKeyboard.move(delta: delta, ids: libraryIDs, scope: libraryKeyboardScope)
    }

    private func moveLibrarySelection(_ direction: MoveCommandDirection) {
        let columns = max(1, Int((max(0, navigationGeometry.contentFrame.width - 12 - 48) + 18)
            / (model.applicationPreferences.posterSize.gridMinimum + 18)))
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
        let token = detailPresentation.prepareOpen(itemID: item.id, from: model.detail?.id, sourceID: sourceID,
            scope: HomeArtworkScope(model: model), context: detailContext, sourceFrame: navigationGeometry.sourceFrames[sourceID],
            bounds: presentationBounds, reduceMotion: reduceMotion, restoreFocus: keyboardOrigin)
        let motion = detailPresentation.motion
        guard motion.stationary else {
            withAnimation(motion.animation) { model.showDetail(item, fromHero: detailPresentation.openedFromHero) }
            return
        }
        // Layout can delay the first frame. Keep the underlying picture
        // opaque until the last rendered frame, not just the nominal duration.
        heroEntrance = token
        withAnimation(motion.animation, completionCriteria: .removed) {
            model.showDetail(item, fromHero: true)
        } completion: {
            guard heroEntrance == token else { return }
            heroEntrance = nil
            detailPresentation.finish(generation: token)
        }
    }

    private func goBack() {
        guard navigationAllowed, model.canNavigateBack else { return }
        navigation.invalidate()
        guard let currentID = model.detail?.id else { model.navigateBack(); return }
        detailPresentation.prepareBack(from: currentID, to: model.backNavigationDetailID,
            scope: HomeArtworkScope(model: model), context: detailContext, sourceFrames: navigationGeometry.sourceFrames,
            bounds: presentationBounds, reduceMotion: reduceMotion)
        withAnimation(detailPresentation.motion.animation) { model.navigateBack() }
    }

    private func goForward() {
        guard navigationAllowed, model.canNavigateForward else { return }
        navigation.invalidate()
        detailPresentation.cancelReturnFocus()
        model.navigateForward()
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
    // The controls overlay the current picture. The sidebar can intentionally
    // keep the last opened film's palette when returning to the same banner.
    private func currentToolbarStyle(preview: HomeArtworkSnapshot?) -> ArtworkToolbarStyle? {
        if let detail = model.detail {
            if detailToolbarStyle?.itemID == detail.id { return detailToolbarStyle }
            // A preference from the newly mounted detail arrives one layout
            // later. Its first toolbar should already match the visible hero.
            return preview.map { ArtworkToolbarStyle(itemID: detail.id, appearance: $0.homeAppearance) }
        }
        guard homeAtmosphereIsVisible, let artwork = validHomeArtwork(homeArtwork) else { return nil }
        return ArtworkToolbarStyle(itemID: artwork.itemID, appearance: artwork.homeAppearance)
    }

    private var toolbarTitle: String {
        if let item = model.detail { return item.name }
        guard let route = BrowseDestination(rawValue: model.page) else { return "" }
        if route.isLibraryList, let library = model.selectedLibrary {
            let title = model.libraryTitle(library)
            return route == .libraryRecent ? "最近添加 · \(title)" : "片库 · \(title)"
        }
        return route.title
    }

    private func toolbar(paneWidth: CGFloat, windowSize: CGSize, style: ArtworkToolbarStyle?) -> some View {
        // Preserve the history buttons and a usable search field on compact displays.
        let windowWidth = windowSize.width
        let leadingInset: CGFloat = 94
        let sourceLimit = min(200, max(80, windowWidth / 2 - leadingInset - 220))
        let expandedWidth = SidebarLayout.effectiveWidth(preferredWidth: model.sidebarPreferences.sidebarWidth,
                                                        availableWidth: windowWidth)
        let leading = SidebarToolbarLeadingLayout(paneWidth: paneWidth, expandedPaneWidth: expandedWidth,
                                                 leadingInset: leadingInset, collapsed: sidebarCollapsed,
                                                 trackingOpenDivider: navigationGeometry.tracksOpenDivider)
        let lightArtwork = style?.isLight == true
        let toolbarTint = style?.tint ?? Color.black.opacity(0.8)
        let protectsControls = homeAtmosphereIsVisible || (model.detail != nil && scrolledDetailID == nil)
        let toggleOverArtwork = paneWidth < leadingInset + 18
        return HStack(spacing: 12) {
            leading {
                SeatSidebarToggle(collapsed: sidebarCollapsed || expandedWidth == 0, toggle: toggleSidebar)
                    .disabled(expandedWidth == 0)
                    .environment(\.colorScheme, (toggleOverArtwork ? lightArtwork : sidebarTone == .light) ? .light : .dark)
                    .background {
                        if protectsControls && toggleOverArtwork { ToolbarTitleBacking(tint: toolbarTint) }
                    }
                    .focused($toolbarFocused)
                HStack(spacing: 8) {
                    if model.connection != nil, windowWidth >= 720 {
                        ToolbarSourcePicker(model: model, maxWidth: sourceLimit)
                            .focused($toolbarFocused)
                            .background {
                                if protectsControls { ToolbarTitleBacking(tint: toolbarTint) }
                                if leading.sourceIsAvailable { SeatSidebarGeometry(id: "toolbar-source") }
                            }
                    }
                    ToolbarGoMenu(model: model, includesServers: windowWidth < 720)
                        .focused($toolbarFocused)
                        .background {
                            if protectsControls { ToolbarTitleBacking(tint: toolbarTint) }
                            if leading.sourceIsAvailable { SeatSidebarGeometry(id: "toolbar-go") }
                        }
                }
                .opacity(leading.sourceReveal)
                .disabled(!leading.sourceIsAvailable)
                .allowsHitTesting(leading.sourceIsAvailable)
                .accessibilityHidden(!leading.sourceIsAvailable)
            }
            .clipped()
            .onHover { leadingHovered = $0 }
            // Divider drags keep the source hidden and follow the user's width
            // before AppKit commits the new preference on mouse-up.
            .onChange(of: sidebarCollapsed, initial: true) { _, collapsed in
                if collapsed { navigationGeometry.tracksOpenDivider = false }
            }
            .onChange(of: !sidebarCollapsed && abs(paneWidth - expandedWidth) < 0.5, initial: true) { _, atOpenEdge in
                if atOpenEdge { navigationGeometry.tracksOpenDivider = true }
            }

            if model.canNavigateBack || model.canNavigateForward {
                historyControls
                    .background {
                        if protectsControls { ToolbarTitleBacking(tint: toolbarTint) }
                    }
            }
            if !showsSearchToolbar {
                let title = toolbarTitle
                Text(title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel(title).help(title)
                    .foregroundStyle(.primary)
                    .shadow(color: model.detail != nil || toolbarOverBrowseArtwork
                            ? (lightArtwork ? Color.white : Color.black).opacity(0.5) : .clear, radius: 1.5)
                    .background {
                        // The artwork directly behind a title can have the opposite
                        // contrast to the field, even on a mostly light cover.
                        if protectsControls {
                            ToolbarTitleBacking(tint: toolbarTint)
                                .padding(.horizontal, -10).padding(.vertical, -10)
                        }
                    }
                    .background(SeatSidebarGeometry(id: "toolbar-title"))
            }
            if showsHomeLibraryPicker {
                HomeToolbarLibraryPicker(model: model, maxWidth: min(260, max(148, windowWidth - 600)))
                    .onHover { libraryPickerHovered = $0 }
                    .onDisappear { libraryPickerHovered = false }
                    .focused($toolbarFocused)
                    .background {
                        if protectsControls { ToolbarTitleBacking(tint: toolbarTint) }
                        SeatSidebarGeometry(id: "toolbar-library")
                    }
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if showsSearchToolbar {
                    searchToolbar
                } else {
                    let inlineSearch = model.page == "library" && model.detail == nil && model.connection != nil
                    ToolbarIconGroup {
                        toolbarButton("刷新媒体库", symbol: "arrow.clockwise", action: model.refreshFromToolbar)
                            .disabled(model.connection == nil || model.isToolbarRefreshing || model.userStateBusy)
                            .focused($toolbarFocused)
                            .help("刷新媒体库（⌘R）")
                            .accessibilityIdentifier("toolbar-refresh")
                            .background(SeatSidebarGeometry(id: "toolbar-refresh"))
                        if !inlineSearch {
                            toolbarButton(searchActionTitle, symbol: "magnifyingglass", action: requestSearch)
                                .disabled(!navigation.canSearch(model: model))
                                .focused($toolbarFocused)
                                .help(searchActionTitle + "（⌘F）")
                                .accessibilityIdentifier("toolbar-search")
                                .background(SeatSidebarGeometry(id: "toolbar-search"))
                        }
                    }
                    .background {
                        if protectsControls { ToolbarTitleBacking(tint: toolbarTint) }
                    }
                    if inlineSearch { librarySearchField }
                }
            }
            .onHover { trailingHovered = $0 }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity)
        // Center in the reserved row even when the compact system title bar
        // places the window buttons closer to the top than our controls fit.
        .frame(height: SeatSidebarMetrics.titlebarHeight)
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

    private var searchToolbar: some View {
        HStack(spacing: 9) {
            Picker("搜索范围", selection: Binding(get: { searchPage ?? .searchLibrary }, set: { model.navigate(to: $0.rawValue) })) {
                if model.searchSource != nil {
                    Text("在此列表查找").tag(BrowseDestination.searchList)
                }
                if model.hasSearchableLibrary || searchPage == .searchLibrary {
                    Text("搜索本库").tag(BrowseDestination.searchLibrary)
                }
                Text("本服务器已选片库").tag(BrowseDestination.searchServer)
            }
            .labelsHidden().pickerStyle(.menu).frame(width: 137)
            .accessibilityIdentifier("search-scope")
            .help("切换查找范围。搜索本库或本服务器已选片库时，使用普通目录，不套用列表筛选。")
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索", text: Binding(get: { model.searchDraft }, set: model.editSearchDraft))
                    .focused($searchFocused).textFieldStyle(.plain)
                    .onSubmit {
                        if model.submitSearchDraft() { searchFocused = false }
                    }
                    .accessibilityIdentifier("search-query")
                    .task(id: navigation.searchRequest?.id) {
                        guard let id = navigation.searchRequest?.id else { return }
                        await Task.yield()
                        if !Task.isCancelled, navigation.consumeSearchRequest(model: model, requestID: id) { searchFocused = true }
                    }
                if !model.searchDraft.isEmpty {
                    Button { model.editSearchDraft(""); searchFocused = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除搜索")
                }
            }
            .frame(minWidth: 75, idealWidth: 165, maxWidth: 174)
            .padding(.horizontal, 10).frame(height: 34)
            .modifier(ToolbarCapsuleBackground())
            Button("取消") { model.cancelSearch() }.keyboardShortcut(.cancelAction)
        }
    }

    private var historyControls: some View {
        ToolbarIconGroup {
            if model.canNavigateBack { historyBack }
            if model.canNavigateForward { historyForward }
        }
        .background(SeatSidebarGeometry(id: "toolbar-history"))
    }

    private var historyBack: some View {
        historyButton("后退", symbol: "chevron.backward", shortcut: "⌘[", action: goBack)
            .accessibilityIdentifier("toolbar-back")
    }

    private var historyForward: some View {
        historyButton("前进", symbol: "chevron.forward", shortcut: "⌘]", action: goForward)
            .accessibilityIdentifier("toolbar-forward")
    }

    private func historyButton(_ title: String, symbol: String, shortcut: String, action: @escaping () -> Void) -> some View {
        toolbarButton(title, symbol: symbol, action: action)
            .focused($toolbarFocused)
            .help("\(title)（\(shortcut)）")
    }

    private func toolbarButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            NavigationToolbarIcon(symbol: symbol)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .frame(width: 36, height: 36)
    }

    private var librarySearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(SeatChrome.secondaryText)
            TextField("在此列表查找", text: $model.query)
                .textFieldStyle(.plain).font(.system(size: 12)).onChange(of: model.query) { _, _ in model.searchChanged() }
                .accessibilityLabel("在当前片库的筛选结果中查找")
                .accessibilityIdentifier("library-search")
                .focused($searchFocused)
                .task(id: navigation.searchRequest?.id) {
                    guard let requestID = navigation.searchRequest?.id else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if navigation.consumeSearchRequest(model: model, requestID: requestID) { searchFocused = true }
                }
                .onSubmit { requestSearch() }
                .help("按片名逐词查找，回车或 ⌘F 保留当前筛选和排序")
            if !model.query.isEmpty {
                Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(SeatChrome.secondaryText)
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
        VStack(alignment: .leading, spacing: 24) {
            Spacer()
            SeatMark().frame(width: 72, height: 72)
            Text("好电影，\n在这里继续。").font(.system(size: 47, weight: .semibold)).lineSpacing(8)
            Text("连接你的媒体服务器，\n浏览媒体库、播放影片，并同步观看进度。")
                .font(.system(size: 14)).lineSpacing(8).foregroundStyle(SeatStyle.secondary)
            Button { model.showLogin = true } label: { Label("添加媒体服务器", systemImage: "plus").padding(.horizontal, 14).padding(.vertical, 7) }
                .buttonStyle(.borderedProminent)
            VStack(alignment: .leading, spacing: 9) {
                serverShortcuts([.emby, .jellyfin, .plex])
                serverShortcuts([.fnos, .zspace, .ugreen, .kinoflow])
            }.padding(.top, 4)
            Spacer()
            Text("仅呈现你已连接服务器中的真实媒体").font(.system(size: 10)).foregroundStyle(SeatStyle.secondary).padding(.bottom, 30)
        }.padding(.horizontal, 64).frame(maxWidth: .infinity, alignment: .leading)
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
              let item = model.detail, let preview = validHomeArtwork(homeArtwork),
              preview.itemID == item.id, let source = preview.original?.source,
              item.artworkSources(for: .detailBackdrop).contains(source) else { return nil }
        return preview
    }

    // This appearance belongs only to the mounted home. In particular it
    // doesn't replace a newer detail palette in the titlebar or the sidebar.
    private func validHomeArtwork(_ homeArtwork: HomeArtworkSnapshot?) -> HomeArtworkSnapshot? {
        guard !reduceTransparency, contrast != .increased, model.canBrowseCurrentMedia,
              model.applicationPreferences.showHomeRecommendations, let homeArtwork,
              homeArtwork.accessRevision == model.windowArtworkRevision,
              homeArtwork.matches(scope: HomeArtworkScope(model: model)),
              let item = model.homeRecommendations.first(where: { $0.id == homeArtwork.itemID }),
              homeArtwork.requestKey == MediaPoster.requestKey(model: model, item: item, role: .landscape,
                    requestWidth: 1600, libraryID: model.selectedLibraryID) else { return nil }
        return homeArtwork
    }

    // A retained window tint can be almost white. Protect the whole scrolling
    // surface once, leaving the tint visible at the top and in the sidebar.
    private var homeReadingGradient: some View {
        let shade = SeatStyle.background.opacity(0.72)
        return VStack(spacing: 0) {
            if model.errorMessage == nil {
                LinearGradient(colors: [.clear, shade], startPoint: .top, endPoint: .bottom)
                    .frame(height: SeatSidebarMetrics.titlebarHeight)
            }
            LinearGradient(colors: [shade, .clear], startPoint: .top, endPoint: .bottom)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private func homeCaption(_ appearance: DetailArtworkAppearance) -> Color {
        !homeHasHero && hasBrowsePoster ? SeatChrome.secondaryText : appearance.secondaryText
    }

    private var homeContent: some View {
        let appearance = validHomeArtwork(homeArtwork)?.homeAppearance ?? .neutral
        // A moving divider changes insets and the banner size. Keep shelf
        // construction outside that callback.
        let shelves = homeShelves(appearance)
        let libraryName = selectedLibraryTitle
        return GeometryReader { geometry in
            let contentInset: CGFloat = geometry.size.width < 760 ? 24 : 40
            let hero = FilmHeroLayout(viewport: geometry.size)
            let heroHeight = hero.homeHeight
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
                        .frame(height: heroHeight)
                        .padding(.horizontal, -contentInset).padding(.top, -24)
                    } else if homeHasLibrarySection {
                      HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("开始观看").font(.system(size: 30, weight: .semibold)).shelfRefreshRegion()
                            Text("接着上次的故事，或挑一部新的。").font(.system(size: 14)).foregroundStyle(SeatChrome.secondaryText)
                        }
                        Spacer()
                        if model.selectedLibrary != nil {
                            Button { model.navigate(to: "library") } label: {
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
                        let size = CGSize(width: geometry.size.width, height: heroHeight)
                        let fields = HomeShelfArtwork(outgoing: validHomeArtwork(artwork.outgoing),
                                                      incoming: validHomeArtwork(artwork.incoming), progress: artwork.progress)
                        HomeShelfWash(heroSize: size, canvasHeight: hero.canvasHeight, artwork: fields,
                                      inkChanged: { homeArtwork = $0 })
                            .onDisappear { homeArtwork = nil }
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
        return VStack(alignment: .leading, spacing: HomeHeroCarousel.continuingSpacing) {
            HStack {
                sectionTitle("继续观看", caption: caption, subtitle: scope)
                    .lineLimit(1).help(scope)
                Spacer()
                if model.libraries.count > 1 || !continuing.isEmpty {
                    Button(compatible ? "查看所有已选库的续看" : "查看全部续看") {
                        model.navigate(to: "continuing")
                    }
                    .buttonStyle(.plain).foregroundStyle(appearance.accentText)
                    .fixedSize()
                }
            }
            if !continuing.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 16) {
                        ForEach(continuing) { item in
                            ContinueCard(model: model, item: item, kind: "home-continue", appearance: appearance)
                                .frame(width: HomeHeroCarousel.continuingCardWidth)
                        }
                    }.padding(.bottom, 4)
                }.scrollIndicators(.hidden)
            } else if model.continuingContentPending && model.canBrowseCurrentMedia {
                ShelfRefreshSkeleton(.continuingRail)
                    .accessibilityRepresentation { Text("正在加载继续观看") }
            } else if !model.continuingContentFailed {
                Label("开始观看后，有播放进度的内容会显示在这里。", systemImage: "play.circle")
                    .foregroundStyle(caption).shelfRefreshRegion()
            }
            if model.continuingContentFailed {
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
        if homeHasLibrarySection {
            homeContinuingRail(appearance)
            if model.applicationPreferences.showRecentlyAdded { homeLibraryRail(appearance) }
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("我的片库", caption: caption, subtitle: model.libraries.count > 1 ? "\(model.libraries.count) 个" : "")
                if model.libraries.isEmpty {
                    ShelfRefreshSkeleton(.libraryTiles(count: model.connection?.libraryIDs.count ?? 0))
                        .accessibilityRepresentation { Text("正在加载片库") }
                } else if model.libraries.count == 1, let library = model.selectedLibrary {
                    Button {
                        model.navigate(to: "library", libraryID: library.id)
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
                } else {
                    let titles = model.libraryTitles
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
                        ForEach(model.libraries) { library in
                            let title = titles[library.id] ?? library.name
                            Button {
                                model.navigate(to: "library", libraryID: library.id)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: library.collectionType == "tvshows" ? "tv" : "film")
                                        .font(.system(size: 20)).foregroundStyle(appearance.accentText)
                                    Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(appearance.secondaryText)
                                }.padding(17).background(appearance.panelFill, in: RoundedRectangle(cornerRadius: 12)).shelfRefreshRegion(cornerRadius: 12)
                            }.buttonStyle(.plain).help("浏览 \(title)")
                        }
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
        let complete = model.catalogComplete && !model.catalogFailed && model.hasSearchableLibrary
        let recent = complete ? Array(model.browseItems(for: .libraryRecent).prefix(12)) : []
        let fallback = complete && recent.isEmpty
        let rail = fallback ? Array(model.items.prefix(12)) : recent
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                sectionTitle(fallback ? "浏览片库" : "最近添加", caption: caption, subtitle: libraryName)
                    .lineLimit(1).help(libraryName)
                Spacer()
                if complete {
                    Button(fallback ? "打开片库" : "查看本库全部") {
                        if fallback { model.navigate(to: "library") }
                        else { model.openLibraryRecent() }
                    }
                    .buttonStyle(.plain).foregroundStyle(appearance.accentText).fixedSize()
                }
            }
            if rail.isEmpty && model.catalogContentPending && model.canBrowseCurrentMedia {
                ShelfRefreshSkeleton(.posterRail, posterSize: model.applicationPreferences.posterSize)
                    .accessibilityRepresentation { Text("正在加载最近添加") }
            } else if rail.isEmpty && complete {
                Text("此片库暂无可展示的内容。")
                    .font(.system(size: 13)).foregroundStyle(caption).padding(.vertical, 20)
            } else if !rail.isEmpty {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 18) {
                        ForEach(rail) { item in
                            DetailEntryButton(model: model, item: item, kind: "home-recent") {
                                MovieCard(model: model, item: item, hasBrowsePoster: false, caption: caption)
                                    .frame(width: model.applicationPreferences.posterSize.homeWidth)
                            }
                        }
                    }.padding(.bottom, 6)
                }.scrollIndicators(.hidden)
            }
            if model.catalogFailed { catalogStatusRow(caption: caption).tint(appearance.accentText) }
            if fallback && !rail.isEmpty {
                Text("服务器未提供添加时间，这里按片库顺序展示。").font(.caption).foregroundStyle(caption)
            }
        }
    }

    private var libraryPicker: some View {
        let titles = model.libraryTitles
        return Picker("片库", selection: Binding(get: { model.selectedLibraryID }, set: { model.changeLibrary($0) })) {
            if model.selectedLibrary == nil { Text("选择片库").tag(model.selectedLibraryID) }
            ForEach(model.libraries) { Text(titles[$0.id] ?? $0.name).tag($0.id) }
        }.labelsHidden().frame(maxWidth: 190)
            .accessibilityLabel("当前片库").help("切换当前浏览的片库")
    }

    private var libraryHeading: some View {
        let title = model.selectedLibrary == nil ? "片库" : "片库 · " + selectedLibraryTitle
        let server = model.connection.map(model.serverTitle) ?? "当前服务器"
        return HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.system(size: 28, weight: .semibold)).lineLimit(1).truncationMode(.middle).help(title)
                    .posterCaptionBacking(hasBrowsePoster).shelfRefreshRegion()
                Text(server).lineLimit(1).truncationMode(.middle).help(server)
                    .font(.system(size: 11)).posterCaptionBacking(hasBrowsePoster).foregroundStyle(SeatStyle.secondary)
            }

            Spacer()
            if !model.libraries.isEmpty {
                libraryPicker
            }
        }
    }

    private var libraryDisclosure: some View {
        VStack(alignment: .leading, spacing: 12) {
            DisclosureGroup(isExpanded: $filtersExpanded) { libraryFilters.padding(.top, 12) } label: {
                HStack {
                    Label("筛选与排序", systemImage: "line.3.horizontal.decrease.circle")
                    Spacer()
                    Text(BrowsePresentation.filterSummary(query: "", year: nil, genre: nil, watched: .all,
                        favoritesOnly: false, sort: model.sortOrder)).foregroundStyle(SeatStyle.secondary)
                }.font(.system(size: 12))
            }
            if model.hasActiveFilters { activeLibraryFilters }
        }.padding(16).background(SeatStyle.panel, in: RoundedRectangle(cornerRadius: 12))
            .shelfRefreshRegion(cornerRadius: 12)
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
        VStack(alignment: .leading, spacing: 26) {
            libraryHeading.redacted(reason: .placeholder)
            libraryDisclosure.hidden().overlay {
                RoundedRectangle(cornerRadius: 12).fill(ShelfRefreshSkeleton.fill)
            }
            catalogStatus.hidden().overlay(alignment: .leading) {
                Capsule().fill(ShelfRefreshSkeleton.fill).frame(width: 136, height: 9)
            }
            sectionTitle(selectedLibraryTitle, subtitle: libraryResultCount)
                .redacted(reason: .placeholder)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var libraryContent: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if model.libraryListPending && model.libraries.isEmpty {
                    libraryRefreshHeader
                    loadingGrid(label: "正在加载媒体库", identifier: "library-grid-loading")
                } else if model.libraries.isEmpty && model.catalogFailed {
                    libraryHeading
                    catalogStatus
                } else if model.libraries.isEmpty {
                    libraryHeading
                    noAvailableLibraries
                } else {
                    libraryHeading
                    libraryDisclosure
                    catalogStatus
                    sectionTitle(selectedLibraryTitle, subtitle: libraryResultCount).lineLimit(1).help(selectedLibraryTitle)
                    if model.displayedItems.isEmpty && model.catalogContentPending {
                        loadingGrid(label: "正在读取媒体内容", identifier: "library-grid-loading")
                    } else if model.displayedItems.isEmpty {
                        libraryEmptyState
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: model.applicationPreferences.posterSize.gridMinimum,
                                                              maximum: model.applicationPreferences.posterSize.gridMaximum), spacing: 18, alignment: .top)], alignment: .leading, spacing: 24) {
                            ForEach(model.displayedItems) { item in
                                DetailEntryButton(model: model, item: item, kind: "library",
                                    focusChanged: { focused in
                                        if focused {
                                            libraryKeyboard.select(itemID: item.id, ids: libraryIDs, scope: libraryKeyboardScope)
                                        }
                                    },
                                    keyboardFocusRequest: libraryKeyboard.focusRequest,
                                    consumeKeyboardFocus: { id in
                                        guard model.page == "library", model.detail == nil, navigationAllowed else { return false }
                                        return libraryKeyboard.takeFocusRequest(itemID: item.id, id: id)
                                    }, keyboardMove: moveLibrarySelection) { MovieCard(model: model, item: item, hasBrowsePoster: hasBrowsePoster) }
                                    .id(item.id)
                            }
                        }.background(BrowseViewProbe(identifier: "library-results-grid"))
                    }
                }
            }.padding(24).background {
                BrowseScrollRestoration(memory: scrollMemory, scope: libraryScrollScope,
                    isReady: { !model.catalogContentPending && !model.isToolbarRefreshing }, isVisible: { model.page == "library" && model.detail == nil })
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
        ShelfRefreshSkeleton(.grid(continuing: continuing), posterSize: model.applicationPreferences.posterSize)
            .background(BrowseViewProbe(identifier: identifier))
            .overlay {
                Color.clear.accessibilityElement(children: .ignore).accessibilityLabel(label)
                    .allowsHitTesting(false)
            }
    }

    private var selectedLibraryTitle: String {
        model.selectedLibrary.map(model.libraryTitle) ?? "当前片库"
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
        return source.title + " · " + (source == .libraryRecent ? library : selectedLibrariesTitle)
    }

    private func searchContent(_ destination: BrowseDestination) -> some View {
        let server = model.searchUsesServerFeed
        let list = destination == .searchList
        let query = model.searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = model.searchResults(offset: searchRecommendationOffset)
        let loading = server ? model.serverBrowseContentPending : model.catalogContentPending
        let noLibraries = model.connection?.libraryIDs.isEmpty == true
        let canShowEmpty = server ? (model.serverBrowseComplete || noLibraries) && model.serverBrowseError == nil
                                  : (model.catalogComplete || noLibraries) && !model.catalogFailed
        let scope = list ? model.searchSource ?? destination : destination
        let scrollScope = String(reflecting: ["search", serverBrowseScope(scope), query,
                                              scope == .library ? libraryScrollScope : ""])
        let title = searchScopeTitle(destination)
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle).help(title)
                    .posterCaptionBacking(hasBrowsePoster).shelfRefreshRegion()
                    .accessibilityIdentifier("search-scope-title")
                if model.searchSource == .favorites && model.connection?.compatibilityMode == false {
                    Text("普通片库目录可能不包含已收藏的单集。").font(.callout).foregroundStyle(SeatStyle.secondary)
                }
                if server, let error = model.serverBrowseError {
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                    Button("重新读取") { model.refreshServerBrowse() }
                } else if !server && model.catalogFailed {
                    Button("片库未读完，重新读取") { model.refresh() }
                }
                if list {
                    let count = String(results.count)
                    let status = query.isEmpty ? count + " 项" : "匹配 " + count + " 项"
                    searchSectionHeading(canShowEmpty ? status : status + " · 结果尚不完整", loading: loading)
                } else if query.isEmpty {
                    HStack {
                        searchSectionHeading("随便看看", loading: loading)
                        Spacer()
                        Button("换一批") {
                            let count = model.searchDirectory.count
                            guard count > 1 else { return }
                            searchRecommendationOffset = (searchRecommendationOffset + min(24, count - 1)) % count
                        }.disabled(model.searchDirectory.count < 2)
                    }
                }
                if results.isEmpty {
                    if loading {
                        if !list && !query.isEmpty {
                            Text("搜索结果").font(.title2.bold()).redacted(reason: .placeholder).shelfRefreshRegion()
                                .accessibilityHidden(true)
                        }
                        loadingGrid(label: "正在读取搜索内容", identifier: "search-grid-loading")
                    } else if canShowEmpty {
                        Text(query.isEmpty ? "暂无内容" : "没有匹配内容")
                            .posterCaptionBacking(hasBrowsePoster).foregroundStyle(SeatStyle.secondary)
                            .shelfRefreshRegion().padding(.vertical, 40)
                            .background(BrowseViewProbe(identifier: "search-complete-empty"))
                        if destination != .searchServer && !noLibraries {
                            Button("搜索本服务器已选片库") { model.navigate(to: "searchServer") }
                        }
                    }
                } else if list || query.isEmpty {
                    searchGrid(results)
                } else {
                    let groups = SearchPresentation.groups(results)
                    ForEach(groups, id: \.title) { group in
                        searchSectionHeading(group.title, loading: loading && group.title == groups.first?.title)
                        searchGrid(group.items)
                    }
                }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    BrowseScrollRestoration(memory: scrollMemory, scope: scrollScope,
                        isReady: { (server ? model.serverBrowseComplete : model.catalogComplete) && !model.isToolbarRefreshing },
                        isVisible: { model.page == destination.rawValue && model.detail == nil })
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                    BrowseViewProbe(identifier: "server-browse-scroll-probe-\(destination.rawValue)")
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                }
        }.accessibilityIdentifier("search-results")
    }

    private func searchSectionHeading(_ title: String, loading: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.title2.bold()).posterCaptionBacking(hasBrowsePoster).shelfRefreshRegion()
            if loading {
                ProgressView().controlSize(.mini).accessibilityLabel("正在读取媒体")
            }
        }
    }

    private func searchGrid(_ items: [MediaItem]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: model.applicationPreferences.posterSize.gridMinimum,
                                               maximum: model.applicationPreferences.posterSize.gridMaximum), spacing: 18)], alignment: .leading, spacing: 22) {
            ForEach(items) { item in
                DetailEntryButton(model: model, item: item, kind: "search") { MovieCard(model: model, item: item, hasBrowsePoster: hasBrowsePoster) }
            }
        }.background(BrowseViewProbe(identifier: "search-results-grid"))
    }

    private func serverBrowseScope(_ destination: BrowseDestination) -> String {
        let ids = destination.isServerBrowse ? (model.connection?.libraryIDs.sorted() ?? []) : [model.selectedLibraryID]
        return String(reflecting: [destination.rawValue, model.connection?.id.uuidString ?? "",
                                   model.connection?.serverID ?? "", model.connection?.userID ?? ""] + ids)
    }

    private func serverBrowseContent(_ destination: BrowseDestination) -> some View {
        let items = model.browseItems(for: destination)
        let isContinuing = destination == .continuing
        let local = destination == .libraryRecent
        let loading = local ? model.catalogContentPending : model.serverBrowseContentPending
        let complete = local ? model.catalogComplete : model.serverBrowseComplete
        let error = local ? (model.catalogFailed ? model.errorMessage ?? "片库未读完，当前结果可能有遗漏。" : nil) : model.serverBrowseError
        let scope = serverBrowseScope(destination)
        let scopeTitle = local ? "片库 · " + selectedLibraryTitle : selectedLibrariesTitle
        var status = complete ? "共 \(items.count) 项" : "已读取 \(items.count) 项 · 结果尚不完整"
        if items.isEmpty && loading {
            status = isContinuing ? "正在读取全部观看记录…" : (local ? "正在读取当前片库…" : "正在读取已选片库…")
        }
        let missingDateCount = local && model.hasSearchableLibrary ? ServerBrowseFeed.missingDateCount(model.items)
            : (destination == .recent ? model.serverBrowseMissingDateCount : 0)
        if missingDateCount > 0 {
            status += " · \(missingDateCount) 项未提供添加时间，未列入最近添加。"
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(destination.title).font(.system(size: 28, weight: .semibold)).posterCaptionBacking(hasBrowsePoster).shelfRefreshRegion()
                    Text(scopeTitle).lineLimit(1).truncationMode(.middle).help(scopeTitle)
                        .font(.system(size: 12)).posterCaptionBacking(hasBrowsePoster).foregroundStyle(SeatStyle.secondary)
                }

                if let error {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("内容未能完整读取", systemImage: "exclamationmark.circle")
                            .font(.headline).foregroundStyle(.orange)
                        Text(error).font(.system(size: 12)).foregroundStyle(SeatStyle.secondary)
                        Button("重新读取") { if local { model.refresh() } else { model.refreshServerBrowse() } }
                            .buttonStyle(.link).disabled(loading || model.userStateBusy)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                        .background(SeatStyle.panel, in: RoundedRectangle(cornerRadius: 12))
                        .background(BrowseViewProbe(identifier: "server-browse-state-\(destination.rawValue)-error"))
                }

                if loading || !items.isEmpty || missingDateCount > 0 {
                    Text(status).font(.system(size: 12)).posterCaptionBacking(hasBrowsePoster).foregroundStyle(SeatStyle.secondary)
                }

                if items.isEmpty && loading {
                    loadingGrid(continuing: isContinuing, label: "正在读取\(destination.title)",
                                identifier: "server-browse-state-\(destination.rawValue)-loading")
                } else if items.isEmpty && error == nil && (complete || model.connection?.libraryIDs.isEmpty == true) {
                    browseListEmptyState(destination)
                        .background(BrowseViewProbe(identifier: "server-browse-state-\(destination.rawValue)-empty"))
                } else if !items.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(
                        minimum: isContinuing ? 230 : model.applicationPreferences.posterSize.gridMinimum,
                        maximum: isContinuing ? 340 : model.applicationPreferences.posterSize.gridMaximum),
                        spacing: 18, alignment: .top)], alignment: .leading, spacing: 24) {
                        ForEach(items) { item in
                            Group {
                                if isContinuing {
                                    ContinueCard(model: model, item: item, kind: "server-\(destination.rawValue)-continue")
                                } else {
                                    DetailEntryButton(model: model, item: item, kind: "server-\(destination.rawValue)") { MovieCard(model: model, item: item, hasBrowsePoster: hasBrowsePoster) }
                                }
                            }
                            .id(item.id)
                            .background {
                                if item.id == items.last?.id {
                                    BrowseViewProbe(identifier: "server-browse-last-item-\(destination.rawValue)-\(item.id)")
                                }
                            }
                        }
                    }.background(BrowseViewProbe(identifier: "server-browse-grid-\(destination.rawValue)"))
                }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    BrowseScrollRestoration(memory: scrollMemory, scope: "server|\(scope)",
                        isReady: { !(local ? model.catalogContentPending : model.serverBrowseContentPending) && !model.isToolbarRefreshing },
                        isVisible: { model.page == destination.rawValue && model.detail == nil })
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                    BrowseViewProbe(identifier: "server-browse-scroll-probe-\(destination.rawValue)")
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                }
        }.accessibilityIdentifier("server-\(destination.rawValue)-scroll")
    }

    @ViewBuilder
    private func browseListEmptyState(_ destination: BrowseDestination) -> some View {
        if destination == .libraryRecent ? model.selectedLibrary == nil : model.serverBrowseLibraryIDs.isEmpty {
            noAvailableLibraries
        } else if destination == .favorites {
            emptyState(icon: "star", title: "暂无收藏", text: model.connection?.compatibilityMode == true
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
                    Picker("排序", selection: $model.sortOrder) {
                        Text("名称 · 升序").tag(LibrarySortOrder.nameAscending)
                        Text("名称 · 降序").tag(LibrarySortOrder.nameDescending)
                        Text("年份 · 从新到旧").tag(LibrarySortOrder.yearDescending)
                        Text("年份 · 从旧到新").tag(LibrarySortOrder.yearAscending)
                    }.labelsHidden().accessibilityLabel("片库排序")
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
        .padding(16).background(SeatStyle.panel, in: RoundedRectangle(cornerRadius: 9))
    }

    private func filterLabel(_ title: String) -> some View {
        Text(title).font(.system(size: 10)).foregroundStyle(SeatStyle.secondary)
    }

    private var selectableYears: [Int] {
        var years = model.catalogFacets.years
        if let selected = model.filterYear, !years.contains(selected) { years.append(selected) }
        return years.sorted(by: >)
    }

    private var selectableGenres: [String] {
        var genres = model.catalogFacets.genres
        if let selected = model.filterGenre, !genres.contains(selected) { genres.append(selected) }
        return genres.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var catalogStatus: some View { catalogStatusRow(caption: nil) }

    private func catalogStatusRow(caption: Color?) -> some View {
        HStack(alignment: .center, spacing: 9) {
            if model.catalogLoading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: model.catalogComplete ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(model.catalogComplete ? SeatStyle.accent : .orange)
            }
            Text(model.catalogStatus)
                .font(.system(size: 11)).posterCaptionBacking(caption == nil && hasBrowsePoster).foregroundStyle(caption ?? SeatStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-catalog-status")
            Spacer(minLength: 8)
            if model.catalogFailed {
                Button("重新读取片库") { model.refresh() }
                    .buttonStyle(.link).font(.system(size: 11))
                    .disabled(model.catalogLoading)
                    .help("重新读取当前片库的全部内容，完成后获得完整的搜索和筛选结果")
            }
        }
    }

    private var libraryResultCount: String {
        let count = model.displayedItems.count
        if model.catalogComplete {
            return model.hasActiveFilters ? "\(count) 项匹配 · 共 \(model.items.count) 项" : "共 \(count) 项"
        }
        return "当前已读取内容中 \(count) 项\(model.hasActiveFilters ? "匹配" : "可浏览") · 结果尚不完整"
    }

    @ViewBuilder
    private var libraryEmptyState: some View {
        if model.catalogComplete {
            emptyState(icon: "film", title: model.hasActiveFilters ? "没有匹配内容" : "片库中暂无内容",
                       text: model.hasActiveFilters ? "试试其他关键词、清除筛选或切换片库。" : "可切换片库，或在服务器添加媒体后刷新。")
        } else {
            emptyState(icon: "exclamationmark.circle", title: "片库尚未读取完整",
                       text: "目前已读取的内容中暂无匹配项。请重新读取片库后查看最终结果。")
        }
    }

    private var servers: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("媒体服务器").font(.system(size: 28, weight: .semibold)).posterCaptionBacking(hasBrowsePoster)
                    Spacer()
                    Button { model.reauthenticate = nil; model.showLogin = true } label: { Label("添加服务器", systemImage: "plus") }.buttonStyle(.borderedProminent)
                }.padding(.bottom, 8)
                if model.saved.connections.isEmpty { emptyState(icon: "server.rack", title: "尚未添加服务器", text: "添加媒体服务器，把你的电影与剧集带到这里。") }
                let titles = model.serverTitles
                ForEach(model.saved.connections) { connection in
                    let title = titles[connection.id] ?? connection.name
                    HStack(spacing: 17) {
                        serverIcon(connection.kind, size: 42)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(title).font(.system(size: 15, weight: .medium))
                                .lineLimit(2).truncationMode(.middle).accessibilityLabel(title).help(title)
                            Text("\(connection.kind.name) · \(connection.username) · \(connection.libraryIDs.count) 个媒体库").font(.system(size: 11)).foregroundStyle(SeatStyle.secondary)
                            Text(connection.baseURL.absoluteString).font(.system(size: 10)).foregroundStyle(SeatStyle.secondary).textSelection(.enabled)
                            if connection.directPlayOnly {
                                Text(connection.kind == .plex ? "仅支持原片直放" : "兼容接口 · 仅支持原片直放")
                                    .font(.system(size: 10)).foregroundStyle(SeatStyle.accent)
                            }
                            if let pin = connection.certificatePin {
                                Label("使用你确认的自定义证书", systemImage: "lock.trianglebadge.exclamationmark")
                                    .font(.system(size: 10)).foregroundStyle(.orange)
                                Text("SHA-256  " + pin.sha256Fingerprint).font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(SeatStyle.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("打开") {
                            if model.connection?.id == connection.id { model.navigate(to: "home") }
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
                    }.padding(20).background(SeatStyle.panel, in: RoundedRectangle(cornerRadius: 10)).shelfRefreshRegion(cornerRadius: 10)
                }
            }.padding(30)
        }
    }
}

private extension SeatRootView {
    func sectionTitle(_ title: String, caption: Color? = nil, subtitle: String) -> some View {
        let needsBacking = caption == nil && hasBrowsePoster
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.system(size: 18, weight: .semibold)).posterCaptionBacking(needsBacking).shelfRefreshRegion()
            Text(subtitle).font(.system(size: 11)).posterCaptionBacking(needsBacking).foregroundStyle(caption ?? SeatStyle.secondary)
        }
    }

    func emptyState(icon: String, title: String, text: String, caption: Color? = nil) -> some View {
        let needsBacking = caption == nil && hasBrowsePoster
        return VStack(spacing: 13) {
            Image(systemName: icon).font(.system(size: 34, weight: .light)).foregroundStyle(caption ?? SeatStyle.secondary)
            Text(title).font(.system(size: 17, weight: .medium)).posterCaptionBacking(needsBacking).shelfRefreshRegion()
            Text(text).font(.system(size: 12)).posterCaptionBacking(needsBacking).foregroundStyle(caption ?? SeatStyle.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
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

private struct MovieCard: View {
    @ObservedObject var model: ApplicationModel
    let item: MediaItem
    let hasBrowsePoster: Bool
    var caption: Color = SeatStyle.secondary
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MediaPoster(model: model, item: item)
                .aspectRatio(2 / 2.85, contentMode: .fit)
                .overlay(alignment: .bottomTrailing) {
                    if let rating = item.communityRating {
                        Text(rating, format: .number.precision(.fractionLength(1)))
                            .font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 3)
                            .foregroundStyle(.white).background(.black.opacity(0.65))
                            .accessibilityLabel("评分 \(rating.formatted())")
                    }
                }
                .overlay(alignment: .topLeading) {
                    if item.userData.isFavorite {
                        Image(systemName: "heart.fill").foregroundStyle(SeatStyle.accent)
                            .font(.system(size: 14)).padding(7)
                            .background(Color.black.opacity(0.65), in: Circle()).padding(8)
                            .accessibilityLabel("已收藏")
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if item.userData.played { Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(Color.black, SeatStyle.accent).font(.system(size: 20)).padding(9) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .shelfRefreshRegion(cornerRadius: 9)
            Text(item.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                .posterCaptionBacking(hasBrowsePoster).shelfRefreshRegion()
            HStack {
                Text(item.productionYear.map(String.init) ?? (item.type == "Series" ? "剧集" : "影片"))
                    .posterCaptionBacking(hasBrowsePoster)
                Spacer()
                if item.durationSeconds > 0 {
                    Text("\(Int(item.durationSeconds / 60)) 分钟").posterCaptionBacking(hasBrowsePoster)
                }
            }.font(.system(size: 10)).foregroundStyle(caption)
        }.contentShape(Rectangle())
    }
}

private struct ContinueCard: View {
    @ObservedObject var model: ApplicationModel
    let item: MediaItem
    let kind: String
    var appearance: DetailArtworkAppearance = .neutral
    @State private var hovered = false
    @FocusState private var resumeFocused: Bool
    var body: some View {
        let status = BrowsePresentation.continueStatus(item, compatibilityMode: model.connection?.compatibilityMode == true)
        VStack(alignment: .leading, spacing: 0) {
            Button { model.resumeWatching(item) } label: {
                MediaPoster(model: model, item: item, role: .landscape)
                    .aspectRatio(16 / 9, contentMode: .fit).clipped().shelfRefreshRegion(cornerRadius: 10)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        if model.resumeLoadingID == item.id { ProgressView().padding(12).background(.regularMaterial, in: Circle()) }
                        else {
                            let subtle = kind == "home-continue" && !hovered && !resumeFocused
                            Image(systemName: "play.circle.fill").font(.system(size: subtle ? 26 : 38))
                                .foregroundStyle(.white)
                                .background(Color.black.opacity(subtle ? 0.45 : 0), in: Circle())
                                .shadow(color: .black.opacity(0.55), radius: 6, y: 2)
                                .accessibilityHidden(true)
                        }
                    }
            }.buttonStyle(.plain)
                .focused($resumeFocused)
                .onHover { hovered = $0 }
                .accessibilityLabel("继续观看 \(item.seriesName ?? item.name)，\(status.subtitle)")
                .accessibilityIdentifier("resume-\(item.id)")
                .disabled(model.launchingPlayback || model.resumeLoadingID != nil || model.userStateBusy || model.userStateNeedsRefresh)
            GeometryReader { geometry in
                Rectangle().fill(Color.primary.opacity(0.13))
                Rectangle().fill(appearance.isLight ? appearance.accentText : SeatStyle.accent).frame(width: geometry.size.width * status.progress)
            }.frame(height: 2)
            DetailEntryButton(model: model, item: item, kind: kind) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.type == "Episode" ? (item.seriesName ?? item.name) : item.name).font(.system(size: 13, weight: .medium)).lineLimit(1).shelfRefreshRegion()
                        Text(status.subtitle).shelfRefreshRegion().font(.system(size: 11)).foregroundStyle(appearance.secondaryText).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(appearance.secondaryText)
                }.padding(14).contentShape(Rectangle())
            }
        }.background(appearance.panelFill).clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay {
                if appearance.hasArtwork {
                    RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.14), lineWidth: 0.75)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}

/// The native pull-down owns the whole glass surface, its focus ring and its menu.
private struct DetailPlaybackMenu: NSViewRepresentable {
    let title: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func play(_ sender: NSMenuItem) { action() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.controlSize = .large
        if #available(macOS 26, *) {
            button.bezelStyle = .glass
            button.borderShape = .circle
        } else {
            button.bezelStyle = .circular
        }
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.imagePosition = .imageOnly
        let menu = NSMenu()
        // AppKit uses the first item as the face of a pull-down and hides it in the menu.
        let name = "更多播放操作"
        let face = menu.addItem(withTitle: name, action: nil, keyEquivalent: "")
        face.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: name)
        let item = menu.addItem(withTitle: title, action: #selector(Coordinator.play(_:)), keyEquivalent: "")
        item.target = context.coordinator
        button.menu = menu
        button.toolTip = name
        button.setAccessibilityTitle(name)
        button.setAccessibilityLabel(name)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.action = action
        button.itemArray.last?.title = title
        button.isEnabled = isEnabled
    }
}

struct DetailVersionMenuLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "film.stack").fixedSize().accessibilityHidden(true)
            Text(title).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.caption.weight(.bold))
                .fixedSize().accessibilityHidden(true)
        }
        .padding(.horizontal, 13)
        .frame(height: 34)
        .frame(maxWidth: 320)
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

private struct MediaDetailView: View {
    @ObservedObject var model: ApplicationModel
    let item: MediaItem
    let artwork: DetailArtwork
    @ObservedObject var scrollMemory: BrowseScrollMemory
    let presentationScope: HomeArtworkScope?
    private var isCurrentPresentation: Bool {
        model.detail?.id == item.id && HomeArtworkScope(model: model) == presentationScope
    }
    @State private var versionSelection = PlaybackVersionSelection()
    // Render the current response immediately, including the frame before
    // onChange persists a lost explicit selection for future refreshes.
    private var currentVersion: PlaybackVersionSelection {
        var selection = versionSelection
        selection.update(sources: item.mediaSources)
        return selection
    }
    private var selectedSourceID: String { currentVersion.id }
    @State private var mode: PlaybackMode = .automatic
    private var detailScope: String { "\(model.connection?.id.uuidString ?? "")|\(item.id)" }
    private var overviewExpanded: Bool {
        get { scrollMemory.overviewExpanded(for: detailScope) }
        nonmutating set { scrollMemory.setOverviewExpanded(newValue, for: detailScope) }
    }
    private var resourcesExpanded: Bool {
        get { scrollMemory.resourcesExpanded(for: detailScope) }
        nonmutating set { scrollMemory.setResourcesExpanded(newValue, for: detailScope) }
    }
    @Environment(\.detailInteractionActions) private var detailActions
    @State private var playedChange: PlayedChangeConfirmation?
    @State private var actionFeedback = DetailActionFeedback()
    private struct PlayedChangeConfirmation {
        let item: MediaItem
        let played: Bool
        let connectionID: UUID?
    }
    private var sourceIndex: Int? {
        MediaDetailInformation.versionIndex(id: selectedSourceID, sources: item.mediaSources)
    }
    private var source: MediaSource? { sourceIndex.map { item.mediaSources[$0] } }
    private var needsVersionChoice: Bool {
        currentVersion.requiresChoice || (!item.mediaSources.isEmpty && sourceIndex == nil)
    }
    private var hasSelectableVersion: Bool {
        item.mediaSources.contains { MediaDetailInformation.versionIndex(id: $0.id, sources: item.mediaSources) != nil }
    }
    private var heroImage: NSImage? {
        artwork.appearance.hasArtwork ? artwork.landscape : nil
    }
    private var showsCinematicHeader: Bool { heroImage != nil || artwork.landscapePending }

    private var headerAppearance: DetailArtworkAppearance { artwork.appearance }

    var body: some View {
        // Changing the viewport moves these sections without changing their data.
        let sections = VStack(alignment: .leading, spacing: 28) { detailSections }
            .opacity(model.isToolbarRefreshing ? 0 : 1)
        GeometryReader { viewport in
            let inset: CGFloat = viewport.size.width >= 760 ? 32 : 20
            let topInset = model.errorMessage == nil ? SeatSidebarMetrics.titlebarHeight : 0
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !model.seriesPresentation.showsAll {
                        if showsCinematicHeader {
                            DetailCinematicHero(image: heroImage, upgrade: artwork.upgrade, viewport: viewport.size, inset: inset) {
                                cinematicInfo(width: viewport.size.width)
                                    .shadow(color: artwork.copyOutline, radius: 0.75)
                                    .shadow(color: artwork.copyOutline, radius: 1.5)
                                    .shadow(color: artwork.copyOutline, radius: 3)
                                    .opacity(model.isToolbarRefreshing ? 0 : 1)
                            }
                            .foregroundStyle(headerAppearance.isLight ? Color.black.opacity(0.93) : .white)
                            .tint(headerAppearance.isLight ? .black : .white)
                        } else {
                            compactHeader(width: viewport.size.width)
                                .opacity(model.isToolbarRefreshing ? 0 : 1)
                                .padding(.horizontal, inset)
                                .padding(.top, topInset + 24)
                        }
                    }
                    sections
                        .padding(.horizontal, inset)
                        .padding(.top, model.seriesPresentation.showsAll ? topInset + 24 : 20)
                        .padding(.bottom, 36)
                }
                .modifier(DetailToolbarScrollMarker(itemID: isCurrentPresentation ? item.id : nil))
                .background {
                    BrowseScrollRestoration(memory: scrollMemory,
                        scope: "\(model.connection?.id.uuidString ?? "")|\(item.id)|\(model.selectedSeasonID)|\(model.seriesPresentation.showsAll ? "episodes" : "detail")",
                        isReady: { !model.seriesLoading && !model.detailLoading && !model.isToolbarRefreshing &&
                                (model.seriesPresentation.showsAll || !artwork.landscapePending) }, isVisible: { model.detail?.id == item.id })
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                }
            }
            .coordinateSpace(name: DetailToolbarScrollMarker.space)
        }
        .onAppear { updateSourceSelection() }
        .onChange(of: model.userStateBusy) { _, _ in updateActionFeedback() }
        .onChange(of: HomeArtworkScope(model: model)) { _, _ in actionFeedback.invalidate() }
        .onChange(of: isCurrentPresentation) { _, visible in if !visible { actionFeedback.invalidate() } }
        .task(id: actionFeedback.message?.id) {
            guard let id = actionFeedback.message?.id else { return }
            try? await Task.sleep(for: .seconds(DetailActionFeedback.displayDuration))
            guard !Task.isCancelled else { return }
            actionFeedback.dismiss(messageID: id)
        }
        .onChange(of: item.mediaSources) { _, _ in updateSourceSelection() }
        .confirmationDialog(playedChange?.played == true ? "标记为已看？" : "标记为未看？", isPresented: Binding(get: { playedChange != nil }, set: { if !$0 { playedChange = nil } }), titleVisibility: .visible) {
            if let change = playedChange {
                Button(change.played ? "标记已看" : "标记未看") {
                    if model.connection?.id == change.connectionID,
                       model.detail?.id == change.item.id,
                       !model.detailLoading, !model.userStateBusy, !model.userStateNeedsRefresh,
                       model.canEditPlayedState, model.canSetPlayed(change.item) {
                        actionFeedback.begin(itemID: item.id, scope: HomeArtworkScope(model: model), action: .played(change.played))
                        model.setPlayed(change.item, played: change.played)
                        updateActionFeedback()
                    }
                    playedChange = nil
                }
                .disabled(model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh || !model.canEditPlayedState)
            }
            Button("取消", role: .cancel) { playedChange = nil }
        } message: {
            if let change = playedChange {
                Text(playedChangeMessage(change))
            }
        }
        // Keep the departing visual available for its removal transition, but
        // never retain imagery across connection/account/library boundaries.
        .opacity(HomeArtworkScope(model: model) == presentationScope ? 1 : 0)
        .allowsHitTesting(isCurrentPresentation)
        .accessibilityHidden(!isCurrentPresentation)
        .disabled(!isCurrentPresentation)
        .id(item.id)
    }

    private func cinematicInfo(width: CGFloat) -> some View {
        headerContent(width: width, cinematic: true)
            .background(SeatSidebarGeometry(id: "detail-hero-info"))
    }

    private func compactHeader(width: CGFloat) -> some View {
        let layout = width >= 540
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 26))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        let posterWidth = min(205, max(108, width * 0.22))
        return layout {
            MediaPosterContent(image: artwork.poster, pending: artwork.posterPending, item: item)
                .frame(width: posterWidth, height: posterWidth * 1.425)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .shelfRefreshRegion(cornerRadius: 10)
                .accessibilityLabel("\(item.name) 海报")
            headerContent(width: width, cinematic: false)
        }
    }

    private func headerContent(width: CGFloat, cinematic: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading(width: width, cinematic: cinematic)
            metadata
            playbackActions
            userStateActions
            MediaOverviewView(connection: model.connection, item: item,
                              hideUnwatched: model.applicationPreferences.hideUnwatchedEpisodeOverview,
                              expanded: Binding(get: { overviewExpanded }, set: { overviewExpanded = $0 }),
                              isLoading: model.isLoadingPresentedDetailMetadata)
                .frame(maxWidth: 800, alignment: .leading)
                .shelfRefreshRegion()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(width: CGFloat, cinematic: Bool) -> some View {
        let number = item.type == "Episode" ? EpisodeDisplay.number(item) : nil
        let titleIsNumber = number.map { EpisodeDisplay.distinctTitle(item, number: $0) == nil } ?? false
        let heading = titleIsNumber ? number ?? item.name : item.name
        let context = [item.seriesName, titleIsNumber ? nil : number].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 5) {
            if item.type == "Episode", !context.isEmpty {
                Text(context)
                    .font(.headline).foregroundStyle(headerAppearance.secondaryText)
            }
            Group {
                if cinematic {
                    FilmHeroTitle(name: heading, width: width, logo: titleIsNumber ? nil : artwork.titleArt,
                                  isLight: headerAppearance.isLight, isDetail: true)
                } else {
                    Text(heading)
                        .font(.system(size: 33, weight: .bold))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .accessibilityAddTraits(.isHeader)
            .background(SeatSidebarGeometry(id: "detail-hero-title"))
            .shelfRefreshRegion()
        }
    }

    @ViewBuilder private var metadata: some View {
        let facts = MediaDetailInformation.headline(item)
        if !facts.isEmpty {
            Text(facts.joined(separator: "   ·   "))
                .font(.system(size: 13, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
        } else if model.isLoadingPresentedDetailMetadata {
            DetailPlaceholderLine(width: 128, font: .system(size: 13))
        }
    }

    @ViewBuilder private var playbackActions: some View {
        if item.isPlayable {
            let restart = model.detailStartsFromBeginning && item.type == "Episode"
            VStack(alignment: .leading, spacing: 8) {
                if (needsVersionChoice || item.mediaSources.count > 1) && hasSelectableVersion {
                    versionMenu
                }
                HStack(spacing: 12) {
                    Button { play(fromBeginning: restart) } label: {
                        Label(restart ? "从头播放" : BrowsePresentation.playbackTitle(item), systemImage: "play.fill")
                    }.seatGlassButton(prominent: true).buttonBorderShape(.capsule).controlSize(.large)
                        .accessibilityIdentifier("detail-primary-play")
                        .background(SeatSidebarGeometry(id: "detail-primary-play"))
                        .shelfRefreshRegion()
                        .disabled(needsVersionChoice)
                    if item.userData.resumePositionTicks > 0 {
                        DetailPlaybackMenu(title: restart ? "继续播放" : "从头播放") { play(fromBeginning: !restart) }
                            .frame(width: 32, height: 32)
                            .background(SeatSidebarGeometry(id: "detail-more-playback"))
                            .disabled(needsVersionChoice)
                    }
                    if model.connection?.directPlayOnly != true { playbackModeMenu }
                    if model.launchingPlayback || model.detailLoading { ProgressView().controlSize(.small) }
                }
                .disabled(model.launchingPlayback || model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh)
                playbackNotes
            }
        } else if item.type == "Series" {
            if let candidate = model.seriesResumeCandidate {
                let title = seriesPlayTitle(candidate)
                let name = EpisodeDisplay.distinctTitle(candidate, number: EpisodeDisplay.number(candidate, seasons: model.seasons))
                Button { model.resumeWatching(candidate) } label: {
                    Label(title, systemImage: "play.fill")
                }.seatGlassButton(prominent: true).buttonBorderShape(.capsule).controlSize(.large)
                    .accessibilityIdentifier("detail-primary-play")
                    .accessibilityLabel(["整剧播放", title, name].compactMap { $0 }.joined(separator: "，"))
                    .background(SeatSidebarGeometry(id: "detail-primary-play"))
                    .shelfRefreshRegion()
                    .disabled(model.launchingPlayback || model.resumeLoadingID != nil || model.seriesLoading || model.userStateBusy || model.userStateNeedsRefresh)
                Text(["整剧播放", name].compactMap { $0 }.joined(separator: " · "))
                    .font(.callout).foregroundStyle(headerAppearance.secondaryText)
                if model.resumeLoadingID != nil { ProgressView("正在确认播放资源…").controlSize(.small) }
            } else if model.seriesLoading {
                RoundedRectangle(cornerRadius: 8).fill(headerAppearance.placeholderFill)
                    .frame(width: 94, height: 32)
                    .accessibilityElement(children: .ignore).accessibilityLabel("正在确认可播放的分集")
            } else {
                Text("请在下方选择分集播放。").font(.callout).foregroundStyle(headerAppearance.secondaryText)
            }
        }
    }

    private func seriesPlayTitle(_ candidate: MediaItem) -> String {
        var display = candidate
        display.parentIndexNumber = EpisodeDisplay.seasonNumber(candidate, seasons: model.seasons)
        return BrowsePresentation.playbackTitle(display)
    }

    private var versionMenu: some View {
        let selected = sourceIndex
        let title = selected.map { "版本 \($0 + 1) · " + MediaDetailInformation.versionTitle(item.mediaSources[$0]) }
            ?? "请选择播放版本"
        return Menu {
            ForEach(Array(item.mediaSources.enumerated()), id: \.offset) { index, option in
                let available = MediaDetailInformation.versionIndex(id: option.id, sources: item.mediaSources) != nil
                let text = MediaDetailInformation.versionOption(option, index: index) + (available ? "" : " · 不可用")
                Button { versionSelection.select(option.id) } label: {
                    if selected == index { Label(text, systemImage: "checkmark") }
                    else { Text(text) }
                }
                .disabled(!available)
            }
        } label: {
            DetailVersionMenuLabel(title: title)
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .modifier(ToolbarCapsuleBackground())
        .disabled(model.launchingPlayback || model.detailLoading)
        .accessibilityLabel("播放版本")
        .accessibilityValue(title)
        .accessibilityHint("选择要播放的版本")
        .accessibilityIdentifier("detail-version-menu")
        .help(title)
        .background(SeatSidebarGeometry(id: "detail-version-menu"))
        .shelfRefreshRegion()
    }

    private var playbackModeMenu: some View {
        let automatic = LocalPlaybackEngine.isAvailable ? "本地原画（无需转码）" : "自动（优先直放，按需转码）"
        let compatible = "兼容播放（服务器转码）"
        let selected = mode == .automatic ? automatic : compatible
        return Menu {
            Picker("播放方式", selection: $mode) {
                Text(automatic).tag(PlaybackMode.automatic)
                Text(compatible).tag(PlaybackMode.compatible)
            }.pickerStyle(.inline)
        } label: {
            Label(mode == .automatic ? (LocalPlaybackEngine.isAvailable ? "本地原画" : "自动") : "兼容播放",
                  systemImage: "slider.horizontal.3")
        }
        .menuStyle(.button)
        .help("播放方式，\(selected)")
        .accessibilityLabel("播放方式")
        .accessibilityValue(selected)
        .accessibilityIdentifier("detail-playback-options")
    }

    @ViewBuilder private var playbackNotes: some View {
        if needsVersionChoice && !hasSelectableVersion {
            HStack {
                Text(item.mediaSources.isEmpty ? "之前选择的版本已不可用。" : "服务器提供的版本标识无效、重复或需要额外的打开步骤。")
                Button("重新读取") { model.showDetail(item) }.buttonStyle(.link).disabled(model.detailLoading)
            }.font(.caption).foregroundStyle(headerAppearance.warningText)
        } else if needsVersionChoice {
            Text(item.mediaSources.count == 1
                 ? "之前选择的版本已不可用，请确认剩余版本再播放。"
                 : "各版本共用本机续播位置，请先确认播放版本。")
                .font(.caption).foregroundStyle(headerAppearance.accentText)
        } else if item.mediaSources.isEmpty && (!model.detailLoading || model.isToolbarRefreshing) {
            // Keep the existing note's space while the refresh skeleton covers the header.
            Text("播放时将向服务器确认可用资源。").font(.caption).foregroundStyle(headerAppearance.secondaryText)
        }
        if model.connection?.directPlayOnly == true {
            Label(LocalPlaybackEngine.isAvailable
                  ? "仅支持原画直放，在 Mac 本地解码 MKV、HEVC 等常见格式。"
                  : "仅支持原画直放。请选择 H.264 视频和 AAC 音频的 MP4、M4V 或 MOV 版本。",
                  systemImage: "info.circle")
                .font(.caption).foregroundStyle(headerAppearance.secondaryText)
        }
    }

    @ViewBuilder private var detailSections: some View {
        if item.type == "Series" {
            SeriesEpisodesView(model: model, series: item)
        } else if item.type == "Episode", item.seriesID != nil {
            DetailEntryButton(model: model, item: item, kind: "episode-series", showsSeries: true,
                              accessibilityName: "查看全部分集", appearance: .action) { Text("查看全部分集") }
        }
        if !model.seriesPresentation.showsAll {
            // Credits and dates always belong to the item named in the header.
            // Preview-only information lives within the episode shelf.
            MediaDetailInformationView(model: model, people: item.people,
                streams: needsVersionChoice ? [] : MediaDetailInformation.streams(item: item, source: source),
                awaitsCredits: model.isLoadingPresentedDetailMetadata,
                awaitsStreams: model.isLoadingPresentedDetailMetadata && item.isPlayable && !needsVersionChoice,
                details: MediaDetailInformation.details(item: item, source: source),
                detailsTitle: item.type == "Series" ? "整剧资料" : "详细资料与媒体参数",
                expanded: Binding(get: { resourcesExpanded }, set: { resourcesExpanded = $0 }))
        }
    }

    private var userStateActions: some View {
        let isSeries = item.type == "Series"
        let favoriteTitle = isSeries
            ? (item.userData.isFavorite ? "取消整剧收藏" : "收藏整剧")
            : (item.userData.isFavorite ? "取消收藏" : "收藏")
        let playedTitle = isSeries
            ? (item.userData.played ? "标记整剧未看" : "标记整剧已看")
            : (item.userData.played ? "标记未看" : "标记已看")
        let buttons = Group {
            if model.canFavorite(item) {
                Button {
                    actionFeedback.begin(itemID: item.id, scope: HomeArtworkScope(model: model), action: .favorite(!item.userData.isFavorite))
                    model.toggleFavorite(item)
                    updateActionFeedback()
                } label: {
                    Label(favoriteTitle, systemImage: item.userData.isFavorite ? "heart.fill" : "heart")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("detail-favorite-action")
                .help(isSeries ? "\(favoriteTitle)，同步到服务器" : (item.userData.isFavorite ? "取消服务器上的收藏" : "收藏到服务器，登录其他客户端时也可查看"))
                .disabled(model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh)
            }
            if model.canSetPlayed(item) {
                Button {
                    playedChange = PlayedChangeConfirmation(item: item, played: !item.userData.played, connectionID: model.connection?.id)
                } label: {
                    Label(playedTitle, systemImage: item.userData.played ? "arrow.uturn.backward.circle" : "checkmark.circle")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("detail-played-action")
                .help(isSeries ? "更新整部剧集及其分集的观看状态" : "更新服务器上的观看状态")
                .disabled(model.detailLoading || model.userStateBusy || model.userStateNeedsRefresh || !model.canEditPlayedState)
            }
        }
        return VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            if model.userStateBusy {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在同步…").font(.system(size: 11)).foregroundStyle(headerAppearance.secondaryText)
                }
            }
            if let message = actionFeedback.message, model.userStateError == nil {
                Label(message.text, systemImage: "checkmark.circle")
                    .font(.system(size: 11)).foregroundStyle(headerAppearance.accentText)
                    .accessibilityIdentifier("detail-action-success")
            }
            if let message = model.userStateError {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(headerAppearance.warningText)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("detail-user-state-error")
            }
            if model.userStateNeedsRefresh {
                HStack(spacing: 10) {
                    Text("需重新确认服务器状态后，才能继续播放或修改。")
                        .font(.system(size: 11)).foregroundStyle(headerAppearance.secondaryText)
                    Button("重新读取状态") { model.refresh() }
                        .buttonStyle(.link)
                        .disabled(model.loading || model.userStateBusy)
                        .accessibilityIdentifier("detail-user-state-refresh")
                }
            }
            if model.canSetPlayed(item) && !model.canEditPlayedState {
                Text("请先关闭此服务器的播放窗口，再修改观看状态。")
                    .font(.system(size: 10)).foregroundStyle(headerAppearance.secondaryText)
            } else if !model.detailLoading && !model.canFavorite(item) && !model.canSetPlayed(item) {
                if item.userData.played || item.userData.isFavorite {
                    HStack {
                        if item.userData.isFavorite { Label("已收藏", systemImage: "heart.fill") }
                        if item.userData.played { Label("已看", systemImage: "checkmark.circle") }
                    }.font(.caption)
                }
                Text("此服务器暂不支持修改该条目的收藏和观看状态。")
                    .font(.system(size: 10)).foregroundStyle(headerAppearance.secondaryText)
            }
        }
    }

    private func updateActionFeedback() {
        guard isCurrentPresentation else { actionFeedback.invalidate(); return }
        actionFeedback.complete(item: model.detail ?? item, scope: HomeArtworkScope(model: model),
            isBusy: model.userStateBusy, error: model.userStateError, needsRefresh: model.userStateNeedsRefresh)
    }

    private func playedChangeMessage(_ change: PlayedChangeConfirmation) -> String {
        let isSeries = change.item.type == "Series"
        let scope = isSeries ? "整部《\(change.item.name)》及其分集" : "《\(change.item.name)》"
        if change.played {
            return "将\(scope)标记为已看，并同步到服务器。服务器可能调整续播位置。"
        }
        let effect = isSeries ? "整剧及各集的续播位置将被清除。" : "该条目的续播位置将被清除。"
        return "将\(scope)标记为未看，并同步到服务器。\(effect)"
    }

    private func play(fromBeginning: Bool) {
        guard isCurrentPresentation, !needsVersionChoice, model.detail?.mediaSources == item.mediaSources else { return }
        model.requestPlayback(item, mode: model.connection?.directPlayOnly == true ? .automatic : mode, mediaSourceID: selectedSourceID.isEmpty ? nil : selectedSourceID, fromBeginning: fromBeginning)
    }

    private func updateSourceSelection() {
        versionSelection.update(sources: item.mediaSources)
    }
}
