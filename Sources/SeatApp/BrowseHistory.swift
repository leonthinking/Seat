import Foundation
import SeatCore

struct SeriesPresentation: Equatable {
    var showsAll = false
    var returnsToPreview = false
    var batch = 0
    var selectedEpisodeID: String?
}

struct DetailLocation {
    var item: MediaItem
    // nil awaits the first confirmed season. "" is an explicit all-seasons choice.
    let seasonID: String?
    let sequence: EpisodeSequence?
    var sourceEpisode: MediaItem?
    var seriesPresentation = SeriesPresentation()
    // Forward navigation restores the entrance, never an old image.
    var fromHero = false
}

/// Browser history and visible hierarchy are different. Selecting a sidebar
/// destination is a root visit even when the same list was opened from a shelf.
enum BrowseLevel: Equatable {
    case root
    case shelf
    case favorites(SearchPresentation.Category)

    var category: SearchPresentation.Category? {
        if case .favorites(let category) = self { return category }
        return nil
    }
}

/// A visit belongs to the connection and authorized libraries that produced it.
/// Keep the detail path so forward navigation restores the original nested return.
struct BrowseVisit {
    let connection: ServerConnection?
    let page: String
    var level: BrowseLevel = .root
    let libraryID: String
    let libraryQuery: LibraryQuery
    let searchSource: BrowseDestination?
    let searchTerm: String
    let searchDraft: String
    // A new query or batch starts at the top. Only history may restore the
    // previous position, even when another visit submitted the same text.
    struct SearchPosition: Equatable {
        let id = UUID()
        var recommendationOffset = 0
    }
    let searchPosition: SearchPosition
    let detail: DetailLocation?
    let parents: [DetailLocation]
    let detailOriginPage: String
    var detailFromHomeResume = false

    func matches(page: String, libraryID: String, itemID: String?) -> Bool {
        self.page == page && self.libraryID == libraryID && detail?.item.id == itemID
    }
}

struct BrowseHistory {
    static let capacity = 64
    private(set) var back: [BrowseVisit] = []
    private(set) var forward: [BrowseVisit] = []
    // Kept in this session only. A permission change discards these along with
    // the back/forward stack. Restoring an old visit never re-inserts a term.
    private(set) var recentSearches: [String] = []
    // This is a preference for the whole list, not a snapshot of one visit.
    var typeSorts: [BrowseDestination: LibrarySortOrder] = [:]

    mutating func rememberSearch(_ term: String) {
        guard !term.isEmpty, term.count <= 128 else { return }
        recentSearches.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
        recentSearches.insert(term, at: 0)
        if recentSearches.count > 10 { recentSearches.removeLast() }
    }

    mutating func forgetSearch(_ term: String?) {
        if let term { recentSearches.removeAll { $0 == term } }
        else { recentSearches.removeAll() }
    }

    mutating func removeVisits(where predicate: (BrowseVisit) -> Bool) {
        back.removeAll(where: predicate)
        forward.removeAll(where: predicate)
    }

    mutating func depart(_ current: BrowseVisit) {
        back.append(current)
        if back.count > Self.capacity { back.removeFirst() }
        forward.removeAll()
    }

    mutating func stepBack(from current: BrowseVisit) -> BrowseVisit? {
        guard let target = back.popLast() else { return nil }
        forward.append(current)
        return target
    }

    mutating func stepForward(from current: BrowseVisit) -> BrowseVisit? {
        guard let target = forward.popLast() else { return nil }
        back.append(current)
        return target
    }

    /// “查看全部分集” can return through multiple details at once. They become
    /// forward visits in the same order as repeated Back actions.
    mutating func returnFromDetail(_ current: BrowseVisit, to itemID: String?, on page: String) {
        forward.append(current)
        guard let ancestor = back.lastIndex(where: {
            $0.connection == current.connection && $0.matches(page: page, libraryID: current.libraryID, itemID: itemID)
        }) else { return }
        forward.append(contentsOf: back.suffix(from: ancestor + 1).reversed())
        back.removeSubrange(ancestor...)
    }
}
