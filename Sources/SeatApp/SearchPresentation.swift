import Foundation
import SeatCore

enum SearchPresentation {
    static let recommendationCount = 24

    // Later libraries may sort into the middle of a favorites list. The
    // previous matches are safe to display during preparation only if every
    // old row survives unchanged and in order within the same access scope.
    static func isExtension(of previous: [MediaItem], in current: [MediaItem]) -> Bool {
        guard current.count > previous.count else { return false }
        var index = previous.startIndex
        for row in current {
            if index == previous.endIndex { return true }
            if previous[index] == row { index += 1 }
        }
        return index == previous.endIndex
    }

    enum Category: String, CaseIterable, Sendable {
        case movies, series, episodes, other

        init(_ item: MediaItem) {
            switch item.type {
            case "Movie": self = .movies
            case "Series": self = .series
            case "Episode": self = .episodes
            default: self = .other
            }
        }

        var title: String {
            switch self {
            case .movies: return "电影"
            case .series: return "电视剧"
            case .episodes: return "分集"
            case .other: return "其他"
            }
        }
    }

    struct Group: Sendable {
        let category: Category
        let items: [MediaItem]
        var title: String { category.title }
    }

    /// One immutable projection per submitted search. Draft keystrokes, focus
    /// changes and detail loading can all redraw the same results.
    final class Batch: Sendable {
        let items: [MediaItem]
        let groups: [Group]
        let pendingID: Request.ID?
        var isPreparing: Bool { pendingID != nil }

        init(_ items: [MediaItem] = [], grouped: Bool = false) {
            self.items = items
            groups = grouped ? SearchPresentation.groups(items) : []
            pendingID = nil
        }

        init(pendingID: Request.ID, showing previous: Batch?) {
            items = previous?.items ?? []
            groups = previous?.groups ?? []
            self.pendingID = pendingID
        }
    }

    struct Request: Sendable {
        enum Scope: Equatable, Sendable {
            case directory(query: String, offset: Int)
            case list(BrowseDestination, query: String, order: LibrarySortOrder?)
            case library(criteria: LibraryQuery, useGrid: Bool)
        }

        struct ID: Equatable, Sendable {
            let revision: UInt
            let scope: Scope
        }

        let id: ID
        let rows: [MediaItem]

        // Returning an existing list or a 24-card sample doesn't need a task.
        // Larger scans, grouping and re-sorts must not block the field editor.
        var needsPreparation: Bool {
            guard rows.count >= 1_024 else { return false }
            switch id.scope {
            case .directory(let query, _): return !query.isEmpty
            case .list(let source, let query, _): return !query.isEmpty || source == .favorites
            case .library(_, let useGrid): return !useGrid
            }
        }

        func evaluate(checkCancellation: () throws -> Void) rethrows -> Batch {
            try checkCancellation()
            switch id.scope {
            case .library(let criteria, let useGrid):
                return Batch(useGrid ? rows : criteria.apply(to: rows))
            case .list(let source, let query, _):
                let items = try query.isEmpty ? rows : SearchPresentation.results(
                    rows, query: query, offset: 0, checkCancellation: checkCancellation)
                try checkCancellation()
                return Batch(items, grouped: source == .favorites)
            case .directory(let query, let offset):
                let items = try SearchPresentation.results(rows, query: query, offset: offset,
                                                           checkCancellation: checkCancellation)
                try checkCancellation()
                return Batch(items, grouped: !query.isEmpty)
            }
        }

        func prepare() async -> Batch? {
            let work = Task.detached(priority: .userInitiated) {
                try? self.evaluate { try Task.checkCancellation() }
            }
            return await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
        }
    }

    static func results(_ items: [MediaItem], query: String, offset: Int) -> [MediaItem] {
        results(items, query: query, offset: offset, checkCancellation: {})
    }

    private static func results(_ items: [MediaItem], query: String, offset: Int,
                                checkCancellation: () throws -> Void) rethrows -> [MediaItem] {
        let terms = LibrarySearchTerms(query)
        if !terms.isEmpty {
            return try items.filter {
                try checkCancellation()
                return terms.matches($0.name) || $0.seriesName.map(terms.matches) == true
            }
        }
        guard !items.isEmpty else { return [] }
        let start = max(0, offset) % items.count
        return (0..<min(items.count, recommendationCount)).map { items[(start + $0) % items.count] }
    }

    static func groups(_ items: [MediaItem]) -> [Group] {
        let byType = Dictionary(grouping: items, by: Category.init)
        return Category.allCases.compactMap { category in
            byType[category].map { Group(category: category, items: $0) }
        }
    }
}
