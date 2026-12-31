import SwiftUI
import SeatCore

/// The route is a window input. A selection must reach every reader of
/// `page` and every subscriber of `$page`, without waking all of the media
/// rows that observe the application for unrelated artwork changes.
@propertyWrapper
final class BrowsePageSelection: Observable {
    private let observation = ObservationRegistrar()
    @Published private var page: String

    init(wrappedValue: String) { page = wrappedValue }

    var wrappedValue: String {
        get {
            observation.access(self, keyPath: \.wrappedValue)
            return page
        }
        set {
            observation.withMutation(of: self, keyPath: \.wrappedValue) { page = newValue }
        }
    }

    var projectedValue: Published<String>.Publisher { $page }
}

// Window-only changes must not rebuild every observed media row.
// Keep these signals separate so dragging a divider never invalidates artwork.
@Observable private final class WindowChanges {
    var sidebar: UInt = 0
    var artwork: UInt = 0
    var artworkOwnership: UInt = 0
    var cardArtwork: UInt = 0
    var searchDraft = ""
    var browseHistory = BrowseHistory()
    var searchPosition = BrowseVisit.SearchPosition()
    var noticeVersion: UInt = 0

    // The picker may finish discovery before either media request. Views
    // already showing that catalog need no new layout for this phase alone.
    enum LibraryDiscovery { case awaitingLaunch, fetching, idle }
    var libraryDiscovery = LibraryDiscovery.idle
    // A background recheck can finish each request separately. Only the
    // controls waiting for that phase need to redraw when the rows are equal.
    var catalogComplete = false
    enum CatalogLoad: Equatable { case idle, reading, rechecking(libraryID: String) }
    var catalogLoad = CatalogLoad.idle
    var continuingLoading = false
    var loading = false
    // A complete snapshot stays usable while the server checks it again.
    var serverBrowseLoading = false
    var serverBrowseComplete = false
    var serverBrowseLibraryIDs: [String] = []
    var activeCatalog: ServerBrowseFeed.Catalog?
    var preparedOverview: ServerBrowseFeed.Catalog?
    // A response may enrich the current item without navigating. The controls
    // that wait for metadata also distinguish resolving an episode's series.
    var detail: MediaItem?
    var detailLoading = false
    var detailMetadataID: String?
}

@MainActor
final class ApplicationModel: ObservableObject {
    private let windowChanges = WindowChanges()
    var cardArtworkRevision: UInt { windowChanges.cardArtwork }
    var sidebarPreferences: ApplicationPreferences {
        _ = windowChanges.sidebar
        return applicationPreferences
    }

    var saved: SavedApplication {
        get { storedApplication }
        set {
            objectWillChange.send()
            storedApplication = newValue
        }
    }
    private var storedApplication = SavedApplication() {
        didSet {
            if oldValue.selectedID != saved.selectedID || oldValue.connections != saved.connections {
                let previous = oldValue.connections.first(where: { $0.id == oldValue.selectedID })
                if previous != connection {
                    windowChanges.cardArtwork &+= 1
                    invalidateSearch(resetRecommendations: true)
                    pendingLibraryID = nil
                    invalidateContinuingSnapshot()
                    clearHomeContinuing()
                    clearBrowseSnapshots()
                    if !canKeepLiveBanner(from: previous, to: connection) { clearHomeRecommendations() }
                    provisionalLibraryIDs = []
                    accessibleHistoryLibraries = []
                    latestLibraryResponse = nil
                    restorePending = true
                    if loadedServerPage != nil { invalidateServerBrowse() }
                }
                for old in oldValue.connections where saved.connections.first(where: { $0.id == old.id }) != old {
                    cancelPlaybackReadbacks(for: old.id)
                    continuingCache?.remove(connectionID: old.id)
                }
            }
            if oldValue.applicationPreferences.sidebarCollapsed != applicationPreferences.sidebarCollapsed ||
                oldValue.applicationPreferences.sidebarWidth != applicationPreferences.sidebarWidth {
                windowChanges.sidebar &+= 1
            }
            if let session = toolbarRefreshSession, session.connection != connection { endToolbarRefresh() }
            player?.refreshMediaNavigation()
        }
    }
    @Published var libraries: [MediaLibrary] = [] {
        didSet { observeBrowserAccess(libraries.map(\.id)) }
    }
    @Published var items: [MediaItem] = [] {
        didSet {
            libraryRecentCache = nil
            if !searchUsesServerFeed { searchRowsChanged(from: oldValue, to: items) }
            catalogFacets = LibraryCatalogFacets(items: items)
            if !restoringVisitQuery { displayedItems = currentLibraryQuery.apply(to: items) }
        }
    }
    private var libraryRecentCache: [MediaItem]?
    @Published var continuing: [MediaItem] = []
    // A confirmed empty rail also replaces the loading placeholder.
    @Published private var homeContinuingScope: (libraryIDs: [String], homeLibraryID: String?)?
    var hasCachedHomeContinuing: Bool { homeContinuingScope != nil }
    var homeContinuingHasMultipleLibraries: Bool {
        libraries.count > 1 || (libraries.isEmpty && (homeContinuingScope?.libraryIDs.count ?? 0) > 1)
    }
    private var silentHomeRefresh = false
    // Display-only snapshots must never populate the authorized picker,
    // search directory, playback versions or the underlying library browser.
    @Published private(set) var homeSnapshot: ContinuingCache.BrowseEntry?
    private var aggregateSnapshots: [ContinuingCache.BrowseScope: ServerBrowseFeed.Catalog] = [:]
    // Until the first visit this is only a local preview, never evidence of
    // library membership for search, playback or changes to the collection.
    var preparedFavorites: ContinuingCache.BrowseEntry? { windowChanges.preparedOverview?.entry }
    private(set) var triedFavoritesPreview = false
    // The saved sidebar and its grid can be displayed while Views is in
    // flight. Neither is a grant for search, playback, or restoring a detail.
    @Published private var provisionalLibraries: [MediaLibrary] = []
    @Published private var pendingLibraryID: String?
    private var recentLibraries: [ContinuingCache.LibraryEntry] = []
    @Published private var libraryPreview: ContinuingCache.LibraryEntry? {
        didSet {
            if !searchUsesServerFeed { invalidateSearch() }
            previewFacets = libraryPreview.map { LibraryCatalogFacets(items: $0.items) }
            updatePreviewRows()
            libraryGridRevision &+= 1
        }
    }
    private var previewRows: [MediaItem] = []
    private var previewFacets: LibraryCatalogFacets?
    var libraryDisplayID: String { pendingLibraryID ?? selectedLibraryID }
    var libraryDisplayLibraries: [MediaLibrary] { libraries.isEmpty ? provisionalLibraries : libraries }
    private var usesLibraryGrid: Bool {
        page == "library" || page == "searchLibrary" || (page == "searchList" && searchSource == .library)
    }
    var showsLibraryPreview: Bool { libraryPreview != nil && libraryPreview?.libraryID == libraryDisplayID }
    var searchUsesLibraryPreview: Bool { usesLibraryGrid && hasSearchableLibrary && showsLibraryPreview }
    var libraryGridItems: [MediaItem] { showsLibraryPreview ? previewRows : displayedItems }
    var libraryGridCount: Int { showsLibraryPreview ? libraryPreview?.items.count ?? 0 : items.count }
    var libraryGridFacets: LibraryCatalogFacets { showsLibraryPreview ? previewFacets ?? catalogFacets : catalogFacets }
    var libraryGridSort: LibrarySortOrder {
        guard let pendingLibraryID, let connection else { return sortOrder }
        let identity = LibrarySortIdentity(connection: connection, libraryID: pendingLibraryID)
        return saved.librarySortPreferences.first(where: { $0.identity == identity })?.sort ?? applicationPreferences.defaultLibrarySort
    }
    private var browseRevision = 0
    var homeDisplayLibraries: [MediaLibrary] {
        libraries.isEmpty ? homeSnapshot?.homeLibraries ?? [] : libraries
    }
    var homeDisplayLibraryID: String {
        selectedLibraryID.isEmpty ? homeSnapshot?.homeLibraryID ?? "" : selectedLibraryID
    }
    var hasDisplayHomeLibrary: Bool { selectedLibrary != nil || homeSnapshot != nil }
    var showsCachedHome: Bool {
        homeSnapshot != nil && (catalogLoading || catalogFailed || libraryListPending)
    }
    var showsHomeCatalogFailure: Bool { catalogFailed && !(silentHomeRefresh && homeSnapshot != nil) }
    @Published private(set) var homeRecommendations: [MediaItem] = []
    private struct HomeRecommendationScope: Equatable {
        let connectionID: UUID
        let serverID: String
        let userID: String
        let libraryID: String
    }
    private var homeRecommendationScope: HomeRecommendationScope?
    // Adding another library to an otherwise identical profile does not
    // revoke the live, fully read banner in the currently selected library.
    // Disk and aggregate snapshots still require an exact match.
    private func canKeepLiveBanner(from previous: ServerConnection?, to next: ServerConnection?) -> Bool {
        guard var previous, let next, catalogComplete, selectedLibrary != nil,
              previous.libraryIDs.contains(selectedLibraryID),
              next.libraryIDs.starts(with: previous.libraryIDs) else { return false }
        previous.libraryIDs = next.libraryIDs
        return previous == next
    }

    private var currentHomeRecommendationScope: HomeRecommendationScope? {
        guard let connection, !homeDisplayLibraryID.isEmpty else { return nil }
        return HomeRecommendationScope(connectionID: connection.id, serverID: connection.serverID,
                                       userID: connection.userID, libraryID: homeDisplayLibraryID)
    }
    @Published var selectedLibraryID = "" {
        didSet {
            if selectedLibraryID != oldValue {
                if !searchUsesServerFeed { invalidateSearch(resetRecommendations: true) }
                if let prior = homeSnapshot?.homeLibraryID, prior != selectedLibraryID {
                    homeSnapshot = nil
                    clearHomeRecommendations()
                }
                if let expected = homeContinuingScope?.homeLibraryID, expected != selectedLibraryID {
                    clearHomeContinuing()
                }
                if oldValue.isEmpty, resolvingBrowsingLocation, toolbarRefreshSession?.generation == generation {
                    toolbarRefreshSession?.libraryID = selectedLibraryID
                } else { endToolbarRefresh() }
                restoreLibrarySort()
                browsingLocationChanged()
            }
        }
    }
    @Published var searchTerm = "" {
        didSet {
            if searchTerm != oldValue { invalidateSearch(resetRecommendations: true) }
            searchDraft = searchTerm
        }
    }
    // Typing only changes the native editor. Publishing a draft on the
    // whole model would also rebuild every mounted grid on each keystroke.
    private(set) var searchDraft: String {
        get { windowChanges.searchDraft }
        set { windowChanges.searchDraft = newValue }
    }
    private var searchPosition: BrowseVisit.SearchPosition {
        get { windowChanges.searchPosition }
        set { windowChanges.searchPosition = newValue }
    }
    var searchVisitID: UUID { searchPosition.id }
    var searchRecommendationOffset: Int { searchPosition.recommendationOffset }
    @Published private(set) var searchSource: BrowseDestination?
    @Published var query = "" { didSet { updateLibraryResults() } }
    @Published var filterYear: Int? { didSet { updateLibraryResults() } }
    @Published var filterGenre: String? { didSet { updateLibraryResults() } }
    @Published var watchFilter: LibraryWatchFilter = .all { didSet { updateLibraryResults() } }
    @Published var favoritesOnly = false { didSet { updateLibraryResults() } }
    @Published private var userStateWrite: (connection: ServerConnection, item: MediaItem)? {
        didSet { player?.refreshMediaNavigation() }
    }
    @Published private(set) var userStateError: String?
    private var userStateTask: Task<Void, Never>?
    private var changingPlayedAccount: (serverID: String, userID: String)?
    @Published var sortOrder: LibrarySortOrder = .nameAscending {
        didSet {
            guard sortOrder != oldValue else { return }
            rememberLibrarySort(previous: oldValue)
            updateLibraryResults()
        }
    }
    private var restoringLibrarySort = false
    private var restoringVisitQuery = false
    @Published private(set) var preferencesError: String?
    var applicationPreferences: ApplicationPreferences { saved.applicationPreferences }
    // Keyboard navigation observes the prepared rows, including equal-size
    // replacements and preview swaps, without walking the grid on every paint.
    private(set) var libraryGridRevision: UInt = 0
    @Published private(set) var displayedItems: [MediaItem] = [] {
        didSet { libraryGridRevision &+= 1 }
    }
    @Published private(set) var catalogFacets = LibraryCatalogFacets(items: [])
    private(set) var catalogComplete: Bool {
        get { windowChanges.catalogComplete }
        set { windowChanges.catalogComplete = newValue }
    }
    var catalogLoading: Bool { windowChanges.catalogLoad != .idle }
    // A complete, live rail remains usable during the tab-return check.
    // A partial read or a disk-only preview must never expose this link.
    var canOpenHomeLibraryRail: Bool {
        guard !catalogFailed, hasSearchableLibrary else { return false }
        return catalogComplete || (windowChanges.catalogLoad == .rechecking(libraryID: selectedLibraryID)
            && homeSnapshot?.homeLibraryID == selectedLibraryID)
    }
    private(set) var continuingLoading: Bool {
        get { windowChanges.continuingLoading }
        set { windowChanges.continuingLoading = newValue }
    }
    @Published private var resumeReadFailed = false

    var isAwaitingInitialCatalogRequest: Bool { windowChanges.libraryDiscovery == .awaitingLaunch }
    private var hasConfiguredLibraries: Bool { connection?.libraryIDs.isEmpty == false }
    var libraryListPending: Bool { hasConfiguredLibraries && windowChanges.libraryDiscovery != .idle }
    var catalogContentPending: Bool { hasConfiguredLibraries && (catalogLoading || isAwaitingInitialCatalogRequest) }
    var continuingContentPending: Bool {
        !hasCachedHomeContinuing && hasConfiguredLibraries && (isAwaitingInitialCatalogRequest || (connection?.usesCatalogResume == true ? catalogLoading : continuingLoading))
    }
    var continuingContentFailed: Bool {
        if silentHomeRefresh && hasCachedHomeContinuing { return false }
        return resumeReadFailed || (connection?.usesCatalogResume == true && catalogFailed)
    }
    @Published private(set) var catalogFailed = false
    @Published private(set) var serverContinuingItems: [MediaItem] = [] {
        didSet {
            if searchUsesServerFeed { searchRowsChanged(from: oldValue, to: serverContinuingItems) }
        }
    }
    private var activeCatalog: ServerBrowseFeed.Catalog? {
        get { windowChanges.activeCatalog }
        set {
            let previous = windowChanges.activeCatalog
            guard previous !== newValue else { return }
            windowChanges.activeCatalog = newValue
            guard searchUsesServerFeed else { return }
            if let old = previous?.entry, let new = newValue?.entry, old.libraryIDs == new.libraryIDs {
                searchRowsChanged(from: old.items, to: new.items)
            } else { invalidateSearch() }
        }
    }
    var serverBrowseCatalogItems: [MediaItem] { activeCatalog?.entry.items ?? [] }
    var serverRecentItems: [MediaItem] {
        loadedServerPage == "recent" ? activeCatalog?.recent ?? [] : []
    }
    var serverBrowseMissingDateCount: Int {
        loadedServerPage == "recent" ? activeCatalog?.missingDates ?? 0 : 0
    }
    // Only the foreground grid can present a season popover. Its artwork
    // stays grouped beneath a list search while search shows individual seasons.
    var seriesPosterGrid: SeriesPosterGrid? { page == "series" ? seriesListGrid : nil }
    var seriesListGrid: SeriesPosterGrid? {
        guard page == "series" || coveredSearchList == .series,
              serverBrowseComplete, canDisplayServerFeed(.series) else { return nil }
        let order = typeSort(for: .series)
        guard order == .nameAscending || order == .nameDescending else { return nil }
        return activeCatalog?.posters(order: order)
    }
    private(set) var serverBrowseLibraryIDs: [String] {
        get { windowChanges.serverBrowseLibraryIDs }
        set { windowChanges.serverBrowseLibraryIDs = newValue }
    }
    private(set) var serverBrowseLoading: Bool {
        get { windowChanges.serverBrowseLoading }
        set { windowChanges.serverBrowseLoading = newValue }
    }
    // A complete snapshot can be on screen while the next scan is running.
    var serverBrowseContentPending: Bool {
        hasConfiguredLibraries && !serverBrowseComplete && (serverBrowseLoading
            || (isAwaitingInitialCatalogRequest && serverFeedPage != nil && serverBrowseError == nil))
    }
    private(set) var serverBrowseComplete: Bool {
        get { windowChanges.serverBrowseComplete }
        set { windowChanges.serverBrowseComplete = newValue }
    }
    @Published private(set) var serverBrowseError: String?
    private var serverBrowseTask: Task<Void, Never>?
    private var serverBrowseGeneration = UUID()
    private var continuingSnapshot: ServerBrowseFeed.ContinuingSnapshot?
    private var continuingRevision = 0
    let continuingCache: ContinuingCache?
    private var continuingRestore: Task<Void, Never>?
    private var restorePending = true
    // An explicit refresh bypasses the last full list for display. Keep its
    // scope for revocation checks until a successful scan replaces it.
    private var bypassContinuingSnapshot = false
    // Provisional disk rows may open a detail, but never grant library access.
    private var provisionalLibraryIDs: Set<String> = []
    private var loadedServerPage: String?
    /// The list and its search share an in-flight feed. Type and date lists
    /// already read the ordinary catalog, so widening those searches is local.
    var coveredSearchList: BrowseDestination? {
        if page == "searchList" { return searchSource }
        if page == "searchServer", let source = searchSource,
           [.movies, .series, .other, .recent].contains(source) { return source }
        return nil
    }
    private var serverFeedPage: String? {
        if let source = coveredSearchList, source.isServerBrowse { return source.rawValue }
        return ServerBrowseFeed.isPage(page) ? page : nil
    }
    @Published private(set) var browseLevel = BrowseLevel.root {
        didSet { if browseLevel != oldValue { invalidateSearch() } }
    }
    var displaysBackButton: Bool {
        hasBackDestination && (detail != nil || (browseLevel != .root && BrowseDestination(rawValue: page)?.isSearch != true))
    }

    @BrowsePageSelection var page = "home" {
        willSet { if newValue != page { recordBrowserDeparture() } }
        didSet {
            if page != oldValue {
                if page != "home" { lastFavoritesTab = nil }
                settledHomeRefresh?.cancel()
                settledHomeRefresh = nil
                // Switching search scope doesn't leave the original visit. A
                // short-lived server search can be cancelled before /Views.
                if page != "home", BrowseDestination(rawValue: page)?.isSearch != true { pendingHomeCheck = nil }
                if !applyingBrowserNavigation, browseLevel != .root { browseLevel = .root }
                invalidateSearch(resetRecommendations: true)
                cancelResumeWatching()
                endToolbarRefresh()
                if searchSource != nil, BrowseDestination(rawValue: page)?.isSearch != true { searchSource = nil }
                if !usesLibraryGrid, pendingLibraryID != nil { pendingLibraryID = nil }
                syncLibraryPreview()
                // A transient error from a cacheless Home belongs to that
                // page. Each aggregate has its own read and failure state.
                if serverFeedPage != nil, automaticHomeError { displayError() }
            }
            // Selecting the already-visible Home is still an explicit request
            // and must cancel a pending restoration to a different page.
            let switchingTabs = (oldValue == "home" && page == "favorites") ||
                (oldValue == "favorites" && page == "home")
            let resumingHomeCheck = page == "home" && pendingHomeCheck == generation
            let returningToLiveHome = page == "home" && (switchingTabs || resumingHomeCheck) && hasReusableHomeCatalog
            browsingLocationChanged(coalesce: switchingTabs)
            if loadedServerPage != serverFeedPage {
                if serverFeedPage != nil {
                    refreshServerBrowse(verifiedLibraryIDs: nil, reuseSnapshot: true)
                } else { invalidateServerBrowse() }
            } else if page == oldValue, serverFeedPage != nil, !serverBrowseLoading, !serverBrowseComplete {
                refreshServerBrowse()
            }
            if page == "home", oldValue != page, !resolvingBrowsingLocation, !reusingSearchOriginCatalog || resumingHomeCheck,
               !catalogLoading, !continuingLoading, !isAwaitingInitialCatalogRequest,
               !userStateBusy, !userStateNeedsRefresh, detail == nil,
               homeSnapshot != nil || hasCachedHomeContinuing || (catalogFailed && silentHomeRefresh && canBrowseCurrentMedia) {
                if returningToLiveHome { refreshAfterTabSelection() }
                else { refresh(preservingHomeRecommendations: true, automatic: true) }
            }
        }
    }
    var loading: Bool {
        get { windowChanges.loading }
        set { windowChanges.loading = newValue }
    }
    @Published var total = 0
    private var automaticHomeError = false
    @Published var errorMessage: String? {
        didSet {
            automaticHomeError = false
            // A pending scroll layout can synchronously read the old value
            // inside @Published's willChange. Invalidate just the notice and
            // its inset readers after storage, keeping Combine's contract.
            if oldValue != errorMessage { windowChanges.noticeVersion &+= 1 }
        }
    }
    var presentedError: String? {
        _ = windowChanges.noticeVersion
        return errorMessage
    }
    var detail: MediaItem? {
        get { windowChanges.detail }
        set {
            let oldValue = windowChanges.detail
            // Keep navigation in the window's animation transaction. A
            // same-item readback only invalidates consumers of its fields.
            if oldValue?.id != newValue?.id || oldValue?.type != newValue?.type {
                objectWillChange.send()
            }
            if newValue != nil, windowChanges.preparedOverview == nil { lastFavoritesTab = nil }
            windowChanges.detail = newValue
            // A definitive rejection belongs to its detail. An unresolved
            // write, including failed local cleanup, still blocks the account.
            if userStateError != nil, !userStateNeedsRefresh, let oldValue,
               detail?.matchesPlaybackTarget(oldValue) != true {
                userStateError = nil
            }
            if detail?.id != oldValue?.id {
                if page == "home", pendingHomeCheck == generation { refreshAfterTabSelection() }
                detailFromHero = false
                if detailStartsFromBeginning { detailStartsFromBeginning = false }
                endToolbarRefresh()
            }
        }
    }
    private(set) var detailFromHero = false
    // A restart that needs a version choice belongs to this visit alone.
    @Published private(set) var detailStartsFromBeginning = false
    var detailLoading: Bool {
        get { windowChanges.detailLoading }
        set { windowChanges.detailLoading = newValue }
    }
    var isLoadingPresentedDetailMetadata: Bool {
        guard detailLoading, let id = windowChanges.detailMetadataID else { return false }
        return id == detail?.id
    }
    @Published private(set) var seasons: [MediaItem] = []
    @Published private(set) var episodes: [MediaItem] = []
    @Published private(set) var selectedSeasonID = ""
    @Published private(set) var seriesPresentation = SeriesPresentation()
    @Published private(set) var seriesLoading = false
    @Published private(set) var seriesError: String?
    private var displayedSequence: EpisodeSequence?
    // Keep the requested location for retries and history, separate from the
    // playable sequence. Only a successful read can publish an episode.
    private var pendingSeries: (connection: ServerConnection, location: DetailLocation)?
    private var detailEpisodeSequence: EpisodeSequence?
    private var detailHistory: [DetailLocation] = []
    private var detailOriginPage = "home"
    // Home has independently authorized hero, catalog and Resume entries.
    // Keep the root entry's scope through nested details and back/forward.
    private var detailFromHomeResume = false
    // The route itself already publishes the navigation. Keep history writes
    // local to readers of Back, Forward, sort order and recent search terms.
    private var browseHistory: BrowseHistory {
        get { windowChanges.browseHistory }
        set { windowChanges.browseHistory = newValue }
    }
    private var applyingBrowserNavigation = false
    private var reusingSearchOriginCatalog = false
    private var accessibleHistoryLibraries: Set<String> = []
    private var continuingLibrariesByItem: [String: Set<String>] = [:]
    private var libraryResponseRevision = 0
    private var latestLibraryResponse: [MediaLibrary]?
    private var homeAccessRevision = 0
    private enum CatalogScope: Hashable { case views, library(String), resume }
    private var deniedResumeGeneration: UUID?
    private var deniedCatalogScopes: Set<CatalogScope> = []
    var canBrowseCurrentMedia: Bool {
        !deniedCatalogScopes.contains(.views) && !deniedCatalogScopes.contains(.library(selectedLibraryID))
    }
    private var seriesGeneration = UUID()
    private var seriesTask: Task<Void, Never>?
    private var terminating = false
    @Published var showLogin = false
    @Published var reauthenticate: ServerConnection?
    private struct PlaybackReadback {
        let connectionID: UUID
        let task: Task<Void, Never>
        var newerIDs: Set<String> = []
    }
    private var playbackReadbacks: [MediaIdentity: PlaybackReadback] = [:]
    @Published var player: NativePlaybackController? {
        didSet {
            guard oldValue !== player else { return }
            oldValue?.refreshMediaNavigation()
            if let previous = oldValue?.connection { retireEarlierScans(for: previous) }
            if let player {
                let source = player.connection
                player.playbackPosterRevision = posterRevision
                player.episodeSwitchAllowed = { [weak self, weak player] in
                    guard let self, let player else { return false }
                    return self.allowsEpisodeSwitch(from: player)
                }
                player.refreshMediaNavigation()
                retireEarlierScans(for: source)
                let key = MediaIdentity(serverID: source.serverID, userID: source.userID, itemID: player.item.id)
                playbackReadbacks.removeValue(forKey: key)?.task.cancel()
                player.onPlaybackStopped = { [weak self, weak player] item in
                    guard let self, let player else { return }
                    // Replacing a window can finish the old stop after the next
                    // session for this very same item has already started.
                    if let current = self.player, current !== player,
                       current.connection.serverID == key.serverID, current.connection.userID == key.userID,
                       current.item.id == key.itemID { return }
                    self.readPlaybackState(item, key: key, source: source)
                }
            }
        }
    }
    @Published var launchingPlayback = false
    @Published private(set) var resumeLoadingID: String?
    private var resumeTask: Task<Void, Never>?
    private var resumeGeneration = UUID()
    /// Only pending direct-resume work belongs to browser navigation. An already
    /// playing window keeps its own playback intent when the user browses elsewhere.
    private var resumePlaybackIntent: UUID?
    /// A detail launch also depends on browse access, but unlike a direct
    /// resume, it needs its own metadata check and survives normal navigation.
    private var preparingBrowserPlayback: UUID?
    @Published var recoveryPrompt: RecoveryPrompt?
    @Published private(set) var posterRevision = UUID() {
        didSet { windowChanges.cardArtwork &+= 1 }
    }
    @Published private(set) var manualArtworkRefresh = 0 {
        didSet { windowChanges.cardArtwork &+= 1 }
    }
    /// Reject artwork from a request that lost access before the background was ready.
    @Published private(set) var windowArtworkRevision = UUID()
    // Preference callbacks can cause a synchronous paint. Store the palette
    // first, then invalidate its readers so they cannot pick up the old frame.
    private var retainedWindowPalette: WindowArtworkPalette? {
        didSet {
            guard oldValue != retainedWindowPalette else { return }
            if detailFromHero, retainedWindowPalette?.inheritsRecommendationPixels(from: oldValue) == true {
                windowChanges.artworkOwnership &+= 1
            } else {
                windowChanges.artwork &+= 1
            }
        }
    }
    // Deduplicate only while this banner (or its own HD detail) owns the field.
    // Returning from another film must restore even an unchanged, paused banner.
    private var lastHomeArtwork: (id: HomeArtworkSnapshot.ImageID, selectionID: UUID?)?
    private var paletteLibraryIDs: Set<String> = []
    var windowPalette: WindowArtworkPalette? {
        _ = windowChanges.artworkOwnership
        return visibleWindowPalette
    }
    var visibleWindowPalette: WindowArtworkPalette? {
        _ = windowChanges.artwork
        guard let palette = retainedWindowPalette,
              palette.scope.sharesArtworkAccess(with: HomeArtworkScope(model: self, requiresLibrary: false)) else { return nil }
        return palette
    }
    var windowColorField: NSImage? { visibleWindowPalette?.field }
    let diagnostics: SeatErrorRecorder
    private var storage: (any ApplicationPersisting)?
    private let subtitleArchive: SubtitleArchive
    private let credentials: CredentialAccess
    private let clientFactory: (ServerConnection, String, String) -> MediaServerClient
    private let focusPlayback: (() -> Void)?
    private let playbackLauncher: ((MediaItem, ServerConnection, PlaybackMode, String?, Int64) async -> Void)?
    private var storageErrorMessage: String?
    private var generation = UUID()
    private var detailGeneration = UUID()
    private var detailTask: Task<Void, Never>?
    private var playbackGeneration = UUID()
    private var playbackOpeningScreen: NSRect?
    private var browseTask: Task<Void, Never>?
    private var settledHomeRefresh: Task<Void, Never>?
    private var pendingHomeCheck: UUID?
    private struct ToolbarRefreshSession: Equatable {
        let generation: UUID
        let connection: ServerConnection
        let page: String
        var libraryID: String
        let detailID: String?
    }
    @Published private var toolbarRefreshSession: ToolbarRefreshSession?
    var isToolbarRefreshing: Bool {
        guard let session = toolbarRefreshSession else { return false }
        return session.generation == generation && session.connection == connection
            && session.page == page && session.libraryID == selectedLibraryID && session.detailID == detail?.id
    }
    private var tokens: [UUID: String] = [:]
    private enum CredentialSnapshot {
        case missing
        case token(String)
    }
    private struct PendingCredentialRestore {
        let snapshot: CredentialSnapshot
        let operationError: Error
    }
    private struct CredentialRestoreError: LocalizedError {
        let operationError: Error
        let restoreError: Error
        var errorDescription: String? {
            "\(operationError.localizedDescription)\n登录凭据恢复失败：\(restoreError.localizedDescription) 请重试；本次运行中恢复完成前不会继续使用此连接。重启后若凭据缺失，需要重新登录。"
        }
    }
    private var pendingCredentialRestores: [UUID: PendingCredentialRestore] = [:]
    private var playerWindow: PlaybackWindowController?
    private var resolvingBrowsingLocation = false
    private var startupResolutionPending = true
    private var volumeSaveTask: Task<Void, Never>?
    private var pendingPlaybackVolume: PlaybackVolumeState?
    private var revokingConnections: Set<UUID> = []
    private let invalidatePosters: @MainActor (UUID) -> Void
    var connection: ServerConnection? { saved.connections.first { $0.id == saved.selectedID } }
    var deviceID: String { saved.deviceID }
    var selectedLibrary: MediaLibrary? { libraries.first { $0.id == selectedLibraryID } }
    var hasActiveFilters: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filterYear != nil || filterGenre != nil || watchFilter != .all || favoritesOnly
    }
    var catalogStatus: String {
        if catalogComplete { return "完整片库 · 共 \(items.count) 项 · 匹配 \(displayedItems.count) 项" }
        if catalogFailed { return "目录未读完 · 已读取 \(items.count) / \(total) 项，当前结果不完整" }
        if catalogLoading { return total > 0 ? "正在读取完整片库 · \(items.count) / \(total) 项" : "正在读取完整片库…" }
        return "尚未读取片库"
    }
    private var currentLibraryQuery: LibraryQuery {
        LibraryQuery(text: query, year: filterYear, genre: filterGenre, watched: watchFilter,
                     sort: sortOrder, favoritesOnly: favoritesOnly)
    }
    private func updateLibraryResults() {
        guard !restoringVisitQuery else { return }
        displayedItems = currentLibraryQuery.apply(to: items)
        updatePreviewRows()
    }
    private func updatePreviewRows() {
        guard let libraryPreview else { previewRows = []; return }
        var criteria = currentLibraryQuery
        criteria.sort = libraryGridSort
        previewRows = criteria.apply(to: libraryPreview.items)
    }
    func clearLibraryFilters(resetSearch: Bool = true) {
        if resetSearch { searchTerm = "" }
        guard hasActiveFilters || !query.isEmpty else { return }
        // Avoid sorting a large cached catalog once for every filter.
        restoringVisitQuery = true
        query = ""; filterYear = nil; filterGenre = nil; watchFilter = .all; favoritesOnly = false
        restoringVisitQuery = false
        updateLibraryResults()
    }
    var displayedContinuing: [MediaItem] {
        guard connection?.usesCatalogResume == true, !hasCachedHomeContinuing else { return continuing }
        guard !resumeReadFailed, !terminating else { return [] }
        return Self.catalogHomeRows(items)
    }
    private static func catalogHomeRows(_ items: [MediaItem]) -> [MediaItem] {
        items.filter { ($0.isPlayable || $0.type == "Series") && $0.userData.resumePositionTicks > 0 }
    }
    // The home page's height depends on both independent requests. Library
    // browsing still becomes ready as soon as the catalog itself is loaded.
    var homeContentReady: Bool { !catalogLoading && !continuingLoading && !isAwaitingInitialCatalogRequest }

    init(storage: (any ApplicationPersisting)? = nil,
         credentials: CredentialAccess? = nil,
         clientFactory: @escaping (ServerConnection, String, String) -> MediaServerClient = { MediaServerClient(connection: $0, token: $1, deviceID: $2) },
         focusPlayback: (() -> Void)? = nil,
         playbackLauncher: ((MediaItem, ServerConnection, PlaybackMode, String?, Int64) async -> Void)? = nil,
         subtitleArchive: SubtitleArchive? = nil,
         continuingCache: ContinuingCache? = nil,
         errorLog: SeatErrorLog = .shared,
         invalidatePosters: @escaping @MainActor (UUID) -> Void = { PosterCache.shared.remove(connectionID: $0) }) {
        self.diagnostics = SeatErrorRecorder(log: errorLog)
        self.clientFactory = clientFactory
        self.focusPlayback = focusPlayback
        self.playbackLauncher = playbackLauncher
        self.invalidatePosters = invalidatePosters
        let resolvedStorage: (any ApplicationPersisting)?
        do { resolvedStorage = try storage ?? ApplicationStorage() }
        catch { resolvedStorage = nil }
        self.continuingCache = continuingCache ?? (resolvedStorage as? ApplicationStorage).map {
            ContinuingCache(directory: $0.directory)
        }
        // An injected in-memory/custom store must never silently access the
        // user's real credentials. Tests and custom stores inject their vault.
        self.credentials = credentials ?? (resolvedStorage as? ApplicationStorage).map {
            CredentialAccess.local(directory: $0.directory.appendingPathComponent("Credentials", isDirectory: true))
        } ?? CredentialAccess(read: { _ in throw CredentialStoreError.unavailable },
                              save: { _, _ in throw CredentialStoreError.unavailable },
                              remove: { _ in throw CredentialStoreError.unavailable })
        // A fully injected profile has no reason to probe the user's current or legacy profile.
        if let subtitleArchive {
            self.subtitleArchive = subtitleArchive
        } else {
            let support = (resolvedStorage as? ApplicationStorage)?.directory ?? ApplicationStorage.defaultDirectory()
            self.subtitleArchive = SubtitleArchive(directory: support.appendingPathComponent("SubtitleArchive", isDirectory: true))
        }
        do {
            guard let resolvedStorage else { throw ApplicationPersistenceError.unavailable }
            self.storage = resolvedStorage
            saved = try resolvedStorage.load()
            saved.applicationPreferences = saved.applicationPreferences.normalized
            sortOrder = saved.applicationPreferences.defaultLibrarySort
            if let connection {
                windowChanges.libraryDiscovery = .awaitingLaunch
                // Lay out the saved destination on the first frame. Its data
                // and library selection still require the live access check.
                if saved.applicationPreferences.startupPage == .lastBrowsed,
                   let location = saved.browsingLocations.first(where: { $0.belongs(to: connection) }),
                   let destination = BrowseDestination(rawValue: location.page), destination.isRestorable,
                   destination.isAvailable(on: connection),
                   destination.isServerBrowse || location.libraryID.map(connection.libraryIDs.contains) == true {
                    _page = BrowsePageSelection(wrappedValue: location.page)
                    if destination == .library { _pendingLibraryID = Published(initialValue: location.libraryID) }
                }
            }
        } catch {
            diagnostics.record(.storage, error: error)
            storageErrorMessage = "无法读取本地连接配置。为保护已有数据，未覆盖原配置。"
            errorMessage = storageErrorMessage; self.storage = nil
        }
    }
    func persist() throws { try write(saved) }

    func acceptHomeWindowPalette(_ snapshot: HomeArtworkSnapshot) {
        guard page == "home", detail == nil, !isToolbarRefreshing, applicationPreferences.showHomeRecommendations,
              snapshot.accessRevision == windowArtworkRevision, snapshot.matches(scope: HomeArtworkScope(model: self)),
              accessibleHistoryLibraries.contains(snapshot.scope.libraryID) || homeSnapshot?.homeLibraryID == snapshot.scope.libraryID,
              canBrowseCurrentMedia,
              homeRecommendationScope == currentHomeRecommendationScope,
              homeRecommendations.contains(where: { $0.id == snapshot.itemID }) else { return }
        if let previous = lastHomeArtwork, previous.id == snapshot.imageID,
           snapshot.selectionID == nil || previous.selectionID == snapshot.selectionID { return }
        lastHomeArtwork = (snapshot.imageID, snapshot.selectionID)
        let palette = WindowArtworkPalette(scope: snapshot.scope, accessRevision: snapshot.accessRevision,
            itemID: snapshot.itemID, field: snapshot.blurredBackground, source: .recommendation,
            sidebarField: snapshot.sidebarField, sidebarSource: snapshot.original?.source)
        guard retainedWindowPalette != palette else { return }
        paletteLibraryIDs = [snapshot.scope.libraryID]
        retainedWindowPalette = palette
    }

    func withdrawHomePreview(_ snapshot: HomeArtworkSnapshot) {
        guard lastHomeArtwork?.id == snapshot.imageID, retainedWindowPalette?.source == .recommendation,
              snapshot.accessRevision == windowArtworkRevision else { return }
        paletteLibraryIDs = []
        lastHomeArtwork = nil
        retainedWindowPalette = nil
    }

    func acceptWindowPalette(_ palette: WindowArtworkPalette) {
        guard palette.source == .detail, palette.belongsToOpenDetail(in: self), retainedWindowPalette != palette else { return }
        if let source = palette.sidebarSource, let detail {
            guard detail.artworkSources(for: .detailBackdrop).contains(source) else { return }
            // Back leaves the last HD colour on screen. On re-entry, skip
            // the preview only when this exact request can restore that image.
            if palette.isPreview, let previous = retainedWindowPalette, previous.source == .detail,
               previous.belongsToOpenDetail(in: self), previous.sidebarField != nil,
               let prior = previous.sidebarSource,
               PosterCache.shared.cachedDetailSource(for: detail, model: self, through: source) == prior { return }
        }
        // A non-hero detail uses a different navigation surface, even when
        // opened from a shelf for the same film. Returning to a visible banner
        // restores it through the regular sidebar dissolve, without refetching.
        if !detailFromHero || lastHomeArtwork?.id.itemID != palette.itemID || lastHomeArtwork?.id.scope != palette.scope {
            lastHomeArtwork = nil
        }
        paletteLibraryIDs = accessibleHistoryLibraries
        retainedWindowPalette = palette
    }

    func withdrawBackdropPalette(itemID: String, source: MediaArtworkSource) {
        // An ordinary detail retains its window gradient after losing its
        // backdrop. Only the recommendation's full-height field is withdrawn.
        guard detailFromHero, let current = retainedWindowPalette, current.sidebarField != nil,
              current.belongsToOpenDetail(in: self),
              current.itemID == itemID, current.sidebarSource == source else { return }
        paletteLibraryIDs = []
        retainedWindowPalette = nil
    }

    private func invalidateWindowPalette(remainingAccess: Set<String> = []) {
        windowArtworkRevision = UUID()
        if !paletteLibraryIDs.isEmpty && paletteLibraryIDs.isSubset(of: remainingAccess) { return }
        paletteLibraryIDs = []
        lastHomeArtwork = nil
        retainedWindowPalette = nil
    }
    @discardableResult
    func updateApplicationPreferences(_ preferences: ApplicationPreferences) -> Bool {
        var candidate = saved
        candidate.applicationPreferences = preferences.normalized
        do {
            try write(candidate)
            // Compare the entire normalized preference set so future settings
            // still invalidate all consumers when changed alongside the sidebar.
            var sidebarOnly = applicationPreferences
            sidebarOnly.sidebarWidth = candidate.applicationPreferences.sidebarWidth
            sidebarOnly.sidebarCollapsed = candidate.applicationPreferences.sidebarCollapsed
            let layoutOnly = candidate.applicationPreferences == sidebarOnly
            if layoutOnly {
                storedApplication = candidate
            } else {
                saved = candidate
            }
            if preferencesError != nil { preferencesError = nil }
            // A divider edit cannot change playback policy or supersede a
            // pending volume save from the active playback session.
            if layoutOnly { return true }
            player?.updateInterfacePreferences(candidate.applicationPreferences)
            if !candidate.applicationPreferences.rememberVolume {
                volumeSaveTask?.cancel(); volumeSaveTask = nil; pendingPlaybackVolume = nil
            } else if let player { rememberPlaybackVolume(player.volumeState, from: player) }
            return true
        } catch {
            preferencesError = error.localizedDescription
            return false
        }
    }
    func resetPlaybackWindow() {
        playerWindow?.resetGeometry()
    }

    func rememberPlaybackVolume(_ state: PlaybackVolumeState, from controller: NativePlaybackController) {
        guard player === controller, applicationPreferences.rememberVolume else { return }
        pendingPlaybackVolume = state.normalized
        volumeSaveTask?.cancel()
        volumeSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.flushPlaybackVolume()
        }
    }
    func flushPlaybackVolume() {
        volumeSaveTask?.cancel(); volumeSaveTask = nil
        guard let volume = pendingPlaybackVolume, applicationPreferences.rememberVolume else { return }
        guard volume != saved.playbackVolume else { pendingPlaybackVolume = nil; return }
        var candidate = saved; candidate.playbackVolume = volume
        do { try write(candidate); saved = candidate; pendingPlaybackVolume = nil }
        catch { preferencesError = error.localizedDescription }
    }
    var rememberedPlaybackVolume: PlaybackVolumeState { pendingPlaybackVolume ?? saved.playbackVolume }

    private var locationSaveTask: Task<Void, Never>?

    private func browsingLocationChanged(coalesce: Bool = false) {
        guard !resolvingBrowsingLocation else { return }
        // Explicit navigation while the initial request is loading wins over
        // restoration. Details and management pages are never persisted.
        startupResolutionPending = false
        rememberBrowsingLocation(coalesce: coalesce)
    }
    private func rememberBrowsingLocation(coalesce: Bool = false) {
        guard !resolvingBrowsingLocation, let connection, BrowseDestination(rawValue: page)?.isRestorable == true else { return }
        let library = libraries.contains { $0.id == selectedLibraryID } ? selectedLibraryID : nil
        guard BrowseDestination(rawValue: page)?.isLibraryList != true || library != nil else { return }
        let location = BrowsingLocation(connection: connection, page: page, libraryID: library)
        guard saved.browsingLocations.first(where: { $0.belongs(to: connection) }) != location else { return }
        // The last route has no visible readers. Updating it must not
        // invalidate every card, or force a file sync during a tab press.
        var locations = saved.browsingLocations.filter { !$0.belongs(to: connection) }
        locations.append(location)
        if coalesce {
            storedApplication.browsingLocations = locations
            locationSaveTask?.cancel()
            locationSaveTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.locationSaveTask = nil
                // Read the current profile, never replay an old account or
                // overwrite a setting that changed while the timer ran.
                do { try self.persist() }
                catch { self.preferencesError = error.localizedDescription }
            }
            return
        }
        var candidate = saved
        candidate.browsingLocations = locations
        do { try write(candidate); storedApplication.browsingLocations = locations }
        catch { preferencesError = error.localizedDescription }
    }
    private func resolveBrowsingLocation(available: [MediaLibrary], connection: ServerConnection) {
        resolvingBrowsingLocation = true
        if let requested = pendingLibraryID {
            pendingLibraryID = nil
            if available.contains(where: { $0.id == requested }) {
                selectedLibraryID = requested
            } else {
                libraryPreview = nil
                if page == "library" { page = "home" }
            }
        } else if startupResolutionPending, applicationPreferences.startupPage == .lastBrowsed,
           let location = saved.browsingLocations.first(where: { $0.belongs(to: connection) }),
           let destination = BrowseDestination(rawValue: location.page), destination.isRestorable,
           destination.isAvailable(on: connection) {
            if ServerBrowseFeed.isPage(location.page) {
                if let library = location.libraryID, available.contains(where: { $0.id == library }) { selectedLibraryID = library }
                page = location.page
            } else if let library = location.libraryID, available.contains(where: { $0.id == library }) {
                selectedLibraryID = library; page = location.page
            } else { page = "home" }
        }
        startupResolutionPending = false
        if !available.contains(where: { $0.id == selectedLibraryID }) {
            if !selectedLibraryID.isEmpty {
                clearLibraryFilters(resetSearch: serverFeedPage == nil)
                if BrowseDestination(rawValue: page)?.isLibraryList == true || page == "searchLibrary"
                    || (page == "searchList" && searchSource?.isLibraryList == true) {
                    page = "home"
                }
                if searchSource?.isLibraryList == true { searchSource = nil }
            }
            selectedLibraryID = available.first?.id ?? ""
        }
        resolvingBrowsingLocation = false
        rememberBrowsingLocation()
    }
    private var librarySortIdentity: LibrarySortIdentity? {
        guard let connection, !selectedLibraryID.isEmpty else { return nil }
        return LibrarySortIdentity(connection: connection, libraryID: selectedLibraryID)
    }
    private func restoreLibrarySort() {
        restoringLibrarySort = true
        defer { restoringLibrarySort = false }
        guard let identity = librarySortIdentity else {
            sortOrder = applicationPreferences.defaultLibrarySort
            return
        }
        if let existing = saved.librarySortPreferences.first(where: { $0.identity == identity }) {
            sortOrder = existing.sort
        } else {
            sortOrder = applicationPreferences.defaultLibrarySort
            // Remember the first visit too, so changing the app default never
            // silently rearranges a library the user already browsed.
            var candidate = saved
            candidate.librarySortPreferences.append(.init(identity: identity, sort: sortOrder))
            do { try write(candidate); saved = candidate }
            catch { preferencesError = error.localizedDescription }
        }
    }
    private func rememberLibrarySort(previous: LibrarySortOrder) {
        guard !restoringLibrarySort, !restoringVisitQuery, let identity = librarySortIdentity else { return }
        var candidate = saved
        candidate.librarySortPreferences.removeAll { $0.identity == identity }
        candidate.librarySortPreferences.append(.init(identity: identity, sort: sortOrder))
        do { try write(candidate); saved = candidate; preferencesError = nil }
        catch {
            restoringLibrarySort = true; sortOrder = previous; restoringLibrarySort = false
            preferencesError = error.localizedDescription
        }
    }
    private func write(_ candidate: SavedApplication) throws {
        guard let storage else {
            storageErrorMessage = ApplicationPersistenceError.unavailable.localizedDescription
            errorMessage = storageErrorMessage
            throw ApplicationPersistenceError.unavailable
        }
        do {
            try storage.save(candidate)
            // All profile commits include the most recent tab selection.
            locationSaveTask?.cancel()
            locationSaveTask = nil
            if let previous = storageErrorMessage, preferencesError == previous { preferencesError = nil }
            if let previous = storageErrorMessage, let message = errorMessage {
                let remaining = message.components(separatedBy: "\n").filter { $0 != previous }
                errorMessage = remaining.isEmpty ? nil : remaining.joined(separator: "\n")
            }
            storageErrorMessage = nil
        }
        catch {
            diagnostics.record(.storage, error: ApplicationPersistenceError.saveFailed)
            storageErrorMessage = ApplicationPersistenceError.saveFailed.localizedDescription
            errorMessage = storageErrorMessage
            throw ApplicationPersistenceError.saveFailed
        }
    }
    private func displayError(_ message: String? = nil) {
        let parts = [storageErrorMessage, message].compactMap { $0 }
        let text = parts.isEmpty ? nil : Array(NSOrderedSet(array: parts)).compactMap { $0 as? String }.joined(separator: "\n")
        if errorMessage != text { errorMessage = text }
        else { automaticHomeError = false }
    }

    private func displayHomeError(_ message: String, transient: Bool, hasFallback: Bool) {
        let silent = silentHomeRefresh && transient
        // A loaded catalog cannot stand in for a missing Resume response,
        // and an aggregate list reports its own errors independently.
        guard !silent || (!hasFallback && serverFeedPage == nil) else { return }
        displayError(message)
        automaticHomeError = silent
    }
    func client(for connection: ServerConnection) throws -> MediaServerClient {
        guard !revokingConnections.contains(connection.id) else { throw CertificateRevocationError.inProgress }
        try recoverCredentialIfNeeded(for: connection.id)
        // Requests launched after revocation must not revive a pin held by an older UI snapshot.
        var effectiveConnection = connection
        if let current = saved.connections.first(where: { $0.id == connection.id }) {
            // Reauthorizing a Plex machine can replace its route while keeping
            // the saved connection ID. Old artwork/tasks must not use the new token.
            guard current.baseURL == connection.baseURL, current.kind == connection.kind,
                  current.serverID == connection.serverID, current.userID == connection.userID
            else { throw MediaServerError.invalidScope }
            effectiveConnection.certificatePin = current.certificatePin
        }
        let token: String
        if let cached = tokens[connection.id] { token = cached }
        else { token = try credentials.read(connection.id); tokens[connection.id] = token }
        return clientFactory(effectiveConnection, token, saved.deviceID)
    }

    private func credentialSnapshot(for id: UUID) throws -> CredentialSnapshot {
        try recoverCredentialIfNeeded(for: id)
        // Snapshot persistent state, not the browsing cache: a damaged or
        // unreadable file must not be silently overwritten during re-login.
        do { return .token(try credentials.read(id)) }
        catch CredentialStoreError.notFound { return .missing }
    }

    private func restoreCredential(_ snapshot: CredentialSnapshot, for id: UUID) throws {
        switch snapshot {
        case .missing:
            try credentials.remove(id)
            tokens.removeValue(forKey: id)
        case .token(let token):
            try credentials.save(token, id)
            tokens[id] = token
        }
    }

    private func recoverCredentialIfNeeded(for id: UUID) throws {
        guard let pending = pendingCredentialRestores[id] else { return }
        do {
            try restoreCredential(pending.snapshot, for: id)
            pendingCredentialRestores.removeValue(forKey: id)
        } catch {
            tokens.removeValue(forKey: id)
            throw CredentialRestoreError(operationError: pending.operationError, restoreError: error)
        }
    }

    private func rollbackCredential(_ snapshot: CredentialSnapshot, for id: UUID, after operationError: Error) throws {
        do { try restoreCredential(snapshot, for: id) }
        catch {
            tokens.removeValue(forKey: id)
            pendingCredentialRestores[id] = PendingCredentialRestore(snapshot: snapshot, operationError: operationError)
            let failure = CredentialRestoreError(operationError: operationError, restoreError: error)
            displayError(failure.localizedDescription)
            throw failure
        }
    }

    func add(_ authenticated: AuthenticatedServer, libraryIDs: [String], name: String) throws {
        var connection = authenticated.connection
        connection.libraryIDs = libraryIDs
        if !name.trimmingCharacters(in: .whitespaces).isEmpty { connection.name = name }
        let previousConnection = saved.connections.first {
            guard $0.serverID == connection.serverID, $0.userID == connection.userID else { return false }
            // An authorized Plex machine can be reached over several direct URLs.
            // Its account and machine IDs stay stable when the chosen route changes.
            if $0.kind == .plex && connection.kind == .plex { return true }
            return $0.baseURL == connection.baseURL
        }
        if let old = previousConnection { connection.id = old.id }
        var candidate = saved
        candidate.connections.removeAll { $0.id == connection.id }
        candidate.connections.append(connection)
        candidate.selectedID = connection.id
        let previousCredential = try credentialSnapshot(for: connection.id)
        try credentials.save(authenticated.token, connection.id)
        do { try write(candidate) }
        catch {
            // Configuration and local credentials form one user action.
            try rollbackCredential(previousCredential, for: connection.id, after: error)
            throw error
        }
        // Reauthentication can keep the same connection UUID and certificate.
        if previousConnection == connection {
            cancelPlaybackReadbacks(for: connection.id)
            continuingCache?.remove(connectionID: connection.id)
        }
        invalidateContinuingSnapshot()
        clearHomeContinuing()
        clearBrowseSnapshots()
        saved = candidate; tokens[connection.id] = authenticated.token
        if previousConnection != nil || connection.certificatePin != nil {
            invalidatePosters(connection.id); posterRevision = UUID()
        }
        showLogin = false; reauthenticate = nil
        activateSelection()
    }
    func switchConnection(_ id: UUID) {
        guard saved.selectedID != id, saved.connections.contains(where: { $0.id == id }) else { return }
        var candidate = saved; candidate.selectedID = id
        do { try write(candidate); saved = candidate }
        catch { return }
        activateSelection()
    }
    private func activateSelection() {
        invalidateWindowPalette()
        deniedCatalogScopes.removeAll()
        browseHistory = BrowseHistory()
        browseLevel = .root
        invalidateServerBrowse()
        invalidatePlaybackIntent()
        userStateError = nil
        startupResolutionPending = false; resolvingBrowsingLocation = true
        page = "home"; clearLibraryFilters(); dismissDetail(); selectedLibraryID = ""
        libraries = []
        resolvingBrowsingLocation = false
        refresh(automatic: true)
    }
    /// A catalog belongs to one connection, user and library. Invalidate synchronously before
    /// starting any asynchronous work so late replies cannot repopulate a different scope.
    private func beginCatalogRequest(discoverLibraries: Bool = false, preservingHomeRecommendations: Bool = false,
                                     retainingLiveCatalog: Bool = false) -> UUID {
        settledHomeRefresh?.cancel()
        settledHomeRefresh = nil
        pendingHomeCheck = nil
        browseTask?.cancel()
        let requestID = UUID(); generation = requestID
        windowChanges.libraryDiscovery = discoverLibraries ? .fetching : .idle
        if resumeReadFailed { resumeReadFailed = false }
        if catalogFailed { catalogFailed = false }
        catalogComplete = false; continuingLoading = true
        windowChanges.catalogLoad = retainingLiveCatalog ? .rechecking(libraryID: selectedLibraryID) : .reading
        syncLibraryPreview()
        if !retainingLiveCatalog { clearCatalogRows() }
        loading = true
        if !preservingHomeRecommendations { clearHomeRecommendations() }
        displayError()
        return requestID
    }
    private func clearCatalogRows() {
        if !items.isEmpty { items = [] }
        if total != 0 { total = 0 }
    }
    private func clearHomeRecommendations() {
        homeRecommendations = []; homeRecommendationScope = nil
    }
    private func endToolbarRefresh() {
        if toolbarRefreshSession != nil { toolbarRefreshSession = nil }
    }

    func refreshFromToolbar() {
        guard let connection, browserNavigationAllowed, !userStateBusy else { return }
        // Dismiss a retained grid once. A refresh of Home must not remount
        // it behind the toolbar cover or retry its posters when the cover lifts.
        lastFavoritesTab = nil
        manualArtworkRefresh &+= 1
        refresh(preservingHomeRecommendations: true, automatic: false)
        let session = ToolbarRefreshSession(generation: generation, connection: connection, page: page,
                                           libraryID: selectedLibraryID, detailID: detail?.id)
        toolbarRefreshSession = session
        // Each task has already started. The catalog task also joins its
        // continuing-items request. Observe these exact jobs without taking
        // ownership of later automatic or route-specific refreshes.
        let jobs = [browseTask, serverBrowseTask, detailTask, seriesTask].compactMap { $0 }
        // Give an explicit click a visible loading state even for a very fast NAS.
        // Slow requests consume this interval while they run.
        let earliestReveal = ContinuousClock.now.advanced(by: .milliseconds(240))
        Task { [weak self] in
            for job in jobs {
                await job.value
                guard self?.toolbarRefreshSession?.generation == session.generation else { return }
            }
            try? await Task.sleep(until: earliestReveal, clock: .continuous)
            if self?.toolbarRefreshSession?.generation == session.generation { self?.endToolbarRefresh() }
        }
    }

    func refresh(preservingHomeRecommendations: Bool = false, automatic: Bool? = nil) {
        refresh(preservingHomeRecommendations: preservingHomeRecommendations, automatic: automatic,
                retainingLiveCatalog: false)
    }

    private func refresh(preservingHomeRecommendations: Bool, automatic: Bool?, retainingLiveCatalog: Bool) {
        guard !terminating else { return }
        silentHomeRefresh = automatic ?? (isAwaitingInitialCatalogRequest && !serverBrowseComplete)
        if !silentHomeRefresh { bypassContinuingSnapshot = true }
        invalidateServerBrowse()
        let retainedScope = (preservingHomeRecommendations || silentHomeRefresh) && homeRecommendationScope == currentHomeRecommendationScope
            ? homeRecommendationScope : nil
        let requestID = beginCatalogRequest(discoverLibraries: connection != nil, preservingHomeRecommendations: retainedScope != nil,
                                            retainingLiveCatalog: retainingLiveCatalog)
        guard let connection else { startupResolutionPending = false; page = "home"; loading = false; windowChanges.catalogLoad = .idle; continuingLoading = false; return }
        if serverFeedPage != nil { refreshServerBrowse(verifiedLibraryIDs: nil, reuseSnapshot: silentHomeRefresh) }
        if let detail { showDetail(detail) }
        browseTask = Task {
            var checkingViews = false
            do {
                try Task.checkCancellation()
                let api = try client(for: connection)
                await restoreHomeAndContinuingIfNeeded(for: connection)
                try Task.checkCancellation()
                await restoreLibraryIfNeeded(connection, requestID: requestID)
                try Task.checkCancellation()
                try await reconcilePendingUserState(api: api, connection: connection)
                try Task.checkCancellation()
                checkingViews = true
                let revision = libraryResponseRevision
                let response = try await api.libraries().filter { connection.libraryIDs.contains($0.id) }
                try Task.checkCancellation()
                guard generation == requestID else { return }
                let available = currentLibraryResponse(response, startingRevision: revision)
                deniedCatalogScopes.remove(.views)
                // A tab return can retain the already verified selection while
                // checking it. Never carry its rows to a replacement library.
                if retainingLiveCatalog && !available.contains(where: { $0.id == selectedLibraryID }) {
                    clearCatalogRows()
                }
                // Reconcile grants and retire provisional data on every reply,
                // including an identical list. Only publish a changed picker.
                if libraries == available {
                    observeBrowserAccess(available.map(\.id))
                } else {
                    libraries = available
                }
                windowChanges.libraryDiscovery = .idle
                resolveBrowsingLocation(available: available, connection: connection)
                // A removed library may resolve to a different one after the Views
                // response. Never carry the previous library's banner into it.
                let canRetain = homeRecommendationScope != nil && homeRecommendationScope == currentHomeRecommendationScope
                if !canRetain { clearHomeRecommendations() }
                async let resumeError = loadContinuing(api: api, requestID: requestID)
                if let library = selectedLibrary {
                    await loadCatalog(api: api, libraryID: library.id, requestID: requestID,
                                      retainingRecommendationIDs: canRetain ? homeRecommendations.map(\.id) : [],
                                      retainingLiveCatalog: retainingLiveCatalog)
                } else {
                    catalogComplete = true; windowChanges.catalogLoad = .idle; loading = false
                }
                try Task.checkCancellation()
                guard generation == requestID else { return }
                let message = await resumeError
                guard generation == requestID else { return }
                if let message, !catalogFailed, !(silentHomeRefresh && usesLibraryGrid) {
                    displayHomeError(message.text, transient: message.transient, hasFallback: hasCachedHomeContinuing)
                } else if message == nil {
                    await prepareFavoritesPreview(for: connection, requestID: requestID)
                }
            } catch is CancellationError { }
            catch {
                if generation == requestID {
                    diagnostics.record(.refresh, error: error)
                    windowChanges.libraryDiscovery = .idle
                    if retainingLiveCatalog { clearCatalogRows() }
                    resumeReadFailed = true
                    discardDeniedBrowseHistory(error, catalog: checkingViews ? .views : nil)
                    let transient = ServerBrowseFeed.canRetainSnapshot(after: error)
                    if transient { bypassContinuingSnapshot = false }
                    if startupResolutionPending {
                        startupResolutionPending = false
                        if !showsLibraryPreview && (serverFeedPage == nil || (!serverBrowseComplete && !serverBrowseLoading)) {
                            resolvingBrowsingLocation = true
                            pendingLibraryID = nil
                            page = "home"
                            resolvingBrowsingLocation = false
                        }
                    }
                    displayHomeError(error.localizedDescription, transient: transient,
                                     hasFallback: usesLibraryGrid ? showsLibraryPreview : hasCachedHomeContinuing || homeSnapshot != nil)
                    catalogFailed = true; windowChanges.catalogLoad = .idle; continuingLoading = false; loading = false
                }
            }
        }
    }
    private func loadContinuing(api: MediaServerClient, requestID: UUID) async -> (text: String, transient: Bool)? {
        let scanRevision = continuingRevision
        defer {
            // An older cancelled response must not mark the next source's home
            // geometry ready while its own resume request is still in flight.
            if generation == requestID { continuingLoading = false }
        }
        do {
            try Task.checkCancellation()
            guard generation == requestID else { return nil }
            guard let connection, !connection.usesCatalogResume else { return nil }
            while generation == requestID, deniedResumeGeneration != requestID {
                let revision = homeAccessRevision
                let scope = libraries.map(\.id)
                var recent: [MediaItem] = []
                var owners: [String: Set<String>] = [:]
                let authorized = connection.libraryIDs.filter {
                    accessibleHistoryLibraries.contains($0) && !deniedCatalogScopes.contains(.library($0))
                }
                do {
                    var requested: Set<String> = []
                    for library in authorized where requested.insert(library).inserted {
                        guard generation == requestID, revision == homeAccessRevision else { break }
                        let rows = try await api.resumeItems(libraryIDs: [library])
                        try Task.checkCancellation()
                        guard generation == requestID, deniedResumeGeneration != requestID,
                              scanRevision == continuingRevision else { return nil }
                        for item in rows {
                            if owners[item.id] == nil { recent.append(item) }
                            owners[item.id, default: []].insert(library)
                        }
                    }
                } catch {
                    if revision != homeAccessRevision { continue }
                    throw error
                }
                guard generation == requestID, deniedResumeGeneration != requestID,
                      scanRevision == continuingRevision else { return nil }
                // An aggregate page may have discovered a narrower role while
                // Resume was in flight. Retry with the current libraries only.
                guard revision == homeAccessRevision, scope == libraries.map(\.id) else { continue }
                continuingLibrariesByItem = owners
                publishHomeContinuing(recent, connection: connection)
                if resumeReadFailed { resumeReadFailed = false }
                return nil
            }
        } catch is CancellationError { }
        catch {
            guard generation == requestID, deniedResumeGeneration != requestID else { return nil }
            diagnostics.record(.refresh, error: error)
            resumeReadFailed = true
            // A transport failure leaves the last confirmed rows usable. An
            // explicit access denial must also retire their authorization.
            let transient = ServerBrowseFeed.canRetainSnapshot(after: error)
            if transient { bypassContinuingSnapshot = false }
            discardDeniedBrowseHistory(error, catalog: .resume)
            return ("继续观看暂时无法加载，媒体库仍可浏览。\n" + error.localizedDescription, transient)
        }
        return nil
    }
    private func loadCatalog(api: MediaServerClient, libraryID: String, requestID: UUID,
                             retainingRecommendationIDs: [String] = [], retainingLiveCatalog: Bool = false) async {
        do {
            try Task.checkCancellation()
            let revision = browseRevision
            let refreshingGrid = showsLibraryPreview
            let revalidating = retainingLiveCatalog || refreshingGrid || (homeSnapshot != nil && silentHomeRefresh)
            let result = try await api.libraryCatalog(libraryID: libraryID) { [weak self] snapshot in
                guard !revalidating else { return }
                await self?.acceptCatalog(snapshot, libraryID: libraryID, requestID: requestID, revision: revision)
            }
            try Task.checkCancellation()
            guard generation == requestID, selectedLibraryID == libraryID else { return }
            // Keep the patched preview when a scan began before a player or
            // state change. This also covers catalogs still on their first page.
            if revision != browseRevision {
                catalogFailed = true
                windowChanges.catalogLoad = .idle
                loading = false
                return
            }
            deniedCatalogScopes.remove(.library(libraryID))
            acceptCatalog(result, libraryID: libraryID, requestID: requestID, revision: revision)
            if libraryPreview != nil { libraryPreview = nil }
            if let connection, connection.usesCatalogResume, deniedResumeGeneration != requestID {
                publishHomeContinuing(Self.catalogHomeRows(result.items), connection: connection)
            }
            // The final snapshot is also delivered through onProgress. Choose once
            // here so a completed load cannot reshuffle the visible banner twice.
            let recommendations = HomeRecommendationSelection.select(from: result.items, retainingIDs: retainingRecommendationIDs)
            if homeRecommendations != recommendations { homeRecommendations = recommendations }
            homeRecommendationScope = currentHomeRecommendationScope
            if revision == browseRevision, result.isComplete, canCacheContinuing, let connection, hasSearchableLibrary {
                let entry = ContinuingCache.LibraryEntry(libraries: libraries, libraryID: libraryID, items: result.items)
                if !recentLibraries.contains(where: { $0.libraryID == libraryID && $0.libraries == libraries && $0.items == result.items }) {
                    rememberLibrary(entry)
                    continuingCache?.saveLibrary(entry, for: connection)
                }
                let recent = Array(browseItems(for: .libraryRecent).prefix(12))
                let snapshot = ContinuingCache.BrowseEntry(libraryIDs: libraries.map(\.id),
                    items: recent.isEmpty ? Array(result.items.prefix(12)) : recent,
                    homeLibraryID: libraryID, homeLibraries: libraries,
                    recommendations: homeRecommendations, homeFallback: recent.isEmpty)
                if homeSnapshot != snapshot { homeSnapshot = snapshot }
                continuingCache?.saveBrowse(snapshot, scope: .home, for: connection)
            }
        } catch is CancellationError { return }
        catch {
            guard generation == requestID, selectedLibraryID == libraryID else { return }
            if retainingLiveCatalog { clearCatalogRows() }
            diagnostics.record(.refresh, error: error)
            discardDeniedBrowseHistory(error, catalog: .library(libraryID))
            catalogFailed = true; catalogComplete = false
            let transient = ServerBrowseFeed.canRetainSnapshot(after: error)
            if transient {
                bypassContinuingSnapshot = false
            } else if let connection {
                recentLibraries.removeAll { $0.libraryID == libraryID }
                if libraryPreview?.libraryID == libraryID { libraryPreview = nil }
                continuingCache?.removeLibrary(libraryID, connectionID: connection.id)
            }
            let fallback = usesLibraryGrid ? showsLibraryPreview : homeSnapshot != nil
            let message = showsLibraryPreview ? "片库更新失败，显示上次的内容。" : "完整媒体库读取未完成，当前搜索和筛选结果可能有遗漏。请重试。"
            displayHomeError(message + "\n" + error.localizedDescription, transient: transient, hasFallback: fallback)
        }
        guard generation == requestID else { return }
        windowChanges.catalogLoad = .idle; loading = false
    }
    private func acceptCatalog(_ snapshot: LibraryCatalogSnapshot, libraryID: String, requestID: UUID, revision: Int) {
        guard generation == requestID, selectedLibraryID == libraryID, revision == browseRevision else { return }
        // Completion can repeat the last progress page. Keep the prepared
        // facets and sorted grid when only the completion state changes.
        if items != snapshot.items { items = snapshot.items }
        if total != snapshot.total { total = snapshot.total }
        if catalogComplete != snapshot.isComplete { catalogComplete = snapshot.isComplete }
    }
    func searchChanged() { /* Search is local and always includes every fetched page. */ }

    var hasSearchableLibrary: Bool {
        pendingLibraryID == nil && canBrowseCurrentMedia && !selectedLibraryID.isEmpty && selectedLibrary != nil
            && connection?.libraryIDs.contains(selectedLibraryID) == true
    }

    /// An aggregate can finish discovery before the independent Home request.
    /// Only a verified, still-selected feed can be searched in that interval.
    var hasSearchableServerFeed: Bool {
        guard let connection, serverFeedPage != nil, !serverBrowseLibraryIDs.isEmpty else { return false }
        let ids = Set(serverBrowseLibraryIDs)
        return ids.isSubset(of: accessibleHistoryLibraries) && ids.isSubset(of: connection.libraryIDs)
    }

    // A provisional snapshot is only a presentation of its own route. In
    // particular it does not widen search or grant access to a library.
    private func canDisplayServerFeed(_ destination: BrowseDestination) -> Bool {
        hasSearchableServerFeed || (page == destination.rawValue && loadedServerPage == page && serverBrowseComplete)
    }

    func openLibraryRecent() {
        guard hasSearchableLibrary else { return }
        navigate(to: BrowseDestination.libraryRecent.rawValue, level: .shelf)
    }

    func typeSort(for destination: BrowseDestination) -> LibrarySortOrder {
        browseHistory.typeSorts[destination] ?? .nameAscending
    }

    func setTypeSort(_ order: LibrarySortOrder, for destination: BrowseDestination) {
        guard destination.supportsTypeSort, connection != nil, typeSort(for: destination) != order else { return }
        browseHistory.typeSorts[destination] = order
    }

    /// A list search uses the same ordering and membership as its source,
    /// including episodes only fetched by the favorites and resume endpoints.
    var favoriteGroups: [SearchPresentation.Group] {
        guard loadedServerPage == "favorites", canDisplayServerFeed(.favorites) else { return [] }
        return activeCatalog?.favoriteGroups ?? []
    }

    func browseItems(for destination: BrowseDestination) -> [MediaItem] {
        if destination.isServerBrowse && !canDisplayServerFeed(destination) { return [] }
        switch destination {
        case .libraryRecent:
            guard hasSearchableLibrary else { return [] }
            if let libraryRecentCache { return libraryRecentCache }
            let recent = ServerBrowseFeed.recent(items)
            libraryRecentCache = recent
            return recent
        case .favorites:
            if let category = browseLevel.category {
                return favoriteGroups.first { $0.category == category }?.items ?? []
            }
            return serverBrowseCatalogItems
        case .continuing: return serverContinuingItems
        case .recent: return serverRecentItems
        case .movies, .series, .other:
            return activeCatalog?.rows(destination, order: typeSort(for: destination)) ?? []
        default: return []
        }
    }

    var searchUsesServerFeed: Bool { serverFeedPage != nil }
    var searchFeedID: UUID? { searchUsesServerFeed ? serverBrowseGeneration : nil }
    var searchDirectory: [MediaItem] {
        if page == "searchServer" { return hasSearchableServerFeed ? serverBrowseCatalogItems : [] }
        guard page == "searchLibrary", hasSearchableLibrary else { return [] }
        return searchUsesLibraryPreview ? libraryPreview?.items ?? [] : items
    }

    // Revisions follow the rows, not just the catalog request. A response
    // can add another page or revise a favorite without changing the feed ID.
    private var searchRevision: UInt = 0
    private var cachedSearch: (id: SearchPresentation.Request.ID, batch: SearchPresentation.Batch)?

    private func searchRowsChanged(from previous: [MediaItem], to current: [MediaItem]) {
        // The final page arrives twice, via progress and completion. A change
        // to season origins alone doesn't affect individual search rows either.
        guard previous != current else { return }
        invalidateSearch(keepingMatches: SearchPresentation.isExtension(of: previous, in: current))
    }

    private func invalidateSearch(resetRecommendations: Bool = false, keepingMatches: @autoclosure () -> Bool = false) {
        searchRevision &+= 1
        if cachedSearch != nil, !keepingMatches() { cachedSearch = nil }
        if resetRecommendations, searchRecommendationOffset != 0 || BrowseDestination(rawValue: page)?.isSearch == true {
            searchPosition = .init()
        }
    }

    func advanceSearchRecommendations() {
        guard browserNavigationAllowed, detail == nil,
              searchTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let count = searchDirectory.count
        guard count > 1 else { return }
        let stride = min(SearchPresentation.recommendationCount, count - 1)
        searchPosition = .init(recommendationOffset: (searchRecommendationOffset + stride) % count)
    }

    private func searchRequest(offset: Int? = nil) -> SearchPresentation.Request? {
        let term = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope: SearchPresentation.Request.Scope
        let rows: [MediaItem]
        if page == "searchList" {
            guard let source = searchSource,
                  source.isLibraryList ? hasSearchableLibrary : hasSearchableServerFeed else { return nil }
            if source == .library {
                var criteria = currentLibraryQuery
                let useGrid = searchTerm == criteria.text
                criteria.text = searchTerm
                scope = .library(criteria: criteria, useGrid: useGrid)
                if useGrid { rows = libraryGridItems }
                else { rows = searchUsesLibraryPreview ? libraryPreview?.items ?? [] : items }
            } else {
                scope = .list(source, query: term, order: source.supportsTypeSort ? typeSort(for: source) : nil)
                rows = browseItems(for: source)
            }
        } else {
            guard (page == "searchLibrary" && hasSearchableLibrary) ||
                  (page == "searchServer" && hasSearchableServerFeed) else { return nil }
            scope = .directory(query: term, offset: offset ?? searchRecommendationOffset)
            rows = searchDirectory
        }
        return .init(id: .init(revision: searchRevision, scope: scope), rows: rows)
    }

    // SwiftUI requests a cheap placeholder for expensive scans, then drives
    // preparation with .task(id:). Never publish during body evaluation.
    func searchPresentation() -> SearchPresentation.Batch {
        guard let request = searchRequest() else { return .init() }
        if let cachedSearch, cachedSearch.id == request.id { return cachedSearch.batch }
        if request.needsPreparation {
            let preview = cachedSearch?.id.scope == request.id.scope ? cachedSearch?.batch : nil
            return .init(pendingID: request.id, showing: preview)
        }
        return evaluateSearch(request)
    }

    func prepareSearch(_ id: SearchPresentation.Request.ID?) async {
        guard let id, !Task.isCancelled, let request = searchRequest(), request.id == id,
              request.needsPreparation, cachedSearch?.id != id,
              let batch = await request.prepare(), !Task.isCancelled,
              searchRequest()?.id == id, cachedSearch?.id != id else { return }
        objectWillChange.send()
        cachedSearch = (id, batch)
    }

    private func evaluateSearch(_ request: SearchPresentation.Request) -> SearchPresentation.Batch {
        if let cachedSearch, cachedSearch.id == request.id { return cachedSearch.batch }
        let batch = request.evaluate(checkCancellation: {})
        cachedSearch = (request.id, batch)
        return batch
    }

    func searchResults(offset: Int? = nil) -> [MediaItem] {
        guard let request = searchRequest(offset: offset) else { return [] }
        return evaluateSearch(request).items
    }

    func editSearchDraft(_ value: String) {
        if value.isEmpty {
            if !searchDraft.isEmpty, searchTerm.isEmpty { searchPosition = .init() }
            searchTerm = ""
        } else {
            searchDraft = value
        }
    }

    @discardableResult
    func submitSearchDraft() -> Bool {
        let term = searchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return false }
        if BrowseDestination(rawValue: page)?.isSearch == true, connection != nil {
            browseHistory.rememberSearch(term)
        }
        if searchTerm == term { searchPosition = .init() }
        searchTerm = term
        return true
    }

    var recentSearches: [String] { browseHistory.recentSearches }

    func forgetSearch(_ term: String? = nil) { browseHistory.forgetSearch(term) }

    func repeatSearch(_ term: String) {
        guard detail == nil, BrowseDestination(rawValue: page)?.isSearch == true,
              recentSearches.contains(term) else { return }
        editSearchDraft(term)
        submitSearchDraft()
    }

    private func clearHomeContinuing() {
        homeContinuingScope = nil
        continuingLibrariesByItem = [:]
        if !continuing.isEmpty { continuing = [] }
    }

    private func publishHomeContinuing(_ rows: [MediaItem], connection: ServerConnection) {
        let ids = libraries.map(\.id)
        let homeID = connection.usesCatalogResume ? selectedLibraryID : nil
        if rows != continuing { continuing = rows }
        if ids.isEmpty {
            if homeContinuingScope != nil { homeContinuingScope = nil }
        } else if homeContinuingScope?.libraryIDs != ids || homeContinuingScope?.homeLibraryID != homeID {
            homeContinuingScope = (ids, homeID)
        }
        guard !ids.isEmpty, canCacheContinuing, self.connection == connection,
              !ids.contains(where: { deniedCatalogScopes.contains(.library($0)) }) else { return }
        continuingCache?.save(.init(libraryIDs: ids, homeLibraryID: homeID, items: rows), scope: .home, for: connection)
    }

    // Both network routes first verify local credentials, then join one disk read.
    // Neither route can publish an older disk response after live results.
    private func restoreHomeAndContinuingIfNeeded(for connection: ServerConnection) async {
        if let continuingRestore { await continuingRestore.value; return }
        guard restorePending, latestLibraryResponse == nil, let continuingCache, self.connection == connection else { return }
        restorePending = false
        // Reads are provisional even when a mutation still needs read-only
        // reconciliation. They never enable playback or grant library access.
        let revision = browseRevision
        let task = Task {
            @MainActor func selected(_ ids: [String]) -> String? {
                let last = applicationPreferences.startupPage == .lastBrowsed && startupResolutionPending
                    ? saved.browsingLocations.first(where: {
                        guard $0.belongs(to: connection), let destination = BrowseDestination(rawValue: $0.page) else { return false }
                        return destination.isRestorable && destination.isAvailable(on: connection)
                    })?.libraryID : nil
                return last.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
            }
            let banner = await continuingCache.loadBrowse(.home, for: connection)
            guard !Task.isCancelled, self.connection == connection else { return }
            if let banner {
                provisionalLibraryIDs.formUnion(banner.libraryIDs)
                if canPresentSnapshots { provisionalLibraries = banner.homeLibraries }
                if revision == browseRevision, canPresentSnapshots, banner.homeLibraryID == selected(banner.libraryIDs) {
                    homeSnapshot = banner
                    homeRecommendations = banner.recommendations
                    homeRecommendationScope = currentHomeRecommendationScope
                }
            }
            let home = await continuingCache.load(.home, for: connection)
            guard !Task.isCancelled, self.connection == connection else { return }
            if let home {
                provisionalLibraryIDs.formUnion(home.libraryIDs)
                if revision == browseRevision, canPresentSnapshots, !connection.usesCatalogResume || home.homeLibraryID == selected(home.libraryIDs) {
                    homeContinuingScope = (home.libraryIDs, home.homeLibraryID)
                    continuing = home.items
                }
            }
            guard let all = await continuingCache.load(.all, for: connection),
                  !Task.isCancelled, self.connection == connection else { return }
            provisionalLibraryIDs.formUnion(all.libraryIDs)
            guard revision == browseRevision, canPresentSnapshots else { return }
            continuingSnapshot = .init(connection: connection, libraryIDs: all.libraryIDs, items: all.items)
            if loadedServerPage == "continuing" { showContinuingSnapshot(for: connection) }
        }
        continuingRestore = task
        await task.value
        if !task.isCancelled { continuingRestore = nil }
    }

    private func showContinuingSnapshot(for connection: ServerConnection) {
        guard !bypassContinuingSnapshot, canPresentSnapshots, let snapshot = continuingSnapshot else { return }
        let ids = latestLibraryResponse == nil ? snapshot.libraryIDs : libraries.map(\.id)
        guard let rows = snapshot.rows(for: connection, libraryIDs: ids) else { return }
        serverBrowseLibraryIDs = ids
        serverContinuingItems = rows
        serverBrowseComplete = true
    }

    // Keep the last few complete grids for synchronous sidebar switches. A
    // larger or older collection can always be loaded from its own disk file.
    private func rememberLibrary(_ entry: ContinuingCache.LibraryEntry) {
        recentLibraries.removeAll { $0.libraryID == entry.libraryID }
        recentLibraries.insert(entry, at: 0)
        while recentLibraries.count > 1 &&
            (recentLibraries.count > 4 || recentLibraries.reduce(0, { $0 + $1.items.count }) > 10_000) {
            recentLibraries.removeLast()
        }
    }

    // Switching search scope or stepping back can return to an existing
    // catalog request without starting a new one. Reattach that grid too.
    private func syncLibraryPreview() {
        guard usesLibraryGrid, !catalogComplete, canPresentSnapshots else {
            if libraryPreview != nil { libraryPreview = nil }
            return
        }
        if !showsLibraryPreview {
            let preview = recentLibraries.first { $0.libraryID == libraryDisplayID }
            if preview != nil || libraryPreview != nil { libraryPreview = preview }
        }
    }

    private func restoreLibraryIfNeeded(_ connection: ServerConnection, requestID: UUID) async {
        let id = libraryDisplayID
        guard usesLibraryGrid, !id.isEmpty, !showsLibraryPreview, canPresentSnapshots,
              generation == requestID, let continuingCache else { return }
        let revision = browseRevision
        guard let entry = await continuingCache.loadLibrary(id, for: connection),
              !Task.isCancelled, generation == requestID, self.connection == connection,
              usesLibraryGrid, id == libraryDisplayID, revision == browseRevision, canPresentSnapshots else { return }
        if latestLibraryResponse == nil {
            guard provisionalLibraries.isEmpty || provisionalLibraries.map(\.id) == entry.libraryIDs else { return }
            provisionalLibraryIDs.formUnion(entry.libraryIDs)
            if provisionalLibraries.isEmpty { provisionalLibraries = entry.libraries }
        } else if entry.libraryIDs != libraries.map(\.id) { return }
        rememberLibrary(entry)
        libraryPreview = entry
    }

    private func retireEarlierScans(for affected: ServerConnection) {
        guard connection?.serverID == affected.serverID, connection?.userID == affected.userID else { return }
        continuingRevision &+= 1
        browseRevision &+= 1
        windowChanges.preparedOverview = nil
        bypassContinuingSnapshot = false
    }

    /// The detail read has already confirmed the changed fields. A warm
    /// unfiltered catalog needs a permission check, not another pagination
    /// pass through every movie on the server.
    private func revalidateAfterMediaChange(_ kind: MediaCacheChange.Kind) {
        guard let connection, canPresentSnapshots else { return }
        guard catalogComplete, hasSearchableLibrary else {
            // A cold selection interrupted by the old player still needs its
            // first complete catalog. Keep any existing preview visible.
            refresh(preservingHomeRecommendations: true, automatic: true)
            return
        }
        if let detail, detailLoading { showDetail(detail) }
        else if let detail, detail.type == "Series", kind != .favorite {
            loadSeries(detail.id, connection: connection)
        }
        if let feed = serverFeedPage {
            let membershipChanged = (kind == .favorite && feed == "favorites")
                || (kind != .favorite && feed == "continuing")
            if !serverBrowseComplete || (membershipChanged && player == nil) {
                // This route already verifies Views. There is no second Home
                // scan and no reason to fetch the other filtered lists.
                refreshServerBrowse(verifiedLibraryIDs: nil, reuseSnapshot: true)
                return
            }
            if serverBrowseLoading {
                serverBrowseTask?.cancel()
                serverBrowseTask = nil
                serverBrowseLoading = false
                serverBrowseGeneration = UUID()
            }
        }
        browseTask?.cancel()
        let requestID = UUID()
        generation = requestID
        continuingLoading = true
        browseTask = Task {
            defer { if generation == requestID { continuingLoading = false } }
            do {
                let api = try client(for: connection)
                let revision = libraryResponseRevision
                let response = try await api.libraries().filter { connection.libraryIDs.contains($0.id) }
                try Task.checkCancellation()
                guard generation == requestID, self.connection == connection else { return }
                let available = currentLibraryResponse(response, startingRevision: revision, aggregate: true)
                reconcileAggregateAccess(available, libraryIDs: available.map(\.id), connection: connection)
                guard generation == requestID, page == "home", kind != .favorite,
                      !connection.usesCatalogResume, canCacheContinuing else { return }
                _ = await loadContinuing(api: api, requestID: requestID)
            } catch {
                guard !Task.isCancelled, generation == requestID, self.connection == connection else { return }
                discardDeniedBrowseHistory(error, catalog: .views)
            }
        }
    }

    // A positive membership change needs evidence from this connection.
    // An item's detail alone does not identify the library the user selected.
    private func scopedChange(_ change: MediaCacheChange, source: ServerConnection) -> MediaCacheChange {
        guard source == connection, !libraries.isEmpty, canBrowseCurrentMedia, change.kind != .played,
              !source.compatibilityMode || ["Movie", "Series"].contains(change.item.type) else { return change }
        func from(_ row: MediaItem, libraries: Set<String>) -> MediaCacheChange {
            .init(item: change.updated(row) ?? row, kind: change.kind, libraryIDs: libraries,
                  newerPlaybackIDs: change.newerPlaybackIDs)
        }
        if hasSearchableLibrary, let row = items.first(where: change.matches) {
            return from(row, libraries: [selectedLibraryID])
        }
        let ids = libraries.map(\.id)
        for entry in recentLibraries where entry.libraryIDs == ids {
            if let row = entry.items.first(where: change.matches) {
                return from(row, libraries: [entry.libraryID])
            }
        }
        // A merged result proves membership in the union only. Never assume
        // the currently selected library is its owner.
        for scope in [ContinuingCache.BrowseScope.catalog, .favorites] {
            if let entry = aggregateSnapshots[scope]?.entry, entry.libraryIDs == ids,
               let row = entry.items.first(where: change.matches) {
                return from(row, libraries: Set(ids))
            }
        }
        if let row = continuing.first(where: change.matches), homeContinuingScope?.libraryIDs == ids {
            return from(row, libraries: continuingLibrariesByItem[row.id] ?? Set(ids))
        }
        if let row = continuingSnapshot?.rows(for: source, libraryIDs: ids)?.first(where: change.matches) {
            return from(row, libraries: Set(ids))
        }
        if change.item.type == "Episode", let series = change.item.seriesID, !source.usesCatalogResume,
           hasSearchableLibrary, items.contains(where: { $0.type == "Series" && $0.id == series }) {
            return from(change.item, libraries: [selectedLibraryID])
        }
        return change
    }

    private func publishMediaChange(_ change: MediaCacheChange, source: ServerConnection) {
        let scoped = scopedChange(change, source: source)
        for account in saved.connections where account.serverID == source.serverID && account.userID == source.userID
            && !revokingConnections.contains(account.id) {
            // An alias shares user state, but may have a narrower library selection.
            continuingCache?.apply(account == source ? scoped : change, for: account)
        }
        guard let connection, connection.serverID == source.serverID, connection.userID == source.userID,
              canPresentSnapshots else { return }
        retireEarlierScans(for: source)
        let update = connection == source ? scoped : change
        if let rows = update.applying(to: items) { items = rows }
        if let rows = update.applying(to: homeRecommendations) { homeRecommendations = rows }
        if let homeSnapshot, let entry = update.applying(to: homeSnapshot, scope: .home) {
            self.homeSnapshot = entry
        }
        for index in recentLibraries.indices {
            let previous = recentLibraries[index]
            if let entry = update.applying(to: previous) {
                recentLibraries[index] = entry
                if libraryPreview?.libraryID == entry.libraryID { libraryPreview = entry }
            }
        }
        for scope in [ContinuingCache.BrowseScope.catalog, .favorites] {
            guard let catalog = aggregateSnapshots[scope],
                  let entry = update.applying(to: catalog.entry, scope: scope) else { continue }
            let replacement = ServerBrowseFeed.Catalog(entry)
            aggregateSnapshots[scope] = replacement
            if activeCatalog === catalog { activeCatalog = replacement }
        }
        if let activeCatalog, let page = loadedServerPage, let scope = ServerBrowseFeed.browseScope(for: page),
           activeCatalog !== aggregateSnapshots[scope],
           let entry = update.applying(to: activeCatalog.entry, scope: scope) {
            self.activeCatalog = ServerBrowseFeed.Catalog(entry)
        }
        if let home = homeContinuingScope,
           let entry = update.applying(to: .init(libraryIDs: home.libraryIDs, homeLibraryID: home.homeLibraryID,
                                                 items: continuing), scope: .home) {
            continuing = entry.items
            let retained = Set(continuing.map(\.id))
            continuingLibrariesByItem = continuingLibrariesByItem.filter { retained.contains($0.key) }
        }
        if let snapshot = continuingSnapshot,
           let entry = update.applying(to: .init(libraryIDs: snapshot.libraryIDs, homeLibraryID: nil,
                                                 items: snapshot.items), scope: .all) {
            continuingSnapshot = .init(connection: snapshot.connection, libraryIDs: entry.libraryIDs, items: entry.items)
        }
        if loadedServerPage == "continuing",
           let entry = update.applying(to: .init(libraryIDs: serverBrowseLibraryIDs, homeLibraryID: nil,
                                                 items: serverContinuingItems), scope: .all) {
            serverContinuingItems = entry.items
        }
        if let detail, let row = update.updated(detail) { self.detail = row }
        if let rows = update.applying(to: episodes) { episodes = rows }
    }

    private func cancelPlaybackReadbacks(for connectionID: UUID) {
        for (key, job) in playbackReadbacks where job.connectionID == connectionID {
            job.task.cancel()
            playbackReadbacks[key] = nil
        }
    }

    private func readPlaybackState(_ item: MediaItem, key: MediaIdentity, source: ServerConnection) {
        guard !terminating, saved.connections.contains(source), !revokingConnections.contains(source.id) else { return }
        playbackReadbacks.removeValue(forKey: key)?.task.cancel()
        for earlier in playbackReadbacks.keys where earlier.serverID == key.serverID && earlier.userID == key.userID {
            playbackReadbacks[earlier]?.newerIDs.insert(key.itemID)
        }
        let job = Task { [weak self] in
            guard let self else { return }
            var denied = false
            defer {
                if !Task.isCancelled {
                    playbackReadbacks[key] = nil
                    if !denied, !terminating, player == nil, connection?.serverID == key.serverID, connection?.userID == key.userID,
                       !userStateBusy, !userStateNeedsRefresh,
                       !playbackReadbacks.keys.contains(where: { $0.serverID == key.serverID && $0.userID == key.userID }) {
                        revalidateAfterMediaChange(.progress)
                    }
                }
            }
            do {
                try Task.checkCancellation()
                var full = try await client(for: source).item(id: item.id)
                try Task.checkCancellation()
                guard !terminating, saved.connections.contains(source), !revokingConnections.contains(source.id),
                      Self.matchesItemIdentity(item, response: full, sequence: nil),
                      full.userData.playedKnown, full.userData.playbackPositionKnown,
                      full.userData.playbackPositionTicks >= 0 else { return }
                full = Self.preservingEpisodeIdentity(in: full, from: item)
                publishMediaChange(.init(item: full, kind: .progress, newerPlaybackIDs: playbackReadbacks[key]?.newerIDs ?? []),
                                   source: source)
            } catch {
                // A failed read never promotes a local time or guesses completion.
                guard !Task.isCancelled, !terminating, saved.connections.contains(source) else { return }
                denied = Self.isAccessDenial(error)
                discardDeniedStateAccess(error, source: source)
            }
        }
        playbackReadbacks[key] = PlaybackReadback(connectionID: source.id, task: job)
    }

    private func clearBrowseSnapshots(grantChanged: Bool = false) {
        // A change in Views cancels affected feeds in observeBrowserAccess.
        // A concurrent request still discovering its scope can scan and store
        // the new grant. Account edits also invalidate those pending requests.
        if !grantChanged { browseRevision &+= 1 }
        homeSnapshot = nil
        libraryPreview = nil
        provisionalLibraries = []
        recentLibraries.removeAll()
        aggregateSnapshots.removeAll()
        windowChanges.preparedOverview = nil
        triedFavoritesPreview = false
    }

    // Keep only a small, complete overview behind Home. After startup a
    // same-grant disk hit can prepare its layout, but not start poster I/O.
    // A route change or retired snapshot invalidates this weak reference.
    private weak var lastFavoritesTab: ServerBrowseFeed.Catalog?
    var retainedFavorites: ServerBrowseFeed.Catalog? {
        guard page == "home" else { return nil }
        let prepared = windowChanges.preparedOverview
        guard let catalog = lastFavoritesTab, catalog === aggregateSnapshots[.favorites] || catalog === prepared,
              canPresentSnapshots, canBrowseCurrentMedia, connection?.kind.supportsFavorites == true,
              !userStateBusy, !userStateNeedsRefresh, toolbarRefreshSession == nil,
              (1...24).contains(catalog.entry.items.count) else { return nil }
        let ids = catalog.entry.libraryIDs
        guard !ids.isEmpty, ids == libraries.map(\.id), ids == latestLibraryResponse?.map(\.id),
              accessibleHistoryLibraries == Set(ids),
              !ids.contains(where: { deniedCatalogScopes.contains(.library($0)) }) else { return nil }
        return catalog
    }

    // Only after Home has finished, use the normal cache queue and bounded
    // file read. A miss or a click racing the read follows normal navigation.
    private func prepareFavoritesPreview(for connection: ServerConnection, requestID: UUID) async {
        guard !triedFavoritesPreview, aggregateSnapshots[.favorites] == nil,
              let continuingCache, connection.kind.supportsFavorites, self.connection == connection,
              page == "home", detail == nil, toolbarRefreshSession == nil, hasReusableHomeCatalog else { return }
        let ids = libraries.map(\.id)
        guard !ids.isEmpty, latestLibraryResponse?.map(\.id) == ids, accessibleHistoryLibraries == Set(ids),
              !ids.contains(where: { deniedCatalogScopes.contains(.library($0)) }) else { return }
        let revision = browseRevision, access = homeAccessRevision, feed = serverBrowseGeneration
        let visit = detailGeneration
        triedFavoritesPreview = true
        guard let entry = await continuingCache.loadBrowse(.favorites, for: connection, maximumBytes: 512 * 1024),
              !Task.isCancelled, generation == requestID, serverBrowseGeneration == feed,
              browseRevision == revision, homeAccessRevision == access, self.connection == connection,
              page == "home", detail == nil, hasReusableHomeCatalog, entry.libraryIDs == ids,
              latestLibraryResponse?.map(\.id) == ids, libraries.map(\.id) == ids else { return }
        let catalog = ServerBrowseFeed.Catalog(entry)
        // A quick search or detail round trip can keep the same Home feed.
        // Keep its data but don't create a hidden grid during the return.
        if visit == detailGeneration, (1...8).contains(entry.items.count) { lastFavoritesTab = catalog }
        windowChanges.preparedOverview = catalog
    }

    private func showAggregateSnapshot(_ scope: ContinuingCache.BrowseScope, page: String,
                                       requestID: UUID, connection: ServerConnection) {
        guard canPresentSnapshots, serverBrowseIsCurrent(requestID, page: page, connection: connection),
              let catalog = aggregateSnapshots[scope],
              latestLibraryResponse == nil || catalog.entry.libraryIDs == libraries.map(\.id) else { return }
        if latestLibraryResponse == nil { provisionalLibraryIDs.formUnion(catalog.entry.libraryIDs) }
        serverBrowseLibraryIDs = catalog.entry.libraryIDs
        activeCatalog = catalog
        serverBrowseComplete = true
    }

    private func discardFullContinuing() {
        // A manual refresh may have just discovered a narrower scope. Retire
        // the old snapshot without disqualifying that new scan from saving.
        continuingSnapshot = nil
        if let connection { continuingCache?.remove(.all, connectionID: connection.id) }
    }

    // Navigation tears down the active feed but retains the last complete resume
    // list. Writes and permission changes also retire any scan begun before them.
    private func invalidateContinuingSnapshot() {
        continuingRestore?.cancel()
        continuingRestore = nil
        restorePending = false
        continuingSnapshot = nil
        bypassContinuingSnapshot = false
        continuingRevision &+= 1
    }

    private var canPresentSnapshots: Bool {
        guard let connection else { return false }
        return !terminating && !revokingConnections.contains(connection.id)
    }

    private var canCacheContinuing: Bool {
        guard let connection, canPresentSnapshots, !launchingPlayback, !userStateBusy, !userStateNeedsRefresh else { return false }
        guard let playing = player?.connection else { return true }
        return playing.serverID != connection.serverID || playing.userID != connection.userID
    }

    private func invalidateServerBrowse() {
        endToolbarRefresh()
        loadedServerPage = nil
        serverBrowseTask?.cancel(); serverBrowseTask = nil; serverBrowseGeneration = UUID()
        if serverBrowseLoading { serverBrowseLoading = false }
        if serverBrowseComplete { serverBrowseComplete = false }
        if serverBrowseError != nil { serverBrowseError = nil }
        if activeCatalog != nil { activeCatalog = nil }
        if !serverContinuingItems.isEmpty { serverContinuingItems = [] }
        if !serverBrowseLibraryIDs.isEmpty { serverBrowseLibraryIDs = [] }
    }

    /// Fetch the current server's selected, still-authorized libraries on demand.
    func refreshServerBrowse() {
        if serverFeedPage == "continuing" { bypassContinuingSnapshot = true }
        refreshServerBrowse(verifiedLibraryIDs: nil)
    }

    private func refreshServerBrowse(verifiedLibraryIDs: [String]?, reuseSnapshot: Bool = false) {
        invalidateServerBrowse()
        guard let requestedPage = serverFeedPage, let connection, !terminating,
              !revokingConnections.contains(connection.id) else { return }
        let requestID = serverBrowseGeneration
        loadedServerPage = requestedPage
        if let verifiedLibraryIDs { serverBrowseLibraryIDs = verifiedLibraryIDs }
        // Restore the last complete, still-authorized scope in the navigation
        // turn, including a confirmed empty result. Always recheck it below.
        let scope = ServerBrowseFeed.browseScope(for: requestedPage)
        if scope == .favorites, let catalog = windowChanges.preparedOverview {
            windowChanges.preparedOverview = nil
            let ids = catalog.entry.libraryIDs
            if reuseSnapshot, canPresentSnapshots, aggregateSnapshots[.favorites] == nil,
               ids == libraries.map(\.id), ids == latestLibraryResponse?.map(\.id) {
                aggregateSnapshots[.favorites] = catalog
            }
        }
        if reuseSnapshot {
            if requestedPage == "continuing" { showContinuingSnapshot(for: connection) }
            if let scope { showAggregateSnapshot(scope, page: requestedPage, requestID: requestID, connection: connection) }
        }
        serverBrowseLoading = true
        serverBrowseTask = Task {
            var checkingCatalog: CatalogScope?
            do {
                try Task.checkCancellation()
                let api = try client(for: connection)
                await restoreHomeAndContinuingIfNeeded(for: connection)
                try Task.checkCancellation()
                let diskRevision = browseRevision
                let accessRevision = homeAccessRevision
                // Only materialize a potentially large catalog for a route that
                // uses it. The home and favorites reads remain independent.
                if let scope, aggregateSnapshots[scope] == nil, canPresentSnapshots,
                   let entry = await continuingCache?.loadBrowse(scope, for: connection) {
                    try Task.checkCancellation()
                    guard serverBrowseIsCurrent(requestID, page: requestedPage, connection: connection) else { return }
                    if browseRevision == diskRevision, accessRevision == homeAccessRevision, canPresentSnapshots,
                       latestLibraryResponse == nil || entry.libraryIDs == libraries.map(\.id) {
                        aggregateSnapshots[scope] = ServerBrowseFeed.Catalog(entry)
                        // A manual refresh can race the initial restore. Keep the
                        // disk fallback for a transient failure without hiding progress.
                        if reuseSnapshot {
                            showAggregateSnapshot(scope, page: requestedPage, requestID: requestID, connection: connection)
                        }
                    }
                }
                try Task.checkCancellation()
                try await reconcilePendingUserState(api: api, connection: connection)
                try Task.checkCancellation()
                let scanRevision = requestedPage == "continuing" ? continuingRevision : browseRevision
                let revalidating = serverBrowseComplete
                if verifiedLibraryIDs == nil {
                    checkingCatalog = .views
                    let revision = libraryResponseRevision
                    let response = try await api.libraries().filter { connection.libraryIDs.contains($0.id) }
                    try Task.checkCancellation()
                    guard serverBrowseIsCurrent(requestID, page: requestedPage, connection: connection) else { return }
                    let available = currentLibraryResponse(response, startingRevision: revision, aggregate: true)
                    deniedCatalogScopes.remove(.views)
                    checkingCatalog = nil
                    let ids = available.map(\.id)
                    // Keep the visible scope attached to its rows. A change will
                    // retire this generation synchronously in observeBrowserAccess.
                    if !revalidating { serverBrowseLibraryIDs = ids }
                    reconcileAggregateAccess(available, libraryIDs: ids, connection: connection)
                    try Task.checkCancellation()
                }
                let libraryIDs = serverBrowseLibraryIDs
                let resultItems: [MediaItem]
                var origins: [String: Set<String>] = [:]
                if requestedPage == "continuing", !connection.usesCatalogResume {
                    checkingCatalog = .resume
                    resultItems = try await api.completeResumeItems(libraryIDs: libraryIDs, maximumItems: ServerBrowseFeed.maximumItems) { [weak self] items in
                        guard !revalidating else { return }
                        await self?.acceptServerBrowse(items, requestID: requestID, page: requestedPage, connection: connection,
                                                       revision: scanRevision)
                    }
                } else {
                    var accumulated: [MediaItem] = []
                    var rawCount = 0
                    for libraryID in libraryIDs {
                        try Task.checkCancellation()
                        checkingCatalog = .library(libraryID)
                        let completed = accumulated
                        let result = try await api.libraryCatalog(libraryID: libraryID, requestFavorites: requestedPage == "favorites",
                                                                  maximumItems: ServerBrowseFeed.maximumItems - rawCount) { [weak self] snapshot in
                            guard !revalidating else { return }
                            await self?.acceptServerBrowse(ServerBrowseFeed.merging(completed, snapshot.items), requestID: requestID,
                                                           page: requestedPage, connection: connection, revision: scanRevision)
                        }
                        try Task.checkCancellation()
                        guard serverBrowseIsCurrent(requestID, page: requestedPage, connection: connection) else { return }
                        deniedCatalogScopes.remove(.library(libraryID))
                        if scope == .catalog {
                            // The merged feed keeps the first row for an ID. Later rows can
                            // invalidate its origin even if they omit or change the media type.
                            for item in result.items where item.type == "Series" || origins[item.id] != nil {
                                origins[item.id, default: []].insert(libraryID)
                            }
                        }
                        rawCount += result.total
                        accumulated = ServerBrowseFeed.merging(accumulated, result.items)
                    }
                    resultItems = accumulated
                }
                try Task.checkCancellation()
                guard serverBrowseIsCurrent(requestID, page: requestedPage, connection: connection) else { return }
                let revision = requestedPage == "continuing" ? continuingRevision : browseRevision
                let cacheable = scanRevision == revision && canCacheContinuing && libraryIDs == libraries.map(\.id)
                // A write or playback change during either Views or pagination
                // retires the background response before it reaches the screen.
                if scanRevision != revision || (revalidating && !cacheable) { throw CancellationError() }
                acceptServerBrowse(resultItems, requestID: requestID, page: requestedPage, connection: connection,
                                   revision: scanRevision, seriesOrigins: origins)
                if cacheable, let scope, !libraryIDs.isEmpty, let activeCatalog, aggregateSnapshots[scope] !== activeCatalog {
                    aggregateSnapshots[scope] = activeCatalog
                    continuingCache?.saveBrowse(activeCatalog.entry, scope: scope, for: connection)
                } else if cacheable, requestedPage == "continuing" {
                    bypassContinuingSnapshot = false
                    continuingSnapshot = .init(connection: connection, libraryIDs: libraryIDs, items: serverContinuingItems)
                    if !libraryIDs.isEmpty {
                        continuingCache?.save(.init(libraryIDs: libraryIDs, homeLibraryID: nil, items: serverContinuingItems),
                                              scope: .all, for: connection)
                    }
                }
                if !serverBrowseComplete { serverBrowseComplete = true }
                serverBrowseLoading = false; serverBrowseTask = nil
            } catch is CancellationError {
                if serverBrowseIsCurrent(requestID, page: requestedPage, connection: connection) {
                    serverBrowseLoading = false; serverBrowseTask = nil
                }
            } catch {
                guard serverBrowseIsCurrent(requestID, page: requestedPage, connection: connection) else { return }
                diagnostics.record(.refresh, error: error)
                serverBrowseLoading = false; serverBrowseTask = nil
                if serverBrowseComplete {
                    if ServerBrowseFeed.canRetainSnapshot(after: error) { return }
                    invalidateServerBrowse()
                }
                if let scope {
                    if ServerBrowseFeed.canRetainSnapshot(after: error) {
                        // A failed explicit read takes precedence over an old
                        // empty state. Keep that state for the next silent visit.
                        if aggregateSnapshots[scope]?.entry.items.isEmpty == false {
                            showAggregateSnapshot(scope, page: requestedPage, requestID: requestID, connection: connection)
                            if serverBrowseComplete {
                                serverBrowseError = error.localizedDescription
                                return
                            }
                        }
                    } else {
                        aggregateSnapshots[scope] = nil
                        continuingCache?.removeBrowse(scope, connectionID: connection.id)
                    }
                }
                if requestedPage == "continuing" {
                    if ServerBrowseFeed.canRetainSnapshot(after: error) {
                        // A forced read still reports its failure. Put back the
                        // complete list rather than leaving a partial page.
                        bypassContinuingSnapshot = false
                        showContinuingSnapshot(for: connection)
                        if serverBrowseComplete {
                            serverBrowseError = error.localizedDescription
                            return
                        }
                    } else {
                        discardFullContinuing()
                    }
                }
                discardDeniedBrowseHistory(error, catalog: checkingCatalog)
                if error as? LibraryCatalogError == .tooLarge {
                    serverBrowseError = "当前服务器所选媒体库合计超过 100,000 项，无法确认完整结果。请减少所选媒体库后重试。"
                } else {
                    serverBrowseError = "内容未读取完整，当前结果可能有遗漏。请重试。\n" + error.localizedDescription
                }
            }
        }
    }

    private func serverBrowseIsCurrent(_ requestID: UUID, page requestedPage: String, connection requestedConnection: ServerConnection) -> Bool {
        serverBrowseGeneration == requestID && serverFeedPage == requestedPage && !terminating
            && !revokingConnections.contains(requestedConnection.id) && connection == requestedConnection
    }

    private func acceptServerBrowse(_ items: [MediaItem], requestID: UUID, page requestedPage: String,
                                    connection: ServerConnection, revision: Int, seriesOrigins: [String: Set<String>] = [:]) {
        guard serverBrowseIsCurrent(requestID, page: requestedPage, connection: connection),
              revision == (requestedPage == "continuing" ? continuingRevision : browseRevision) else { return }
        if requestedPage == "continuing" {
            let rows = connection.usesCatalogResume ? ServerBrowseFeed.compatibilityContinuing(items) : items
            if rows != serverContinuingItems { serverContinuingItems = rows }
            return
        }
        let rows: [MediaItem]
        if requestedPage == "favorites" {
            let supported = items.filter { item in
                item.type == "Movie" || item.type == "Series" || (!connection.compatibilityMode && item.isPlayable)
            }
            rows = LibraryQuery(favoritesOnly: true).apply(to: supported)
        } else { rows = items }
        // Preserve projections across both no-op refreshes and repeated
        // progress/completion callbacks. Season origins still update the grid.
        if let old = activeCatalog?.entry,
           old.libraryIDs == serverBrowseLibraryIDs, old.seriesLibraryIDs == seriesOrigins, old.items == rows { return }
        activeCatalog = ServerBrowseFeed.Catalog(.init(libraryIDs: serverBrowseLibraryIDs, items: rows,
                                                       seriesLibraryIDs: seriesOrigins))
    }

    private var currentDetailLocation: DetailLocation? {
        guard let detail else { return nil }
        if let pendingSeries, detail.type == "Series", pendingSeries.location.item.id == detail.id {
            guard acceptsDetailResponse(from: pendingSeries.connection) else { return nil }
            var location = pendingSeries.location
            location.item = detail
            location.seriesPresentation = seriesPresentation
            return location
        }
        return DetailLocation(item: detail, seasonID: selectedSeasonID, sequence: displayedSequence ?? detailEpisodeSequence,
                              seriesPresentation: seriesPresentation, fromHero: detailFromHero)
    }

    private var currentBrowseVisit: BrowseVisit {
        var criteria = currentLibraryQuery
        if page == "library" { criteria.sort = libraryGridSort }
        return BrowseVisit(connection: connection, page: page, level: browseLevel, libraryID: libraryDisplayID, libraryQuery: criteria,
                           searchSource: searchSource, searchTerm: searchTerm, searchDraft: searchDraft,
                           searchPosition: searchPosition,
                           detail: currentDetailLocation, parents: detailHistory, detailOriginPage: detailOriginPage,
                           detailFromHomeResume: detail != nil && detailFromHomeResume)
    }

    private func recordBrowserDeparture() {
        guard !applyingBrowserNavigation, !resolvingBrowsingLocation, !terminating else { return }
        // Until Views confirms the library, only its grid is restorable.
        // Keep that grid on top of the stack when leaving a preview detail.
        if pendingLibraryID != nil, detail != nil { return }
        browseHistory.depart(currentBrowseVisit)
    }

    // A check started before another Views response was accepted can narrow
    // that evidence, never widen it. A new check may grant access again.
    private func currentLibraryResponse(_ libraries: [MediaLibrary], startingRevision: Int, aggregate: Bool = false) -> [MediaLibrary] {
        var seen: Set<String> = []
        var accepted = libraries.filter {
            !$0.id.isEmpty && seen.insert($0.id).inserted && (!aggregate || !deniedCatalogScopes.contains(.library($0.id)))
        }
        if startingRevision != libraryResponseRevision, let latestLibraryResponse {
            let permitted = Set(accepted.map(\.id))
            accepted = latestLibraryResponse.filter { permitted.contains($0.id) }
        }
        // Playback can retire both lists while leaving reusable thumbnails.
        // With no saved scope, a smaller first grant must retire those too.
        if latestLibraryResponse == nil, provisionalLibraryIDs.isEmpty, let connection,
           !Set(connection.libraryIDs).isSubset(of: Set(accepted.map(\.id))) {
            continuingCache?.removeAllArtwork(connectionID: connection.id)
        }
        latestLibraryResponse = accepted
        // Empty-to-empty grants do not necessarily mutate the picker. Check
        // unopened snapshots even when no visible library has changed.
        if let connection { continuingCache?.pruneBrowse(except: accepted.map(\.id), for: connection) }
        libraryResponseRevision += 1
        return accepted
    }

    private func reconcileAggregateAccess(_ available: [MediaLibrary], libraryIDs: [String], connection: ServerConnection) {
        // Browsing an aggregate never starts an unrelated home catalog on first
        // launch. If an established selection loses access, discard it now and
        // reuse the normal catalog transition for the first still-accessible library.
        let hasHomeCatalog = !selectedLibraryID.isEmpty || catalogComplete
        if libraries != available || !provisionalLibraryIDs.isEmpty { libraries = available }
        guard hasHomeCatalog, !libraryIDs.contains(selectedLibraryID),
              !selectedLibraryID.isEmpty || !available.isEmpty else { return }
        invalidatePlaybackIntent()
        if searchSource?.isLibraryList == true { searchSource = nil }
        clearLibraryFilters(resetSearch: BrowseDestination(rawValue: page)?.isSearch != true)
        selectedLibraryID = available.first?.id ?? ""
        loadSelectedCatalog(connection)
    }

    private func observeBrowserAccess(_ ids: [String]) {
        let newAccess = Set(ids)
        let lostAccess = !accessibleHistoryLibraries.union(provisionalLibraryIDs).isSubset(of: newAccess)
        if lostAccess || (!accessibleHistoryLibraries.isEmpty && accessibleHistoryLibraries != newAccess) {
            invalidateSearch(resetRecommendations: true)
        }
        provisionalLibraryIDs = []
        if !provisionalLibraries.isEmpty { provisionalLibraries = [] }
        recentLibraries.removeAll { $0.libraryIDs != ids }
        if let libraryPreview, libraryPreview.libraryIDs != ids { self.libraryPreview = nil }
        aggregateSnapshots = aggregateSnapshots.filter { $0.value.entry.libraryIDs == ids }
        if let preparedFavorites, preparedFavorites.libraryIDs != ids { windowChanges.preparedOverview = nil }
        if let homeSnapshot, homeSnapshot.libraryIDs != ids {
            self.homeSnapshot = nil
            if !catalogComplete { clearHomeRecommendations() }
        }
        if let continuingSnapshot, continuingSnapshot.libraryIDs != ids { discardFullContinuing() }
        if let scope = homeContinuingScope, scope.libraryIDs != ids {
            homeContinuingScope = nil
            if let connection { continuingCache?.remove(.home, connectionID: connection.id) }
            // Only live Resume reads supply exact per-row ownership.
            if continuingLibrariesByItem.isEmpty { continuing = [] }
        }
        if lostAccess {
            purgeContinuingAccess(grantChanged: true)
            cancelRevokedBrowserPlayback()
            invalidateWindowPalette(remainingAccess: newAccess)
            homeAccessRevision += 1
            continuingLibrariesByItem = continuingLibrariesByItem.compactMapValues { libraries in
                let retained = libraries.intersection(newAccess)
                return retained.isEmpty ? nil : retained
            }
            continuing.removeAll { continuingLibrariesByItem[$0.id] == nil }
            latestLibraryResponse?.removeAll { !newAccess.contains($0.id) }
            libraryResponseRevision += 1
            forgetInaccessibleVisits()
            endToolbarRefresh()
            dismissDetail()
        }
        accessibleHistoryLibraries = newAccess
        if retainedWindowPalette != nil && paletteLibraryIDs.isEmpty { paletteLibraryIDs = newAccess }
        // A feed may already be showing results, or still fetching a revoked
        // library. Replace both its data and its request generation immediately.
        let changedScope = loadedServerPage != nil && serverBrowseComplete && serverBrowseLibraryIDs != ids
        if changedScope || !Set(serverBrowseLibraryIDs).isSubset(of: newAccess) {
            refreshServerBrowse(verifiedLibraryIDs: ids)
        }
    }

    private func forgetInaccessibleVisits() {
        browseHistory = BrowseHistory()
        // A category is a filter, not an access grant. Losing a library
        // must not widen a running “此列表” search to other types of favorite.
        if searchSource != .favorites || browseLevel.category == nil { browseLevel = .root }
    }

    private func purgeContinuingAccess(grantChanged: Bool = false) {
        guard let connection else { return }
        clearBrowseSnapshots(grantChanged: grantChanged)
        continuingCache?.remove(connectionID: connection.id)
        // PosterCache invalidates its queued requests. Keep the palette of a
        // different, still-authorized library until its own scope changes.
        invalidatePosters(connection.id)
    }

    private static func isAccessDenial(_ error: Error) -> Bool {
        switch error as? MediaServerError {
        case .certificate, .httpStatus(401), .httpStatus(403), .invalidScope: return true
        default: return error is CredentialStoreError || error is CredentialRestoreError
        }
    }

    private func discardDeniedStateAccess(_ error: Error, source: ServerConnection) {
        guard Self.isAccessDenial(error), saved.connections.contains(source) else { return }
        if connection == source {
            discardDeniedBrowseHistory(error, catalog: .views)
        } else {
            continuingCache?.remove(connectionID: source.id)
            invalidatePosters(source.id)
        }
    }

    private func discardDeniedBrowseHistory(_ error: Error, catalog requestedScope: CatalogScope? = nil) {
        guard Self.isAccessDenial(error) else { return }
        let serverError = error as? MediaServerError
        let catalog: CatalogScope?
        switch serverError {
        case .httpStatus(401), .httpStatus(403), .invalidScope: catalog = requestedScope
        default: catalog = .views
        }
        invalidateContinuingSnapshot()
        if catalog == .resume, serverError == .httpStatus(403), let connection {
            continuingCache?.remove(.home, connectionID: connection.id)
            continuingCache?.remove(.all, connectionID: connection.id)
            continuingCache?.removeAllArtwork(connectionID: connection.id)
            invalidatePosters(connection.id)
        } else {
            purgeContinuingAccess()
            if !catalogComplete { clearHomeRecommendations() }
        }
        clearHomeContinuing()
        deniedResumeGeneration = generation
        resumeReadFailed = true
        if catalog == .resume, serverError == .httpStatus(403), serverFeedPage != "continuing" {
            // An independent Home Resume denial cannot revoke a detail opened
            // from an authorized catalog. Retire visits that used Resume only.
            continuingLoading = false
            browseHistory.removeVisits { visit in
                if visit.page == "continuing" || (visit.page == "searchList" && visit.searchSource == .continuing) { return true }
                return visit.detailFromHomeResume
            }
            if page == "home" && (detail == nil || detailFromHomeResume) {
                cancelRevokedBrowserPlayback()
                if detail != nil { invalidateWindowPalette() }
                dismissDetail()
            }
            return
        }
        cancelRevokedBrowserPlayback()
        if loadedServerPage != nil, catalog == nil {
            invalidateServerBrowse()
            serverBrowseError = error.localizedDescription
        }
        if serverError == .httpStatus(403), case .library(let id) = catalog {
            invalidateWindowPalette(remainingAccess: accessibleHistoryLibraries.subtracting([id]))
        } else {
            invalidateWindowPalette()
        }
        forgetInaccessibleVisits()
        dismissDetail()
        guard let catalog else { return }
        if catalog != .resume { deniedCatalogScopes.insert(catalog) }
        // Aggregate lists and resume summaries cannot attribute every item to
        // one library. Discard them when any contributing scope is denied.
        if catalog != .resume || serverFeedPage == "continuing" { invalidateServerBrowse() }
        switch catalog {
        case .resume:
            // The paginated feed doesn't identify the denied library. Retire
            // both Resume surfaces and any older home request, but keep the
            // separately authorized ordinary catalogs and picker intact.
            continuingLoading = false
            if serverFeedPage == "continuing" { serverBrowseError = error.localizedDescription }
            return
        case .views: pendingLibraryID = nil; libraries = []
        case .library(let id):
            if libraries.contains(where: { $0.id == id }) {
                libraries.removeAll { $0.id == id }
            } else {
                // Aggregate pages can confirm access before the home list is populated.
                observeBrowserAccess(accessibleHistoryLibraries.filter { $0 != id }.sorted())
            }
        }
        guard catalog == .views || catalog == .library(selectedLibraryID) else { return }
        generation = UUID()
        browseTask?.cancel()
        windowChanges.libraryDiscovery = .idle
        invalidatePlaybackIntent()
        clearHomeRecommendations()
        items = []; total = 0
        catalogComplete = false; catalogFailed = true
        windowChanges.catalogLoad = .idle; continuingLoading = false; loading = false
        displayError(error.localizedDescription)
        if serverFeedPage != nil { serverBrowseError = error.localizedDescription }
    }

    private var browserSessionAvailable: Bool {
        if let id = saved.selectedID, revokingConnections.contains(id) { return false }
        return !terminating
    }

    private var browserNavigationAllowed: Bool {
        browserSessionAvailable && !showLogin && recoveryPrompt == nil && !launchingPlayback
    }

    private func canRestore(_ visit: BrowseVisit?) -> Bool {
        guard let visit, browserSessionAvailable, visit.connection == connection else { return false }
        // Back and Forward can revisit exactly the same provisional grids as
        // the sidebar. Search and details still require verified access.
        if latestLibraryResponse == nil, libraries.isEmpty, visit.page == "library",
           visit.detail == nil, !visit.libraryID.isEmpty {
            return provisionalLibraries.contains { $0.id == visit.libraryID }
        }
        return visit.libraryID.isEmpty || (connection?.libraryIDs.contains(visit.libraryID) == true
            && accessibleHistoryLibraries.contains(visit.libraryID) && libraries.contains { $0.id == visit.libraryID })
    }

    // A modal or playback preflight disables history without removing its
    // buttons. Revoked or inaccessible visits must still disappear immediately.
    var hasBackDestination: Bool {
        canRestore(browseHistory.back.last) || (browserSessionAvailable && detail != nil && browseHistory.back.isEmpty)
    }
    var hasForwardDestination: Bool { canRestore(browseHistory.forward.last) }
    var canNavigateBack: Bool { browserNavigationAllowed && hasBackDestination }
    var canNavigateForward: Bool { browserNavigationAllowed && hasForwardDestination }
    var backNavigationDetailID: String? {
        if let target = browseHistory.back.last { return target.detail?.item.id }
        return detailBackTargetID
    }
    var backReturnsToHomeRecommendation: Bool {
        guard page == "home", detailFromHero, canBrowseCurrentMedia,
              applicationPreferences.showHomeRecommendations else { return false }
        if let target = browseHistory.back.last {
            return canRestore(target) && target.matches(page: "home", libraryID: libraryDisplayID, itemID: nil)
        }
        return detailOriginPage == "home" && detailBackTargetID == nil
    }

    /// A sidebar/search click can change the library, dismiss a detail, and
    /// select a page together. Record the visible origin exactly once.
    func navigate(to destination: String, libraryID: String? = nil, level: BrowseLevel = .root) {
        guard let target = BrowseDestination(rawValue: destination), target.isAvailable(on: connection),
              browserNavigationAllowed else { return }
        let origin = BrowseDestination(rawValue: page)
        let source = origin?.isSearch == true ? searchSource : origin
        if target == .searchList, source?.isSearchableList != true { return }
        if let libraryID {
            let choices = target == .library ? libraryDisplayLibraries : libraries
            guard choices.contains(where: { $0.id == libraryID }) else { return }
        }
        let nextLevel = target.isSearch ? browseLevel : level
        // Capture before dismissDetail or resetting the category. Only an
        // already visible overview can be reused by the other tab.
        if origin == .favorites, target == .home, level == .root, browseLevel == .root, detail == nil {
            lastFavoritesTab = activeCatalog
        }
        if page != destination || detail != nil || (libraryID ?? libraryDisplayID) != libraryDisplayID || nextLevel != browseLevel {
            recordBrowserDeparture()
        }
        applyingBrowserNavigation = true
        defer { applyingBrowserNavigation = false }
        dismissDetail()
        if browseLevel != nextLevel { browseLevel = nextLevel }
        if target == .library, let libraryID {
            selectLibraryGrid(libraryID)
            return
        }
        if let libraryID { changeLibrary(libraryID) }
        if target == .searchList { searchSource = source }
        page = destination
    }

    private func selectLibraryGrid(_ id: String) {
        if page == "library", libraryDisplayID == id, catalogLoading { return }
        if libraryDisplayID != id { clearLibraryFilters() }
        if libraries.contains(where: { $0.id == id }) {
            pendingLibraryID = nil
            selectedLibraryID = id
        } else {
            pendingLibraryID = id
        }
        page = "library"
        refresh(preservingHomeRecommendations: true, automatic: true)
    }

    func navigateBack() {
        guard canNavigateBack else { return }
        if let target = browseHistory.stepBack(from: currentBrowseVisit) { restoreBrowserVisit(target) }
        else { goBackFromDetail() }
    }

    func navigateForward() {
        guard canNavigateForward, let target = browseHistory.stepForward(from: currentBrowseVisit) else { return }
        restoreBrowserVisit(target)
    }

    private var hasReusableHomeCatalog: Bool {
        homeSnapshot?.homeLibraryID == selectedLibraryID && hasSearchableLibrary &&
            homeContentReady && catalogComplete && !catalogFailed && !resumeReadFailed &&
            serverBrowseError == nil && canCacheContinuing
    }

    // A warm tab switch can display the authorized catalog immediately. Keep
    // the work of clearing, sorting and refreshing out of the tab animation.
    // Cold, failed and provisional catalogs always take the immediate path.
    private func refreshAfterTabSelection() {
        // Search and details temporarily cover Home. They must not lose the
        // access check, or refresh the wrong route while the user is there.
        settledHomeRefresh?.cancel()
        settledHomeRefresh = nil
        pendingHomeCheck = generation
        guard detail == nil else { return }
        settledHomeRefresh = Task { @MainActor [weak self, generation, connection, selectedLibraryID] in
            do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.settledHomeRefresh = nil
            self.pendingHomeCheck = nil
            guard self.page == "home", self.detail == nil, self.generation == generation,
                  self.connection == connection, self.selectedLibraryID == selectedLibraryID,
                  self.hasReusableHomeCatalog else { return }
            // The same fully loaded scope is still on screen. Compare the
            // server response with it before publishing or sorting any rows.
            self.refresh(preservingHomeRecommendations: true, automatic: true, retainingLiveCatalog: true)
        }
    }

    // Cancelling a search uncovers the same live catalog. A different route,
    // a provisional preview or a failed read still needs normal revalidation.
    private func canReuseSearchOriginCatalog(_ visit: BrowseVisit) -> Bool {
        guard (page == "searchLibrary" && searchSource == nil && visit.page == "home")
                || (page == "searchServer" && searchSource == .library && visit.page == "library"),
              visit.connection == connection, visit.libraryID == selectedLibraryID,
              hasReusableHomeCatalog else { return false }
        return true
    }

    private func restoreBrowserVisit(_ visit: BrowseVisit) {
        applyingBrowserNavigation = true
        reusingSearchOriginCatalog = canReuseSearchOriginCatalog(visit)
        defer { applyingBrowserNavigation = false; reusingSearchOriginCatalog = false }
        if restoreSeriesPresentation(visit) { return }
        dismissDetail()
        if browseLevel != visit.level { browseLevel = visit.level }
        if visit.page == "library", !visit.libraryID.isEmpty,
           visit.libraryID != libraryDisplayID || (!usesLibraryGrid && !reusingSearchOriginCatalog) {
            selectLibraryGrid(visit.libraryID)
        } else if !visit.libraryID.isEmpty {
            changeLibrary(visit.libraryID)
        }
        if currentLibraryQuery != visit.libraryQuery {
            restoringVisitQuery = true
            query = visit.libraryQuery.text
            filterYear = visit.libraryQuery.year
            filterGenre = visit.libraryQuery.genre
            watchFilter = visit.libraryQuery.watched
            favoritesOnly = visit.libraryQuery.favoritesOnly
            sortOrder = visit.libraryQuery.sort
            restoringVisitQuery = false
            updateLibraryResults()
        }
        if searchSource != visit.searchSource { searchSource = visit.searchSource }
        if searchTerm != visit.searchTerm { searchTerm = visit.searchTerm }
        if searchDraft != visit.searchDraft { searchDraft = visit.searchDraft }
        if page != visit.page { page = visit.page }
        if searchPosition != visit.searchPosition { searchPosition = visit.searchPosition }
        if let location = visit.detail {
            detailOriginPage = visit.detailOriginPage
            detailFromHomeResume = visit.detailFromHomeResume
            detailHistory = visit.parents
            openDetail(location)
        }
    }

    /// "View all" and the preview share one live series. History owns the
    /// selection, while the current server response owns episode membership.
    private func restoreSeriesPresentation(_ visit: BrowseVisit) -> Bool {
        guard let target = visit.detail, let seasonID = target.seasonID,
              target.item.type == "Series", detail?.type == "Series",
              visit.matches(page: page, libraryID: libraryDisplayID, itemID: detail?.id),
              visit.connection == connection, canBrowseCurrentMedia,
              target.seriesPresentation.showsAll != seriesPresentation.showsAll,
              target.seriesPresentation.returnsToPreview || seriesPresentation.returnsToPreview,
              !isToolbarRefreshing, !seriesLoading, seriesError == nil,
              let live = displayedSequence, live.seriesID == target.item.id else { return false }
        let current = currentBrowseVisit
        guard visit.level == current.level, visit.libraryQuery == current.libraryQuery, visit.searchSource == searchSource,
              visit.searchTerm == searchTerm, visit.searchDraft == searchDraft,
              visit.detailOriginPage == detailOriginPage, visit.detailFromHomeResume == detailFromHomeResume,
              visit.parents.map(\.item.id) == detailHistory.map(\.item.id) else { return false }
        cancelResumeWatching()
        let season = seasons.contains { $0.id == seasonID } ? seasonID : ""
        selectSeason(season)
        restoreSeriesPreview(target.seriesPresentation, from: target.sequence)
        return true
    }

    /// Reordering a season can move a preview to another batch. A reused ID
    /// with different episode coordinates must not inherit that selection.
    private func restoreSeriesPreview(_ presentation: SeriesPresentation, from previousSequence: EpisodeSequence?) {
        var state = presentation
        if let selected = state.selectedEpisodeID, previousSequence?.seriesID == displayedSequence?.seriesID,
           let previous = previousSequence?.orderedEpisodes.first(where: { $0.id == selected }),
           let index = episodes.firstIndex(where: { $0.matchesPlaybackTarget(previous) }) {
            state.batch = index / 10
        } else {
            state.selectedEpisodeID = nil
            state.batch = min(state.batch, max(0, episodes.count - 1) / 10)
        }
        seriesPresentation = state
    }

    func cancelSearch() {
        guard BrowseDestination(rawValue: page)?.isSearch == true, browserNavigationAllowed else { return }
        // Skip intermediate scopes without mounting them or restarting their
        // catalog requests. Forward still visits them in the original order.
        var current = currentBrowseVisit
        while canRestore(browseHistory.back.last), let target = browseHistory.stepBack(from: current) {
            if BrowseDestination(rawValue: target.page)?.isSearch != true {
                restoreBrowserVisit(target)
                return
            }
            current = target
        }
        navigate(to: "home")
    }

    func changeLibrary(_ id: String) {
        guard let connection, libraries.contains(where: { $0.id == id }), selectedLibraryID != id else { return }
        // The picker may establish its first selection as /Views arrives.
        // There is no previous library to revisit until one was selected.
        if !selectedLibraryID.isEmpty { recordBrowserDeparture() }
        invalidateServerBrowse()
        pendingLibraryID = nil
        selectedLibraryID = id; clearLibraryFilters(); dismissDetail()
        loadSelectedCatalog(connection)
    }

    private func loadSelectedCatalog(_ connection: ServerConnection) {
        silentHomeRefresh = page == "library"
        let requestID = beginCatalogRequest()
        let id = selectedLibraryID
        guard !id.isEmpty else {
            catalogComplete = true; windowChanges.catalogLoad = .idle; continuingLoading = false; loading = false
            return
        }
        browseTask = Task {
            do {
                let api = try client(for: connection)
                await restoreLibraryIfNeeded(connection, requestID: requestID)
                try Task.checkCancellation()
                async let resumeError = loadContinuing(api: api, requestID: requestID)
                await loadCatalog(api: api, libraryID: id, requestID: requestID)
                let message = await resumeError
                guard generation == requestID else { return }
                if let message, !catalogFailed, !(silentHomeRefresh && usesLibraryGrid) {
                    displayHomeError(message.text, transient: message.transient, hasFallback: hasCachedHomeContinuing)
                }
            } catch {
                guard generation == requestID else { return }
                diagnostics.record(.refresh, error: error)
                resumeReadFailed = true
                catalogFailed = true; windowChanges.catalogLoad = .idle; continuingLoading = false; loading = false
                displayError(error.localizedDescription)
            }
        }
    }
    private func pendingState(for connection: ServerConnection) -> PendingUserState? {
        saved.pendingUserStates.first { $0.serverID == connection.serverID && $0.userID == connection.userID }
    }
    private func userStateBlocksPlayback(for connection: ServerConnection) -> Bool {
        if let account = changingPlayedAccount, account.serverID == connection.serverID, account.userID == connection.userID { return true }
        if let pending = pendingState(for: connection), case .played = pending.action { return true }
        return false
    }
    // Serialize all writes, but only show progress on the originating item.
    var userStateBusy: Bool { userStateWrite != nil }
    var detailUserStateBusy: Bool {
        guard let write = userStateWrite, let detail, let connection,
              connection.id == write.connection.id, connection.serverID == write.connection.serverID,
              connection.userID == write.connection.userID else { return false }
        return Self.matchesItemIdentity(write.item, response: detail, sequence: detailEpisodeSequence)
    }
    var userStateNeedsRefresh: Bool { !userStateBusy && (connection.flatMap { pendingState(for: $0) } != nil) }
    var canEditPlayedState: Bool {
        guard !launchingPlayback else { return false }
        guard let player, let connection else { return true }
        // Keep stopping/finished controllers protected until the window's final stop
        // completes. Alternate IP/domain connections still share one user history.
        return player.connection.serverID != connection.serverID || player.connection.userID != connection.userID
    }
    func canFavorite(_ item: MediaItem) -> Bool {
        connection.map { MediaUserStateCapabilities.canFavorite(item: item, connection: $0) } ?? false
    }
    func canSetPlayed(_ item: MediaItem) -> Bool {
        connection.map { MediaUserStateCapabilities.canSetPlayed(item: item, connection: $0) } ?? false
    }
    func toggleFavorite(_ item: MediaItem) { changeUserState(item, action: .favorite(!item.userData.isFavorite)) }
    func setPlayed(_ item: MediaItem, played: Bool) { changeUserState(item, action: .played(played)) }
    private func changeUserState(_ item: MediaItem, action: MediaUserStateAction) {
        guard let connection, !terminating, !revokingConnections.contains(connection.id), !userStateBusy, !userStateNeedsRefresh,
              !detailLoading, let current = detail,
              Self.matchesItemIdentity(item, response: current, sequence: detailEpisodeSequence) else { return }
        switch action {
        case .favorite: guard canFavorite(item) else { return }
        case .played: guard canSetPlayed(item), canEditPlayedState else { return }
        }
        // Capture the validated episode identity before navigation can change the visible sequence.
        let seriesID = item.type == "Episode" ? (item.seriesID ?? current.seriesID ?? detailEpisodeSequence?.seriesID) : nil
        var target = Self.preservingEpisodeIdentity(in: current, from: item)
        if target.type == "Episode" { target.seriesID = seriesID }
        userStateWrite = (connection, target)
        userStateError = nil
        if case .played = action { changingPlayedAccount = (connection.serverID, connection.userID) }
        userStateTask = Task {
            defer { userStateWrite = nil; changingPlayedAccount = nil; userStateTask = nil }
            var dispatched = false
            var submittedIntentID: UUID?
            do {
                let api = try client(for: connection)
                var affectedIDs: Set<String> = [item.id]
                if case .played = action, item.type == "Series" {
                    affectedIDs.formUnion(try await api.episodes(seriesID: item.id).map(\.id))
                }
                try Task.checkCancellation()
                guard !terminating, saved.selectedID == connection.id,
                      saved.connections.contains(where: { $0.id == connection.id && $0.userID == connection.userID && $0.certificatePin == connection.certificatePin }),
                      !revokingConnections.contains(connection.id) else { return }
                if case .played = action { guard canEditPlayedState else { return } }
                let intent = PendingUserState(connectionID: connection.id, serverID: connection.serverID, userID: connection.userID,
                    itemID: item.id, itemType: item.type, seriesID: seriesID, action: action, affectedIDs: affectedIDs)
                submittedIntentID = intent.id
                var candidate = saved
                candidate.pendingUserStates.append(intent)
                // No server write may happen unless its uncertain outcome can survive a restart.
                try write(candidate); saved = candidate
                dispatched = true
                let full: MediaItem
                switch action {
                case .favorite(let value): full = try await api.setFavorite(item: item, isFavorite: value)
                case .played(let value): full = try await api.setPlayed(item: item, played: value)
                }
                try Task.checkCancellation()
                guard try await reconcileUserState(full, api: api, connection: connection, expectedIntentID: intent.id) else { return }
                guard !terminating, let selected = self.connection,
                      selected.serverID == connection.serverID, selected.userID == connection.userID else { return }
                if selected == connection, let current = detail {
                    var readback = full
                    readback.userData = current.userData
                    applyDetailReadback(readback, for: item)
                }
                switch action {
                case .favorite: revalidateAfterMediaChange(.favorite)
                case .played: revalidateAfterMediaChange(.played)
                }
            } catch {
                var definitelyRejected = !dispatched
                if case MediaServerError.httpStatus(let code) = error, (400..<500).contains(code) { definitelyRejected = true }
                if definitelyRejected, let submittedIntentID {
                    do { try removePendingState(connection: connection, expectedIntentID: submittedIntentID) }
                    catch {
                        if let selected = self.connection, pendingState(for: selected)?.id == submittedIntentID {
                            userStateError = "本机未能清理待确认的修改记录。请检查存储空间，然后重新读取状态。"
                        }
                    }
                }
                // A read-only account can still browse after a denied write.
                // An expired credential or rejected certificate revokes access.
                if error as? MediaServerError != .httpStatus(403) {
                    discardDeniedStateAccess(error, source: connection)
                }
                guard saved.selectedID == connection.id, !terminating else { return }
                let pending = pendingState(for: connection)
                if let submittedIntentID, let pending, pending.id != submittedIntentID { return }
                if userStateError == nil, detailUserStateBusy || pending != nil {
                    userStateError = error.localizedDescription
                }
            }
        }
    }
    private func removePendingState(connection: ServerConnection, expectedIntentID: UUID) throws {
        guard pendingState(for: connection)?.id == expectedIntentID else { return }
        var candidate = saved
        candidate.pendingUserStates.removeAll { $0.id == expectedIntentID && $0.serverID == connection.serverID && $0.userID == connection.userID }
        try write(candidate); saved = candidate
    }
    private func reconcileUserState(_ full: MediaItem, api: MediaServerClient, connection: ServerConnection,
                                    expectedIntentID: UUID) async throws -> Bool {
        // A read belongs to the intent captured before its suspension. Another
        // read can finish that intent and let the user submit an identical new
        // one while this response is still in flight (an ABA replacement).
        guard let pending = pendingState(for: connection), pending.id == expectedIntentID else { return false }
        guard pending.itemID == full.id, pending.itemType == full.type,
              full.userData.playedKnown, (!connection.kind.supportsFavorites || full.userData.isFavoriteKnown), full.userData.playbackPositionKnown,
              full.userData.playbackPositionTicks >= 0 else { throw MediaUserStateError.outcomeUncertain }
        if pending.itemType == "Episode", let expected = pending.seriesID, let actual = full.seriesID, expected != actual {
            throw MediaUserStateError.outcomeUncertain
        }
        var target = full
        if target.type == "Episode", target.seriesID == nil { target.seriesID = pending.seriesID }
        var change: MediaCacheChange
        switch pending.action {
        case .favorite: change = .init(item: target, kind: .favorite)
        case .played:
            change = .init(item: target, kind: .played)
            // A Series response cannot tell us which episodes still have
            // progress. Only merge verified children of this specific write.
            if full.type == "Series" {
                let children = try? await api.episodes(seriesID: full.id)
                try Task.checkCancellation()
                guard pendingState(for: connection)?.id == expectedIntentID,
                      !revokingConnections.contains(connection.id) else { return false }
                for episode in children ?? [] where episode.type == "Episode" && episode.seriesID == full.id
                    && pending.affectedIDs.contains(episode.id) && episode.userData.playedKnown
                    && episode.userData.playbackPositionKnown && episode.userData.playbackPositionTicks >= 0 {
                    change.related[episode.id] = episode
                }
            }
        }
        var candidate = saved
        candidate.pendingUserStates.removeAll { $0.id == expectedIntentID && $0.serverID == connection.serverID && $0.userID == connection.userID }
        if case .played(let desired) = pending.action, full.userData.played == desired {
            candidate.recovery.removeAll { $0.serverID == connection.serverID && $0.userID == connection.userID && pending.affectedIDs.contains($0.itemID) }
        }
        do { try write(candidate); saved = candidate }
        catch {
            // Retain the durable marker and block playback until local cleanup succeeds.
            if let selected = self.connection, pendingState(for: selected)?.id == expectedIntentID {
                userStateError = "服务器状态已读取，但本机旧续播记录未能安全清理。请修复存储问题后重新读取状态，再继续播放。"
            }
            throw error
        }
        if case .played = pending.action {
            // A rejected edit must not discard a valid final playback read.
            // Retire only overlapping reads once the newer state is confirmed.
            for key in playbackReadbacks.keys where key.serverID == connection.serverID && key.userID == connection.userID
                && pending.affectedIDs.contains(key.itemID) {
                playbackReadbacks.removeValue(forKey: key)?.task.cancel()
            }
        }
        publishMediaChange(change, source: connection)
        return true
    }
    private func reconcilePendingUserState(api: MediaServerClient, connection: ServerConnection) async throws {
        guard let pending = pendingState(for: connection), !userStateBusy else { return }
        let full = try await api.item(id: pending.itemID)
        try Task.checkCancellation()
        guard !userStateBusy, !terminating, !revokingConnections.contains(connection.id) else { return }
        let reconciled = try await reconcileUserState(full, api: api, connection: connection, expectedIntentID: pending.id)
        if reconciled, saved.selectedID == connection.id { userStateError = nil }
    }
    func showDetail(_ item: MediaItem, fromHero: Bool = false, fromHomeRecent: Bool = false) {
        showDetail(item, preflighted: false, fromHero: fromHero, fromHomeRecent: fromHomeRecent)
    }
    private func showDetail(_ item: MediaItem, preflighted: Bool, fromHero: Bool = false, fromHomeRecent: Bool = false) {
        guard !terminating, canBrowseCurrentMedia else { return }
        if detail?.id != item.id { recordBrowserDeparture() }
        cancelResumeWatching()
        let context = item.type == "Episode" ? displayedSequence ?? detailEpisodeSequence : nil
        var location = DetailLocation(item: item, seasonID: nil, sequence: context, fromHero: fromHero)
        if var current = currentDetailLocation {
            if current.item.id == item.id {
                current.item = item
                openDetail(current, preflighted: preflighted)
                return
            }
            detailHistory.append(current)
            if item.type == "Series", current.item.type == "Episode",
               (current.item.seriesID ?? detailEpisodeSequence?.seriesID) == item.id {
                location.sourceEpisode = current.item
            }
        } else {
            detailHistory = []
            detailOriginPage = page
            detailFromHomeResume = page == "home" && !fromHero && !fromHomeRecent
        }
        openDetail(location, preflighted: preflighted)
    }
    var detailBackTitle: String {
        if seriesPresentation.showsAll && seriesPresentation.returnsToPreview { return "返回剧集" }
        if let previous = detailHistory.last { return "返回\(previous.item.type == "Series" ? "剧集" : "详情")" }
        return "返回" + (BrowseDestination(rawValue: detailOriginPage)?.title ?? "媒体库")
    }
    var detailBackTargetID: String? {
        seriesPresentation.showsAll && seriesPresentation.returnsToPreview ? detail?.id : detailHistory.last?.item.id
    }
    func hasDetailHistory(itemID: String) -> Bool { detailHistory.contains { $0.item.id == itemID } }
    func goBackFromDetail() {
        guard !terminating, detail != nil else { return }
        if seriesPresentation.showsAll && seriesPresentation.returnsToPreview {
            if browserNavigationAllowed, canRestore(browseHistory.back.last), browseHistory.back.last?.detail?.item.id == detail?.id {
                _ = browseHistory.stepBack(from: currentBrowseVisit)
            }
            seriesPresentation.showsAll = false
            seriesPresentation.returnsToPreview = false
            return
        }
        browseHistory.returnFromDetail(currentBrowseVisit, to: detailBackTargetID, on: detailOriginPage)
        applyingBrowserNavigation = true
        defer { applyingBrowserNavigation = false }
        cancelResumeWatching()
        if let previous = detailHistory.popLast() {
            openDetail(previous)
        } else {
            let origin = detailOriginPage
            dismissDetail()
            page = origin
        }
    }

    // A saved UUID can outlive its account or server route. Display labels
    // alone do not change access. Re-login cancels the visit in activateSelection.
    private func acceptsDetailResponse(from requested: ServerConnection) -> Bool {
        guard browserSessionAvailable, canBrowseCurrentMedia, var current = connection else { return false }
        current.name = requested.name
        current.username = requested.username
        return current == requested
    }

    private func openDetail(_ location: DetailLocation, preflighted: Bool = false) {
        guard !terminating else { return }
        endToolbarRefresh()
        detailTask?.cancel(); detailTask = nil
        let item = location.item
        let existingContext = location.sequence
        detailEpisodeSequence = item.type == "Episode" && existingContext?.orderedEpisodes.contains(where: { $0.id == item.id }) == true ? existingContext : nil
        windowChanges.detailMetadataID = preflighted ? nil : item.id
        detail = item; detailFromHero = location.fromHero; detailLoading = !preflighted
        let requestID = UUID(); detailGeneration = requestID
        resetSeries()
        if seriesPresentation != location.seriesPresentation { seriesPresentation = location.seriesPresentation }
        // Only a validated, just-fetched playback choice can bypass enrichment.
        // A second response missing versions must not erase that choice.
        if preflighted { return }
        guard let connection else { detailLoading = false; return }
        if item.type == "Series" {
            pendingSeries = (connection, location)
            loadSeries(item.id, connection: connection)
        }
        detailTask = Task {
            defer {
                if detailGeneration == requestID {
                    detailTask = nil
                    detailLoading = false
                }
            }
            do {
                try Task.checkCancellation()
                guard !terminating else { return }
                let full = try await client(for: connection).item(id: item.id)
                try Task.checkCancellation()
                guard detailGeneration == requestID, acceptsDetailResponse(from: connection) else { return }
                guard applyDetailReadback(full, for: item) else {
                    throw MediaServerError.invalidResponse
                }
            } catch is CancellationError { }
            catch {
                guard detailGeneration == requestID, acceptsDetailResponse(from: connection) else { return }
                diagnostics.record(.detail, error: error)
                discardDeniedBrowseHistory(error)
                errorMessage = error.localizedDescription
            }
        }
    }
    private func resetSeries() {
        seriesTask?.cancel(); seriesTask = nil
        seriesGeneration = UUID(); displayedSequence = nil; pendingSeries = nil
        if !seasons.isEmpty { seasons = [] }
        if !episodes.isEmpty { episodes = [] }
        if !selectedSeasonID.isEmpty { selectedSeasonID = "" }
        if seriesLoading { seriesLoading = false }
        if seriesError != nil { seriesError = nil }
        if seriesPresentation != SeriesPresentation() { seriesPresentation = SeriesPresentation() }
    }
    private func loadSeries(_ seriesID: String, connection: ServerConnection) {
        guard !terminating else { return }
        seriesTask?.cancel()
        let requestID = UUID(); seriesGeneration = requestID; seriesLoading = true
        seriesTask = Task {
            defer {
                if seriesGeneration == requestID {
                    seriesTask = nil
                    seriesLoading = false
                }
            }
            do {
                try Task.checkCancellation()
                guard !terminating else { return }
                let api = try client(for: connection)
                async let loadedSeasons = api.seasons(seriesID: seriesID)
                async let loadedEpisodes = api.episodes(seriesID: seriesID, seasonID: nil)
                let (newSeasons, allEpisodes) = try await (loadedSeasons, loadedEpisodes)
                try Task.checkCancellation()
                guard seriesGeneration == requestID, detail?.id == seriesID, detail?.type == "Series",
                      acceptsDetailResponse(from: connection), let location = currentDetailLocation else { return }
                let sequence = EpisodeSequence(seriesID: seriesID, episodes: allEpisodes, seasons: newSeasons)
                pendingSeries = nil
                displayedSequence = sequence; seasons = newSeasons
                let selection: String
                if let preferredSeasonID = location.seasonID,
                   preferredSeasonID.isEmpty || newSeasons.contains(where: { $0.id == preferredSeasonID }) {
                    selection = preferredSeasonID
                } else if let sourceEpisode = location.sourceEpisode {
                    let matches = allEpisodes.filter { $0.id == sourceEpisode.id }
                    if matches.count == 1, matches[0].matchesPlaybackTarget(sourceEpisode) {
                        selection = EpisodeNavigationPresentation.seasonID(for: sourceEpisode.id, in: sequence)
                    } else {
                        selection = ""
                    }
                } else { selection = newSeasons.first?.id ?? "" }
                selectedSeasonID = selection
                episodes = selection.isEmpty ? sequence.orderedEpisodes : sequence.episodes(in: selection)
                restoreSeriesPreview(seriesPresentation, from: location.sequence)
            } catch is CancellationError { }
            catch {
                guard seriesGeneration == requestID, detail?.id == seriesID,
                      acceptsDetailResponse(from: connection) else { return }
                diagnostics.record(.detail, error: error)
                seriesError = error.localizedDescription
            }
        }
    }
    var previewEpisode: MediaItem? {
        episodes.first { $0.id == seriesPresentation.selectedEpisodeID }
    }
    var hasSeasonPicker: Bool {
        !seasons.isEmpty && (seasons.count != 1 || displayedSequence?.hasSingleCompleteSeason != true)
    }
    // The series header follows the complete sequence even while the shelf
    // previews a different episode or is filtered to another season.
    var seriesResumeCandidate: MediaItem? { displayedSequence?.resumeCandidate }
    var seriesPlaybackCandidate: MediaItem? { previewEpisode ?? seriesResumeCandidate }

    /// Navigate within the authoritative sequence. A stale button must not move
    /// a different account, series or newly refreshed playback target.
    @discardableResult
    func locateSeriesEpisode(seriesID: String, episodeID: String, connectionID: UUID) -> Bool {
        guard !terminating, canBrowseCurrentMedia, connection?.id == connectionID,
              detail?.type == "Series", detail?.id == seriesID,
              !detailLoading, !seriesLoading, seriesError == nil, !isToolbarRefreshing,
              !launchingPlayback, resumeLoadingID == nil, !userStateBusy, !userStateNeedsRefresh,
              let sequence = displayedSequence, sequence.seriesID == seriesID,
              let candidate = sequence.resumeCandidate, candidate.id == episodeID else { return false }
        let season = EpisodeNavigationPresentation.seasonID(for: episodeID, in: sequence)
        // Record the original all-episodes visit before changing its season.
        if seriesPresentation.showsAll && seriesPresentation.returnsToPreview { goBackFromDetail() }
        selectSeason(season)
        preview(candidate)
        return previewEpisode?.id == episodeID
    }

    func showAllEpisodes() {
        guard detail?.type == "Series", !seriesPresentation.showsAll else { return }
        recordBrowserDeparture()
        seriesPresentation.showsAll = true
        seriesPresentation.returnsToPreview = true
    }

    func selectEpisodeBatch(_ index: Int) {
        guard index >= 0, !episodes.isEmpty, index <= (episodes.count - 1) / 10 else { return }
        if let selected = seriesPresentation.selectedEpisodeID,
           !episodes.dropFirst(index * 10).prefix(10).contains(where: { $0.id == selected }) {
            seriesPresentation.selectedEpisodeID = nil
        }
        seriesPresentation.batch = index
    }

    func preview(_ episode: MediaItem) {
        guard let index = episodes.firstIndex(where: { $0.id == episode.id }) else { return }
        if seriesPresentation.showsAll && seriesPresentation.returnsToPreview { goBackFromDetail() }
        else { seriesPresentation.showsAll = false }
        seriesPresentation.batch = index / 10
        seriesPresentation.selectedEpisodeID = episode.id
    }
    /// Resolve an unknown parent before committing visual navigation. A caller
    /// may synchronously prepare its transition and call showDetail only once
    /// this lookup is still current and validated. History returns stay local.
    func showSeries(for episode: MediaItem, commitResolved: ((MediaItem) -> Void)? = nil) {
        guard !terminating, let seriesID = episode.seriesID ?? detailEpisodeSequence?.seriesID, let connection else { return }
        endToolbarRefresh()
        cancelResumeWatching()
        if let index = detailHistory.lastIndex(where: { $0.item.id == seriesID && $0.item.type == "Series" }) {
            browseHistory.returnFromDetail(currentBrowseVisit, to: seriesID, on: detailOriginPage)
            let previous = detailHistory[index]
            detailHistory.removeSubrange(index...)
            openDetail(previous)
            seriesPresentation.showsAll = true
            return
        }
        detailTask?.cancel()
        windowChanges.detailMetadataID = nil
        let requestID = UUID(); detailGeneration = requestID; detailLoading = true
        detailTask = Task {
            defer {
                if detailGeneration == requestID {
                    detailTask = nil
                    detailLoading = false
                }
            }
            do {
                try Task.checkCancellation()
                guard !terminating else { return }
                let series = try await client(for: connection).item(id: seriesID)
                try Task.checkCancellation()
                guard detailGeneration == requestID, acceptsDetailResponse(from: connection) else { return }
                guard series.id == seriesID, series.type == "Series" else { throw MediaServerError.invalidResponse }
                if let commitResolved { commitResolved(series) }
                else { showDetail(series) }
                if detail?.id == seriesID { seriesPresentation.showsAll = true }
            } catch is CancellationError { }
            catch {
                guard detailGeneration == requestID, acceptsDetailResponse(from: connection) else { return }
                diagnostics.record(.detail, error: error)
                errorMessage = error.localizedDescription
            }
        }
    }
    func selectSeason(_ id: String) {
        guard !terminating, let sequence = displayedSequence, id.isEmpty || seasons.contains(where: { $0.id == id }) else { return }
        if selectedSeasonID != id {
            seriesPresentation.batch = 0
            seriesPresentation.selectedEpisodeID = nil
        }
        selectedSeasonID = id; episodes = id.isEmpty ? sequence.orderedEpisodes : sequence.episodes(in: id)
    }
    func dismissDetail() {
        cancelResumeWatching()
        detailTask?.cancel(); detailTask = nil
        detailHistory = []
        detailGeneration = UUID()
        if detail != nil { detail = nil }
        if detailLoading { detailLoading = false }
        detailEpisodeSequence = nil
        resetSeries()
    }
    /// Resolve a browser resume intent without taking ownership of the current
    /// playback session. Only a definite target/version may replace that session.
    func resumeWatching(_ item: MediaItem, fromBeginning: Bool = false) {
        guard let connection, canBrowseCurrentMedia, !terminating, !userStateBusy, !userStateNeedsRefresh else { return }
        cancelResumeWatching()
        if !fromBeginning, let active = player, active.isActive, active.connection.id == connection.id,
           active.item.id == item.id || (item.type == "Series" && (active.item.seriesID == item.id || active.episodeSequence?.seriesID == item.id)) {
            requestPlayback(active.item, mode: active.requestedMode, mediaSourceID: active.requestedMediaSourceID)
            return
        }
        guard item.isPlayable || item.type == "Series" else { showDetail(item); return }
        let requestID = resumeGeneration
        let openingScreen = Self.currentPlaybackScreen
        resumeLoadingID = item.id
        resumeTask = Task {
            defer {
                if resumeGeneration == requestID { resumeLoadingID = nil; resumeTask = nil }
            }
            do {
                let api = try client(for: connection)
                var sequence: EpisodeSequence?
                let target: MediaItem
                if item.type == "Series" {
                    async let loadedSeasons = api.seasons(seriesID: item.id)
                    async let loadedEpisodes = api.episodes(seriesID: item.id, seasonID: nil)
                    let (newSeasons, allEpisodes) = try await (loadedSeasons, loadedEpisodes)
                    try Task.checkCancellation()
                    guard resumeIntentIsCurrent(requestID, connection: connection) else { return }
                    let resolved = EpisodeSequence(seriesID: item.id, episodes: allEpisodes, seasons: newSeasons)
                    guard let episode = BrowseResumeSelection.target(in: resolved, rawEpisodes: allEpisodes) else {
                        showDetail(item)
                        return
                    }
                    target = episode; sequence = resolved
                } else {
                    target = item
                    if item.type == "Episode", let context = displayedSequence ?? detailEpisodeSequence,
                       context.orderedEpisodes.contains(where: { $0.id == item.id }) {
                        sequence = context
                    }
                }
                // Summary tiles may omit versions. Inspect fresh metadata before
                // changing the old playback generation or cancelling its EOF gate.
                let response = try await api.item(id: target.id)
                try Task.checkCancellation()
                guard resumeIntentIsCurrent(requestID, connection: connection) else { return }
                guard Self.matchesPlaybackTarget(target, response: response, sequence: sequence) else {
                    displayError("服务器返回的内容与所选条目不符，请刷新后重试。")
                    return
                }
                var fresh = Self.preservingKnownPlaybackMetadata(in: response, from: target)
                // Never infer an edition from the order of sources or a cached tile.
                let bookmark = !fromBeginning && target.type == "Movie"
                    ? recovery(for: target.id, connection: connection) : nil
                let previous = bookmark?.edition
                let pinned = previous != nil && previous?.connectionID == connection.id
                let restored = pinned ? bookmark?.matchingEdition(in: response, connection: connection) : nil
                if pinned && response.mediaSources.isEmpty { fresh.requiresVersionReadback = true }
                if restored == nil && (fresh.requiresExplicitPlaybackVersion ||
                    (pinned && previous?.mediaSourceID != fresh.mediaSources.first?.id)) {
                    showDetail(fresh, preflighted: true)
                    if let sequence { detailEpisodeSequence = sequence }
                    detailStartsFromBeginning = fromBeginning
                    return
                }
                // A sole known edition is explicit even if subsequent server
                // metadata adds another version; the playback planner must not
                // silently choose a different timeline.
                let previousPlaybackGeneration = playbackGeneration
                requestPlayback(fresh, mediaSourceID: restored ?? fresh.mediaSources.first?.id, fromBeginning: fromBeginning,
                                resolvedSequence: sequence, openingScreen: openingScreen)
                if launchingPlayback, playbackGeneration != previousPlaybackGeneration {
                    resumePlaybackIntent = playbackGeneration
                    resumeLoadingID = item.id
                }
            } catch is CancellationError { }
            catch {
                guard resumeIntentIsCurrent(requestID, connection: connection) else { return }
                diagnostics.record(.playbackPreparation, error: error)
                discardDeniedBrowseHistory(error)
                guard resumeIntentIsCurrent(requestID, connection: connection) else {
                    displayError(error.localizedDescription)
                    return
                }
                showDetail(item)
                detailStartsFromBeginning = fromBeginning
                displayError("暂时无法确认播放内容，请在详情中重试或选择播放资源。\n" + error.localizedDescription)
            }
        }
    }

    // Keep the known coordinates after validating identity. Otherwise one
    // sparse response could hide an episode reassignment on the next read.
    private static func preservingEpisodeIdentity(in response: MediaItem, from target: MediaItem) -> MediaItem {
        guard response.type == "Episode" else { return response }
        var result = response
        result.seriesID = response.seriesID ?? target.seriesID
        result.seasonID = response.seasonID ?? target.seasonID
        result.parentID = response.parentID ?? target.parentID
        result.parentIndexNumber = response.parentIndexNumber ?? target.parentIndexNumber
        result.indexNumber = response.indexNumber ?? target.indexNumber
        result.indexNumberEnd = response.indexNumberEnd ?? target.indexNumberEnd
        return result
    }

    // An omitted source list cannot make a known ambiguous or unusable
    // version safe to autoplay. Keep all other fresh fields.
    private static func preservingKnownPlaybackMetadata(in response: MediaItem, from target: MediaItem) -> MediaItem {
        var result = preservingEpisodeIdentity(in: response, from: target)
        if response.isPlayable, response.mediaSources.isEmpty, target.requiresExplicitPlaybackVersion {
            result.mediaSources = target.mediaSources
            result.requiresVersionReadback = target.requiresVersionReadback
        }
        return result
    }

    private static func matchesPlaybackTarget(_ target: MediaItem, response: MediaItem, sequence: EpisodeSequence?) -> Bool {
        response.isPlayable && matchesItemIdentity(target, response: response, sequence: sequence)
    }

    // A mutation can finish after navigation. Match both its original target and
    // the visible detail, and carry choices forward from the most recent list.
    @discardableResult
    private func applyDetailReadback(_ response: MediaItem, for target: MediaItem) -> Bool {
        guard let current = detail,
              Self.matchesItemIdentity(target, response: response, sequence: detailEpisodeSequence, current: current) else {
            return false
        }
        let updated = Self.preservingKnownPlaybackMetadata(in: response, from: current)
        if updated != current { detail = updated }
        return true
    }

    private static func matchesItemIdentity(_ target: MediaItem, response: MediaItem, sequence: EpisodeSequence?,
                                            current: MediaItem? = nil) -> Bool {
        guard response.matchesPlaybackTarget(target) else { return false }
        // A partial response can omit the very field on which two earlier
        // snapshots disagree. Compare all known pairs before accepting it.
        if let current {
            guard current.matchesPlaybackTarget(target), response.matchesPlaybackTarget(current) else { return false }
        }
        guard target.type == "Episode", let seriesID = sequence?.seriesID else { return true }
        return [target.seriesID, response.seriesID, current?.seriesID].allSatisfy { $0 == nil || $0 == seriesID }
    }

    private func resumeIntentIsCurrent(_ requestID: UUID, connection: ServerConnection) -> Bool {
        !terminating && canBrowseCurrentMedia && !userStateBusy && !userStateNeedsRefresh && !userStateBlocksPlayback(for: connection)
            && resumeGeneration == requestID && self.connection == connection
            && !revokingConnections.contains(connection.id)
    }
    private func clearResumePreflight() {
        resumeGeneration = UUID(); resumeTask?.cancel(); resumeTask = nil
        if resumeLoadingID != nil { resumeLoadingID = nil }
    }
    private func cancelResumeWatching() {
        clearResumePreflight()
        // Once a resolved resume has entered real playback preparation, browser
        // cancellation can invalidate that new intent. Preflight never owns the
        // existing player's completion generation or natural-end gate.
        if resumePlaybackIntent != nil { invalidatePlaybackIntent() }
    }
    func requestEpisodePlayback(_ item: MediaItem, fromBeginning: Bool = false) {
        guard item.type == "Episode" else { return }
        resumeWatching(item, fromBeginning: fromBeginning)
    }
    struct RecoveryPrompt: Identifiable {
        let id = UUID()
        let item: MediaItem
        let connection: ServerConnection
        let mode: PlaybackMode
        let mediaSourceID: String?
        let remoteTicks: Int64
        let localTicks: Int64
        let generation: UUID
        let sequence: EpisodeSequence?
        let reuseWindow: Bool
        let autoPlayNext: Bool
        let continuationOwner: NativePlaybackController?
        let manualSwitchID: UUID?
        let playbackDefaults: ApplicationPreferences
    }
    private func cancelRevokedBrowserPlayback() {
        // Player-owned switches and automatic continuation can also present a
        // recovery prompt. Only the browser's pending launch depends on this list.
        if preparingBrowserPlayback == playbackGeneration ||
            (recoveryPrompt?.generation == playbackGeneration && recoveryPrompt?.continuationOwner == nil) {
            invalidatePlaybackIntent()
        }
    }
    /// Invalidate synchronously before awaiting a stop, metadata request, or window close.
    private func invalidatePlaybackIntent() {
        clearResumePreflight(); resumePlaybackIntent = nil; preparingBrowserPlayback = nil
        playbackGeneration = UUID(); recoveryPrompt = nil; launchingPlayback = false
        playbackOpeningScreen = nil
        player?.cancelAutomaticContinuation()
        player?.cancelEpisodeSwitch()
    }
    private func playbackIntentIsCurrent(_ requestID: UUID, connection: ServerConnection) -> Bool {
        !terminating && !userStateBlocksPlayback(for: connection) && playbackGeneration == requestID && saved.selectedID == connection.id
            && (resumePlaybackIntent != requestID || self.connection == connection)
            && saved.connections.contains(where: { $0.id == connection.id && $0.certificatePin == connection.certificatePin })
            && !revokingConnections.contains(connection.id)
    }
    private func continuationIsCurrent(_ owner: NativePlaybackController?, manualSwitchID: UUID?) -> Bool {
        guard let owner else { return true }
        guard player === owner else { return false }
        if let manualSwitchID { return owner.isEpisodeSwitchCurrent(manualSwitchID) }
        return owner.autoPlayNextEpisode && owner.canAutomaticallyContinue
    }
    private func allowsEpisodeSwitch(from owner: NativePlaybackController) -> Bool {
        !userStateBusy && !userStateNeedsRefresh && player === owner && !terminating
            && connection?.id == owner.connection.id && connection?.serverID == owner.connection.serverID
            && connection?.userID == owner.connection.userID
    }

    func requestEpisodeSwitch(to itemID: String, from owner: NativePlaybackController, fromBeginning: Bool = false) {
        guard allowsEpisodeSwitch(from: owner), owner.canSelectEpisode, let sequence = owner.episodeSequence,
              let target = sequence.orderedEpisodes.first(where: { $0.id == itemID }),
              fromBeginning || target.id != owner.item.id || !owner.isActive else { return }
        invalidatePlaybackIntent()
        let requestID = playbackGeneration
        let switchID = owner.beginEpisodeSwitch()
        // Source IDs identify versions of one episode. A restart or retry keeps
        // its actual version, while a different episode negotiates its own source.
        let mediaSourceID = target.id == owner.item.id ? (owner.playingMediaSourceID ?? owner.requestedMediaSourceID) : nil
        launchingPlayback = true
        Task {
            await preparePlayback(target, connection: owner.connection, mode: owner.requestedMode, mediaSourceID: mediaSourceID,
                                  fromBeginning: fromBeginning, sequence: sequence, requestID: requestID,
                                  reuseWindow: true, autoPlayNext: owner.autoPlayNextEpisode,
                                  continuationOwner: owner, manualSwitchID: switchID)
        }
    }
    private static var currentPlaybackScreen: NSRect? {
        let app = NSApplication.shared
        let screen = app.keyWindow?.screen ?? app.mainWindow?.screen
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return screen?.visibleFrame
    }

    func requestPlayback(_ item: MediaItem, mode: PlaybackMode = .automatic, mediaSourceID: String? = nil,
                         fromBeginning: Bool = false, resolvedSequence: EpisodeSequence? = nil, openingScreen: NSRect? = nil) {
        guard let connection, canBrowseCurrentMedia, item.isPlayable, !item.requiresVersionReadback,
              !terminating, !userStateBusy, !userStateNeedsRefresh else { return }
        if detailStartsFromBeginning, detail?.id == item.id { detailStartsFromBeginning = false }
        if !fromBeginning, let active = player, active.isActive,
           active.connection.id == connection.id, active.item.id == item.id,
           active.requestedMode == mode, active.requestedMediaSourceID == mediaSourceID {
            if let focusPlayback { focusPlayback() }
            else { playerWindow?.showWindow(nil); playerWindow?.window?.makeKeyAndOrderFront(nil) }
            return
        }
        let candidateSequence = resolvedSequence ?? displayedSequence ?? detailEpisodeSequence
        let sequence = candidateSequence?.orderedEpisodes.contains(where: { $0.id == item.id }) == true ? candidateSequence : nil
        invalidatePlaybackIntent()
        // Capture the launching display before metadata fetches or a recovery prompt can change focus.
        playbackOpeningScreen = openingScreen ?? Self.currentPlaybackScreen
        let requestID = playbackGeneration; launchingPlayback = true
        preparingBrowserPlayback = requestID
        let defaults = applicationPreferences
        Task { await preparePlayback(item, connection: connection, mode: mode, mediaSourceID: mediaSourceID,
                                     fromBeginning: fromBeginning, sequence: sequence, requestID: requestID,
                                     reuseWindow: false, autoPlayNext: defaults.autoPlayNextEpisode,
                                     playbackDefaults: defaults) }
    }
    private func preparePlayback(_ item: MediaItem, connection: ServerConnection, mode: PlaybackMode, mediaSourceID: String?,
                                 fromBeginning: Bool, sequence: EpisodeSequence?, requestID: UUID,
                                 reuseWindow: Bool, autoPlayNext: Bool, continuationOwner: NativePlaybackController? = nil,
                                 manualSwitchID: UUID? = nil, playbackDefaults: ApplicationPreferences? = nil) async {
        let defaults = continuationOwner?.playbackDefaults ?? playbackDefaults ?? applicationPreferences
        func isCurrent() -> Bool {
            playbackIntentIsCurrent(requestID, connection: connection)
                && continuationIsCurrent(continuationOwner, manualSwitchID: manualSwitchID)
        }
        defer {
            if playbackGeneration == requestID {
                launchingPlayback = false
                preparingBrowserPlayback = nil
                if resumePlaybackIntent == requestID { resumeLoadingID = nil }
            }
            if let manualSwitchID, continuationOwner?.isEpisodeSwitchCurrent(manualSwitchID) == true,
               continuationOwner?.episodeRecoveryChoice == nil { continuationOwner?.cancelEpisodeSwitch() }
        }
        do {
            guard isCurrent() else { return }
            // Natural completion already finalized this owner. A second manual stop would cancel its handoff.
            if let manualSwitchID, let owner = continuationOwner {
                await owner.stop(forEpisodeSwitch: manualSwitchID)
                guard isCurrent() else { return }
                guard owner.recoverProgressForEpisodeSwitch() else {
                    owner.nextEpisodeMessage = "当前集进度未能保存到本机或服务器，已停止切换。请检查连接和磁盘后再试。"
                    return
                }
            } else if continuationOwner == nil, let previous = player { await previous.stop() }
            guard isCurrent() else { return }
            let api = try client(for: connection)
            // A shelf restart just fetched the authoritative episode. Unlike a
            // resume, it never needs the previous player's final stop position.
            let response: MediaItem
            if fromBeginning && resumePlaybackIntent == requestID { response = item }
            else { response = try await api.item(id: item.id) }
            guard isCurrent() else { return }
            guard Self.matchesPlaybackTarget(item, response: response, sequence: sequence) else { throw MediaServerError.invalidResponse }
            let full = Self.preservingEpisodeIdentity(in: response, from: item)
            // Progress or editions may have changed while stopping the old player.
            if resumePlaybackIntent == requestID, item.type == "Movie", item.mediaSources.count > 1,
               recovery(for: item.id, connection: connection)?.matchingEdition(in: full, connection: connection) != mediaSourceID {
                showDetail(Self.preservingKnownPlaybackMetadata(in: full, from: item), preflighted: true)
                return
            }
            var context = sequence
            if full.type == "Episode", context == nil, let seriesID = full.seriesID {
                // Navigation is optional: a server without a usable series index can still play this episode.
                do {
                    async let allEpisodes = api.episodes(seriesID: seriesID, seasonID: nil)
                    async let allSeasons = api.seasons(seriesID: seriesID)
                    let (episodes, seasons) = try await (allEpisodes, allSeasons)
                    context = EpisodeSequence(seriesID: seriesID, episodes: episodes, seasons: seasons)
                } catch { context = nil }
            }
            guard isCurrent() else { return }
            let remote = fromBeginning ? 0 : full.userData.resumePositionTicks
            let unconfirmed = recovery(for: full.id, connection: connection).flatMap { $0.confirmed ? nil : max(0, $0.ticks) }
            if !fromBeginning, let local = unconfirmed, abs(local - remote) > 10_000_000 {
                let prompt = RecoveryPrompt(item: full, connection: connection, mode: mode, mediaSourceID: mediaSourceID,
                                               remoteTicks: remote, localTicks: local, generation: requestID,
                                               sequence: context, reuseWindow: reuseWindow, autoPlayNext: autoPlayNext,
                                               continuationOwner: continuationOwner, manualSwitchID: manualSwitchID,
                                               playbackDefaults: defaults)
                if manualSwitchID != nil, let owner = continuationOwner {
                    owner.episodeRecoveryChoice = EpisodeRecoveryChoice(localTicks: local, remoteTicks: remote)
                    owner.onChooseEpisodeRecovery = { [weak self] local in self?.resolveRecovery(prompt, local: local) }
                    owner.onCancelEpisodeRecovery = { [weak self, weak owner] in
                        guard let self, let owner, self.player === owner,
                              self.playbackIntentIsCurrent(requestID, connection: connection) else { return }
                        self.invalidatePlaybackIntent()
                        owner.nextEpisodeMessage = "已取消切换，可重新选择单集。"
                    }
                } else {
                    recoveryPrompt = prompt
                    continuationOwner?.nextEpisodeMessage = "下一集有不同的续播记录，请在主窗口选择播放位置。"
                    NSApplication.shared.windows.first { $0.title == "Seat" }?.makeKeyAndOrderFront(nil)
                }
                return
            }
            await startPlayback(full, connection: connection, mode: mode, mediaSourceID: mediaSourceID, ticks: remote,
                                sequence: context, requestID: requestID, reuseWindow: reuseWindow, autoPlayNext: autoPlayNext,
                                continuationOwner: continuationOwner, manualSwitchID: manualSwitchID, playbackDefaults: defaults)
        } catch {
            if isCurrent() {
                diagnostics.record(continuationOwner == nil ? .playbackPreparation : .episode, error: error)
                if let continuationOwner {
                    continuationOwner.nextEpisodeMessage = "切换未能完成，可在播放器中重新选集。"
                } else {
                    discardDeniedBrowseHistory(error)
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
    func chooseRecovery(local: Bool) {
        guard let prompt = recoveryPrompt else { return }
        recoveryPrompt = nil
        resolveRecovery(prompt, local: local)
    }
    func playbackPausedForMinimization(_ owner: NativePlaybackController) {
        guard player === owner, let prompt = recoveryPrompt,
              prompt.continuationOwner === owner, prompt.manualSwitchID == nil else { return }
        recoveryPrompt = nil
        owner.nextEpisodeMessage = "已因最小化暂停，可重新选择单集。"
    }
    private func resolveRecovery(_ prompt: RecoveryPrompt, local: Bool) {
        guard playbackIntentIsCurrent(prompt.generation, connection: prompt.connection),
              continuationIsCurrent(prompt.continuationOwner, manualSwitchID: prompt.manualSwitchID) else { return }
        prompt.continuationOwner?.episodeRecoveryChoice = nil
        prompt.continuationOwner?.onChooseEpisodeRecovery = nil
        prompt.continuationOwner?.onCancelEpisodeRecovery = nil
        if prompt.continuationOwner == nil { preparingBrowserPlayback = prompt.generation }
        launchingPlayback = true
        Task {
            await startPlayback(prompt.item, connection: prompt.connection, mode: prompt.mode, mediaSourceID: prompt.mediaSourceID,
                                ticks: local ? prompt.localTicks : prompt.remoteTicks, sequence: prompt.sequence,
                                requestID: prompt.generation, reuseWindow: prompt.reuseWindow, autoPlayNext: prompt.autoPlayNext,
                                continuationOwner: prompt.continuationOwner, manualSwitchID: prompt.manualSwitchID,
                                playbackDefaults: prompt.playbackDefaults)
            if let switchID = prompt.manualSwitchID, prompt.continuationOwner?.isEpisodeSwitchCurrent(switchID) == true {
                prompt.continuationOwner?.cancelEpisodeSwitch()
            }
            if playbackGeneration == prompt.generation { launchingPlayback = false; preparingBrowserPlayback = nil }
        }
    }
    private func startPlayback(_ item: MediaItem, connection: ServerConnection, mode: PlaybackMode, mediaSourceID: String?, ticks: Int64,
                               sequence: EpisodeSequence?, requestID: UUID, reuseWindow: Bool, autoPlayNext: Bool,
                               continuationOwner: NativePlaybackController? = nil, manualSwitchID: UUID? = nil,
                               playbackDefaults: ApplicationPreferences) async {
        guard playbackIntentIsCurrent(requestID, connection: connection) else { return }
        guard continuationIsCurrent(continuationOwner, manualSwitchID: manualSwitchID) else { return }
        // From this point the playback window, rather than the browsing page, owns
        // the intent. Returning to the library must not cancel its future episodes.
        preparingBrowserPlayback = nil
        if resumePlaybackIntent == requestID { resumePlaybackIntent = nil; resumeLoadingID = nil }
        let startTicks = ResumeRewindPolicy.startTicks(ticks, seconds: playbackDefaults.resumeRewindSeconds,
                                                     isContinuation: continuationOwner != nil)
        if let playbackLauncher {
            retireEarlierScans(for: connection)
            await playbackLauncher(item, connection, mode, mediaSourceID, startTicks)
            return
        }
        do {
            let api = try client(for: connection)
            let edition = item.type == "Movie" && item.mediaSources.count > 1 ? mediaSourceID : nil
            let controller = NativePlaybackController(item: item, connection: connection, client: api,
                mediaSourceID: mediaSourceID, applicationPreferences: playbackDefaults,
                diagnostics: diagnostics) { [weak self] ticks, confirmed in
                self?.saveRecovery(item: item.id, connection: connection, ticks: ticks, confirmed: confirmed, mediaSourceID: edition) ?? false
            }
            controller.preferenceAccess = playbackPreferencesAccess(item: item.id, connection: connection)
            bindControlLayout(to: controller)
            controller.updateInterfacePreferences(applicationPreferences)
            controller.configureSeriesSkip(seriesPlaybackPreferencesAccess(item: item, sequence: sequence, connection: connection))
            controller.autoPlayNextEpisode = autoPlayNext
            controller.episodeSequence = sequence
            controller.onMinimizePause = { [weak self, weak controller] in
                guard let controller else { return }
                self?.playbackPausedForMinimization(controller)
            }
            controller.onSelectEpisode = { [weak self, weak controller] itemID, fromBeginning in
                guard let controller else { return }
                self?.requestEpisodeSwitch(to: itemID, from: controller, fromBeginning: fromBeginning)
            }
            flushPlaybackVolume()
            if let continuationOwner {
                controller.inheritContinuationVolume(from: continuationOwner)
                controller.inheritContinuationPlaybackRate(from: continuationOwner)
            } else if playbackDefaults.rememberVolume { controller.applyInitialVolume(rememberedPlaybackVolume) }
            controller.onVolumeChange = { [weak self, weak controller] state in
                guard let controller else { return }
                self?.rememberPlaybackVolume(state, from: controller)
            }
            controller.nextEpisodeMessage = continuationOwner?.episodeProgressWarning
            controller.onNaturalCompletion = { [weak self] completed in
                await self?.advanceEpisode(after: completed, sequence: sequence, requestID: requestID)
            }
            if reuseWindow, let window = playerWindow, window.canReplaceController {
                player = controller; window.replaceController(controller)
            } else {
                // Clear ownership before closing the old window: its callback cannot clear this new session.
                let oldWindow = playerWindow
                let openingScreen = (reuseWindow ? oldWindow?.window?.screen?.visibleFrame : playbackOpeningScreen)
                    ?? Self.currentPlaybackScreen
                player = controller; playerWindow = nil
                oldWindow?.close()
                let window = PlaybackWindowController(controller: controller, openingScreen: openingScreen, onClosing: { [weak self] closingController in
                    guard self?.player === closingController else { return }
                    self?.flushPlaybackVolume()
                    self?.invalidatePlaybackIntent()
                }, onClose: { [weak self] closedController in
                    guard let self, self.player === closedController else { return }
                    self.flushPlaybackVolume()
                    self.invalidatePlaybackIntent(); self.player = nil; self.playerWindow = nil
                    if self.canBrowseCurrentMedia, self.connection?.serverID == connection.serverID,
                       self.connection?.userID == connection.userID,
                       self.playbackReadbacks[api.identity(for: closedController.item)] == nil {
                        self.revalidateAfterMediaChange(.progress)
                    }
                    NSApplication.shared.windows.first { $0.title == "Seat" }?.makeKeyAndOrderFront(nil)
                })
                playerWindow = window; window.showWindow(nil); window.window?.makeKeyAndOrderFront(nil)
            }
            // Only a current, automatic continuation can consume the optional
            // prefix. Fresh metadata, recovery and the normal plan still win.
            let preload = manualSwitchID == nil && applicationPreferences.preloadNextEpisode
                ? continuationOwner?.episodePreloader.take(for: item, connection: connection) : nil
            await controller.load(mode: mode, mediaSourceID: mediaSourceID, startTicks: startTicks, preload: preload)
        } catch {
            if playbackIntentIsCurrent(requestID, connection: connection) {
                diagnostics.record(continuationOwner == nil ? .playbackPreparation : .episode, error: error)
                if let continuationOwner { continuationOwner.nextEpisodeMessage = "切换未能完成，可在播放器中重新选集。" }
                else { errorMessage = error.localizedDescription }
            }
        }
    }
    func bindControlLayout(to controller: NativePlaybackController) {
        controller.onSetControlLayout = { [weak self, weak controller] layout in
            guard let self, let controller, self.player === controller else { return false }
            var current = self.applicationPreferences
            current.controlLayout = layout
            return self.updateApplicationPreferences(current)
        }
    }

    /// Called only after this episode's final progress write and engine teardown complete.
    func advanceEpisode(after controller: NativePlaybackController, sequence: EpisodeSequence?, requestID: UUID) async {
        guard !userStateBlocksPlayback(for: controller.connection), player === controller, controller.item.type == "Episode", controller.autoPlayNextEpisode, controller.canAutomaticallyContinue,
              playbackIntentIsCurrent(requestID, connection: controller.connection) else { return }
        guard controller.recoverProgressForEpisodeSwitch() else {
            controller.nextEpisodeMessage = "当前集进度未能保存到本机或服务器，已停止自动连播。请检查连接和磁盘后重新选集。"
            return
        }
        guard let sequence, let next = sequence.next(after: controller.item.id) else {
            controller.nextEpisodeMessage = "本剧已播放完，或暂无可播放的下一集"
            return
        }
        launchingPlayback = true
        controller.loadingNextEpisode = true
        defer { controller.loadingNextEpisode = false }
        await preparePlayback(next, connection: controller.connection, mode: controller.requestedMode, mediaSourceID: nil,
                              fromBeginning: false, sequence: sequence, requestID: requestID,
                              reuseWindow: true, autoPlayNext: controller.autoPlayNextEpisode, continuationOwner: controller)
    }
    func recovery(for itemID: String, connection: ServerConnection) -> RecoveryPoint? {
        saved.recovery.first { $0.serverID == connection.serverID && $0.userID == connection.userID && $0.itemID == itemID }
    }

    func playbackPreferences(item: String, connection: ServerConnection, mediaSourceID: String) -> FilmPlaybackPreferences {
        let identity = FilmPlaybackIdentity(connection: connection, itemID: item, mediaSourceID: mediaSourceID)
        return saved.playbackPreferences.first { $0.identity == identity } ?? FilmPlaybackPreferences(identity: identity)
    }

    func seriesPlaybackPreferences(seriesID: String, connection: ServerConnection) -> SeriesPlaybackPreferences {
        let identity = SeriesPlaybackIdentity(connection: connection, seriesID: seriesID)
        return saved.seriesPlaybackPreferences.first { $0.identity == identity } ?? SeriesPlaybackPreferences(identity: identity)
    }

    func saveSeriesPlaybackPreferences(_ preferences: SeriesPlaybackPreferences) throws {
        _ = try preferences.settings.validated()
        guard !preferences.identity.seriesID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !revokingConnections.contains(preferences.identity.connectionID),
              saved.connections.contains(where: {
                  $0.id == preferences.identity.connectionID && $0.serverID == preferences.identity.serverID
                      && $0.userID == preferences.identity.userID
              }) else { throw ApplicationPersistenceError.unavailable }
        var candidate = saved
        var updated = preferences; updated.updatedAt = Date()
        candidate.seriesPlaybackPreferences.removeAll { $0.identity == updated.identity }
        candidate.seriesPlaybackPreferences.append(updated)
        try write(candidate)
        saved = candidate
    }

    func seriesPlaybackPreferencesAccess(item: MediaItem, sequence: EpisodeSequence?, connection: ServerConnection) -> SeriesPlaybackPreferencesAccess? {
        guard item.type == "Episode" else { return nil }
        let seriesID: String
        if let explicit = item.seriesID, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard sequence == nil || sequence?.seriesID == explicit else { return nil }
            seriesID = explicit
        } else {
            guard let sequence, sequence.orderedEpisodes.contains(where: { $0.id == item.id }),
                  !sequence.seriesID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            seriesID = sequence.seriesID
        }
        let identity = SeriesPlaybackIdentity(connection: connection, seriesID: seriesID)
        return SeriesPlaybackPreferencesAccess(load: { [weak self] in
            self?.seriesPlaybackPreferences(seriesID: seriesID, connection: connection).settings ?? .init()
        }, save: { [weak self] settings in
            guard let self, !self.terminating else { throw ApplicationPersistenceError.unavailable }
            try self.saveSeriesPlaybackPreferences(.init(identity: identity, settings: settings))
        })
    }

    func savePlaybackPreferences(_ preferences: FilmPlaybackPreferences) throws {
        guard saved.connections.contains(where: {
            $0.id == preferences.identity.connectionID && $0.serverID == preferences.identity.serverID && $0.userID == preferences.identity.userID
        }) else { throw ApplicationPersistenceError.unavailable }
        if case .local(let archive) = preferences.subtitle {
            guard archive.connectionID == preferences.identity.connectionID else { throw SubtitleArchiveError.invalidReference }
            // Keep a missing remembered subtitle until the user explicitly
            // replaces it, without blocking independent audio/style changes.
            try subtitleArchive.validateReference(archive)
        }
        var candidate = saved
        var updated = preferences; updated.updatedAt = Date()
        candidate.playbackPreferences.removeAll { $0.identity == updated.identity }
        candidate.playbackPreferences.append(updated)
        try write(candidate)
        saved = candidate
    }

    func playbackPreferencesAccess(item: String, connection: ServerConnection) -> PlaybackPreferencesAccess {
        let archive = subtitleArchive
        // A new controller is created only after the previous player has stopped;
        // its private engine copies can no longer refer back to old archive choices.
        let references = saved.playbackPreferences.compactMap { preference -> ArchivedSubtitle? in
            if case .local(let reference) = preference.subtitle { return reference }
            return nil
        }
        archive.prune(connectionID: connection.id, keeping: references)
        return PlaybackPreferencesAccess(load: { [weak self] mediaSourceID in
            self?.playbackPreferences(item: item, connection: connection, mediaSourceID: mediaSourceID)
                ?? FilmPlaybackPreferences(identity: .init(connection: connection, itemID: item, mediaSourceID: mediaSourceID))
        }, save: { [weak self] preferences in
            guard let self, preferences.identity.connectionID == connection.id,
                  preferences.identity.serverID == connection.serverID, preferences.identity.userID == connection.userID,
                  preferences.identity.itemID == item else { throw ApplicationPersistenceError.unavailable }
            try self.savePlaybackPreferences(preferences)
        }, archive: { url in
            try await archive.archive(url: url, connectionID: connection.id)
        }, url: { reference in
            guard reference.connectionID == connection.id else { throw SubtitleArchiveError.invalidReference }
            return try archive.url(for: reference)
        }, discard: { reference in
            guard reference.connectionID == connection.id else { return }
            archive.discard(reference)
        })
    }
    @discardableResult
    func saveRecovery(item: String, connection: ServerConnection, ticks: Int64, confirmed: Bool, mediaSourceID: String? = nil) -> Bool {
        var point = RecoveryPoint(serverID: connection.serverID, userID: connection.userID, itemID: item, ticks: max(0,ticks), updatedAt: Date(), confirmed: confirmed)
        if let mediaSourceID {
            point.edition = FilmPlaybackIdentity(connection: connection, itemID: item, mediaSourceID: mediaSourceID)
        }
        var candidate = saved
        candidate.recovery.removeAll { $0.id == point.id }
        candidate.recovery.append(point)
        if candidate.recovery.count > 200 { candidate.recovery = Array(candidate.recovery.suffix(200)) }
        do { try write(candidate); saved = candidate; return true }
        catch {
            // Keep a volatile recovery point for this process, but do not call an unpersisted record safe or confirmed.
            point.confirmed = false
            candidate.recovery.removeAll { $0.id == point.id }; candidate.recovery.append(point)
            saved = candidate
            return false
        }
    }
    func revokeCertificateTrust(_ id: UUID) async {
        guard saved.connections.contains(where: { $0.id == id && $0.certificatePin != nil }),
              !revokingConnections.contains(id) else { return }
        if player?.connection.id == id || saved.selectedID == id { invalidatePlaybackIntent() }
        revokingConnections.insert(id)
        defer { revokingConnections.remove(id) }
        if saved.selectedID == id { invalidateContinuingSnapshot(); invalidateServerBrowse() }
        if userStateWrite?.connection.id == id { userStateTask?.cancel(); await userStateTask?.value }
        if saved.selectedID == id {
            generation = UUID(); detailGeneration = UUID(); playbackGeneration = UUID()
            windowChanges.libraryDiscovery = .idle
            browseTask?.cancel(); continuingLoading = false
        }
        if recoveryPrompt?.connection.id == id { recoveryPrompt = nil }
        if player?.connection.id == id { await player?.stop(); playerWindow?.close() }
        // Re-read after the awaited stop, which can persist the final playback position.
        guard let index = saved.connections.firstIndex(where: { $0.id == id }) else { return }
        var candidate = saved
        candidate.connections[index].certificatePin = nil
        do { try write(candidate) }
        catch {
            displayError(error.localizedDescription)
            if saved.selectedID == id { loading = false; windowChanges.catalogLoad = .idle; detailLoading = false; launchingPlayback = false }
            return
        }
        saved = candidate
        invalidatePosters(id)
        if saved.selectedID == id {
            posterRevision = UUID()
            invalidateWindowPalette()
            browseHistory = BrowseHistory()
            browseLevel = .root
            dismissDetail()
            libraries = []; items = []; continuing = []; clearHomeRecommendations()
            loading = false; windowChanges.catalogLoad = .idle; launchingPlayback = false
            total = 0; catalogComplete = false; catalogFailed = false
            displayError("已撤销此服务器的证书信任。重新登录时将再次验证证书。")
        }
    }
    private enum CertificateRevocationError: LocalizedError {
        case inProgress
        var errorDescription: String? { "正在断开此服务器连接，请稍后重试。" }
    }

    func removeConnection(_ id: UUID) async {
        guard !revokingConnections.contains(id) else { return }
        revokingConnections.insert(id)
        defer { revokingConnections.remove(id) }
        if saved.selectedID == id { invalidateContinuingSnapshot(); invalidateServerBrowse() }
        if userStateWrite?.connection.id == id { userStateTask?.cancel(); await userStateTask?.value }
        if player?.connection.id == id || saved.selectedID == id { invalidatePlaybackIntent() }
        if player?.connection.id == id { await player?.stop(); playerWindow?.close() }
        guard let removed = saved.connections.first(where: { $0.id == id }) else { return }
        var candidate = saved
        candidate.connections.removeAll { $0.id == id }
        if !candidate.connections.contains(where: { $0.serverID == removed.serverID && $0.userID == removed.userID }) {
            candidate.pendingUserStates.removeAll { $0.serverID == removed.serverID && $0.userID == removed.userID }
            candidate.recovery.removeAll { $0.serverID == removed.serverID && $0.userID == removed.userID }
        }
        candidate.playbackPreferences.removeAll { $0.identity.connectionID == id }
        candidate.seriesPlaybackPreferences.removeAll { $0.identity.connectionID == id }
        candidate.librarySortPreferences.removeAll { $0.identity.connectionID == id }
        candidate.browsingLocations.removeAll { $0.connectionID == id }
        let removedSelection = candidate.selectedID == id
        if removedSelection {
            candidate.selectedID = candidate.connections.first?.id
        }
        do {
            let previousCredential = try credentialSnapshot(for: id)
            try credentials.remove(id)
            do { try write(candidate) }
            catch {
                try rollbackCredential(previousCredential, for: id, after: error)
                throw error
            }
        } catch { displayError(error.localizedDescription); return }
        tokens.removeValue(forKey: id); saved = candidate
        invalidatePosters(id)
        subtitleArchive.removeConnection(id)
        guard removedSelection else { return }
        invalidateWindowPalette()
        deniedCatalogScopes.removeAll()
        browseHistory = BrowseHistory()
        browseLevel = .root
        dismissDetail()
        generation = UUID(); detailGeneration = UUID(); playbackGeneration = UUID()
        resolvingBrowsingLocation = true; startupResolutionPending = false
        selectedLibraryID = ""; page = "home"; clearLibraryFilters()
        libraries = []; items = []; continuing = []; detail = nil; total = 0; catalogComplete = false; catalogFailed = false
        resolvingBrowsingLocation = false
        refresh(automatic: true)
    }
    func shutdown() async {
        settledHomeRefresh?.cancel()
        settledHomeRefresh = nil
        pendingHomeCheck = nil
        // The final persist below includes any pending tab change.
        locationSaveTask?.cancel()
        locationSaveTask = nil
        for job in playbackReadbacks.values { job.task.cancel() }
        playbackReadbacks.removeAll()
        invalidateContinuingSnapshot()
        clearHomeContinuing()
        invalidateServerBrowse()
        terminating = true; invalidatePlaybackIntent(); browseTask?.cancel(); generation = UUID()
        // Invalidate before the first await. Even a completed transport callback
        // waiting on MainActor must not reopen detail or publish an exit error.
        detailGeneration = UUID(); seriesGeneration = UUID()
        detailTask?.cancel(); detailTask = nil
        seriesTask?.cancel(); seriesTask = nil
        windowChanges.libraryDiscovery = .idle
        loading = false; windowChanges.catalogLoad = .idle; continuingLoading = false; detailLoading = false; seriesLoading = false
        await userStateTask?.value
        await player?.stop(); flushPlaybackVolume(); try? persist()
        await continuingCache?.flush()
        await diagnostics.finish()
    }
}
