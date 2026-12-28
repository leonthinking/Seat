import SwiftUI

/// An explicit user request, never a consequence of catalog progress. The
/// artwork scope already carries connection, account, library and revocation
/// identity, so a delayed focus request cannot cross those boundaries.
struct LibrarySearchRequest: Equatable, Identifiable {
    let id: UUID
    let scope: HomeArtworkScope
    let page: String
    let source: BrowseDestination?
    let feedID: UUID?

    @MainActor func stillApplies(to model: ApplicationModel) -> Bool {
        guard model.page == page, model.searchSource == source, model.searchFeedID == feedID,
              let current = HomeArtworkScope(model: model, requiresLibrary: false) else { return false }
        if scope == current { return true }
        // An independently discovered home selection doesn't change an
        // already verified aggregate. A replacement selection still does.
        return scope.libraryID.isEmpty && feedID != nil && scope.sharesArtworkAccess(with: current)
            && model.hasSearchableServerFeed && model.hasSearchableLibrary
            && model.serverBrowseLibraryIDs.contains(current.libraryID)
    }
}

@MainActor
final class SeatNavigation: ObservableObject {
    @Published private(set) var searchRequest: LibrarySearchRequest?

    func canSearch(model: ApplicationModel) -> Bool {
        guard model.hasSearchableLibrary || model.hasSearchableServerFeed else { return false }
        return !model.showLogin && model.recoveryPrompt == nil && !model.launchingPlayback
    }

    /// All search entrances share this action. Searching does not refresh the
    /// catalog, clear filters, or change the selected server/library.
    @discardableResult
    func requestSearch(model: ApplicationModel) -> Bool {
        guard canSearch(model: model), let scope = HomeArtworkScope(model: model, requiresLibrary: false) else {
            invalidate()
            return false
        }
        let origin = BrowseDestination(rawValue: model.page)
        if origin?.isSearch != true {
            let initialTerm = origin == .library ? model.query : ""
            let target: BrowseDestination = origin?.isSearchableList == true ? .searchList : .searchLibrary
            model.navigate(to: target.rawValue)
            guard model.page == target.rawValue else { invalidate(); return false }
            if model.searchTerm != initialTerm || model.searchDraft != initialTerm {
                model.searchTerm = initialTerm
            }
        } else if model.detail != nil {
            model.navigate(to: model.page)
        }
        searchRequest = LibrarySearchRequest(id: UUID(), scope: scope, page: model.page,
                                             source: model.searchSource, feedID: model.searchFeedID)
        return true
    }

    /// Call only once the visible search field has mounted. A caller that
    /// schedules this asynchronously can pass its captured ID; an older task
    /// must not consume a newer explicit request.
    func consumeSearchRequest(model: ApplicationModel, requestID: UUID? = nil) -> Bool {
        guard let request = searchRequest,
              requestID == nil || requestID == request.id else { return false }
        searchRequest = nil
        return canSearch(model: model) && BrowseDestination(rawValue: model.page)?.isSearch == true && model.detail == nil
            && request.stillApplies(to: model)
    }

    func invalidateIfObsolete(model: ApplicationModel) {
        if let request = searchRequest, !request.stillApplies(to: model) { invalidate() }
    }

    /// Explicit navigation away should discard pending focus immediately,
    /// including a rapid away-and-back before the next SwiftUI update.
    func invalidate() {
        if searchRequest != nil { searchRequest = nil }
    }
}

/// A main-window scene supplies these actions. Settings, login and playback
/// must not navigate an unrelated background browser through global shortcuts.
struct SeatNavigationActions {
    let canRefresh: Bool
    let canSearch: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let canToggleSidebar: Bool
    let sidebarVisible: Bool
    let target: Target

    // SwiftUI propagates the focused value to the scene's menu bar. Only a
    // new window or a change of availability needs to invalidate that value.
    @MainActor
    final class Target {
        var refresh: () -> Void = {}
        var search: () -> Void = {}
        var goBack: () -> Void = {}
        var goForward: () -> Void = {}
        var toggleSidebar: () -> Void = {}
    }
}

private struct SeatNavigationActionsKey: FocusedValueKey {
    typealias Value = SeatNavigationActions
}

extension FocusedValues {
    var seatNavigationActions: SeatNavigationActions? {
        get { self[SeatNavigationActionsKey.self] }
        set { self[SeatNavigationActionsKey.self] = newValue }
    }
}

@MainActor
struct SeatNavigationCommands: Commands {
    @FocusedValue(\.seatNavigationActions) private var actions

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("刷新媒体库") { actions?.target.refresh() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(actions?.canRefresh != true)
        }
        CommandMenu("导航") {
            Button("在当前列表或片库中查找") { actions?.target.search() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(actions?.canSearch != true)
            Button("返回") { actions?.target.goBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(actions?.canGoBack != true)
            Button("前进") { actions?.target.goForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(actions?.canGoForward != true)
            Divider()
            Button(actions?.sidebarVisible == false ? "显示侧栏" : "隐藏侧栏") { actions?.target.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(actions?.canToggleSidebar != true)
        }
    }
}
