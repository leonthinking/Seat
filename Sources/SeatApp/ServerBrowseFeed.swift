import Foundation
import SeatCore

/// These collections belong to the selected server's permitted libraries, not
/// the single library whose catalog backs Home and the library browser.
enum ServerBrowseFeed {
    static let maximumItems = 100_000

    // These routes issue the same ordinary catalog requests and differ only
    // in their local projection. Favorites has its own server-side filter.
    static func browseScope(for page: String) -> ContinuingCache.BrowseScope? {
        switch page {
        case "favorites": return .favorites
        case "movies", "series", "recent", "other": return .catalog
        default: return nil
        }
    }

    /// Memoize each visited list against the exact catalog that produced it.
    /// Navigation can detach the displayed list without losing the user's
    /// ordering. Replacing the snapshot retires all derived data together.
    @MainActor final class Catalog {
        let entry: ContinuingCache.BrowseEntry
        lazy var favoriteGroups = SearchPresentation.groups(entry.items)
        lazy var recent = ServerBrowseFeed.recent(entry.items)
        lazy var missingDates = ServerBrowseFeed.missingDateCount(entry.items)
        private var typed: [BrowseDestination: (order: LibrarySortOrder, rows: [MediaItem])] = [:]
        private var grid: SeriesPosterGrid?

        init(_ entry: ContinuingCache.BrowseEntry) { self.entry = entry }

        func rows(_ type: BrowseDestination, order: LibrarySortOrder) -> [MediaItem] {
            if let list = typed[type], list.order == order { return list.rows }
            let sorted = LibraryQuery(sort: order).apply(to: entry.items.filter { item in
                if type == .movies { return item.type == "Movie" }
                if type == .series { return item.type == "Series" }
                return item.type != "Movie" && item.type != "Series" && item.isPlayable
            })
            typed[type] = (order, sorted)
            if type == .series { grid = nil }
            return sorted
        }

        func posters(order: LibrarySortOrder) -> SeriesPosterGrid {
            let series = rows(.series, order: order)
            if let grid { return grid }
            let result = SeriesPosterGrid(items: series, libraryIDs: entry.seriesLibraryIDs)
            grid = result
            return result
        }
    }

    /// Age never changes membership. Revalidate on every visit and retire on scope changes.
    struct ContinuingSnapshot {
        let connection: ServerConnection
        let libraryIDs: [String]
        let items: [MediaItem]

        func rows(for connection: ServerConnection, libraryIDs: [String]) -> [MediaItem]? {
            guard self.connection == connection, self.libraryIDs == libraryIDs else { return nil }
            return items
        }
    }

    static func canRetainSnapshot(after error: Error) -> Bool {
        if error as? LibraryCatalogError == .changedDuringLoading { return true }
        switch error as? MediaServerError {
        case .network, .httpStatus(408), .httpStatus(429), .httpStatus(500...599): return true
        default: return false
        }
    }

    static func isPage(_ page: String) -> Bool { BrowseDestination(rawValue: page)?.isServerBrowse == true }

    static func merging(_ completed: [MediaItem], _ next: [MediaItem]) -> [MediaItem] {
        var seen: Set<String> = []
        return (completed + next).filter { seen.insert($0.id).inserted }
    }

    static func recent(_ items: [MediaItem]) -> [MediaItem] {
        HomeLibraryContent.recentlyAdded(from: items, limit: items.count)
    }

    static func missingDateCount(_ items: [MediaItem]) -> Int {
        items.filter { ($0.isPlayable || $0.type == "Series") && $0.dateCreated == nil }.count
    }

    static func compatibilityContinuing(_ items: [MediaItem]) -> [MediaItem] {
        items.filter {
            ($0.isPlayable || $0.type == "Series") && $0.userData.playbackPositionKnown
                && $0.userData.playedKnown && $0.userData.resumePositionTicks > 0
        }
    }
}
