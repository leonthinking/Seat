import SeatCore

/// A verified server readback, never a requested value or a player clock tick.
/// Apply the same change to live rows and to each on-disk projection. The
/// projection owns its metadata, artwork and playback-version information.
struct MediaCacheChange: Sendable {
    enum Kind: Sendable { case favorite, played, progress }
    let item: MediaItem
    let kind: Kind
    // A nonempty set proves the item was seen in this set of libraries. An
    // aggregate can only insert it if it includes the entire proven scope.
    var libraryIDs: Set<String> = []
    var related: [String: MediaItem] = [:]
    // The next episode may have stopped and been confirmed before this
    // request returned. Preserve that order independently of network timing.
    var newerPlaybackIDs: Set<String> = []
    var changedIDs: Set<String> { Set(related.keys).union([item.id]) }

    func matches(_ row: MediaItem) -> Bool {
        guard let update = row.id == item.id ? item : related[row.id] else { return false }
        return update.matchesPlaybackTarget(row)
    }

    func updated(_ row: MediaItem) -> MediaItem? {
        guard matches(row), let data = row.id == item.id ? item.userData : related[row.id]?.userData else { return nil }
        let old = row.userData
        var result = row
        switch kind {
        case .favorite:
            guard data.isFavoriteKnown else { return nil }
            result.userData = MediaUserData(playbackPositionTicks: old.playbackPositionTicks, played: old.played,
                isFavorite: data.isFavorite, playedKnown: old.playedKnown, playbackPositionKnown: old.playbackPositionKnown)
            result.userData.permitsRewatchProgress = old.permitsRewatchProgress
        case .played, .progress:
            guard data.playedKnown, data.playbackPositionKnown, data.playbackPositionTicks >= 0 else { return nil }
            result.userData = MediaUserData(playbackPositionTicks: data.playbackPositionTicks, played: data.played,
                isFavorite: old.isFavorite, isFavoriteKnown: old.isFavoriteKnown)
            result.userData.permitsRewatchProgress = data.permitsRewatchProgress
        }
        return result.userData == old ? nil : result
    }

    /// A nil result leaves the original array, derived sort caches and file untouched.
    func applying(to rows: [MediaItem]) -> [MediaItem]? {
        var result = rows
        var changed = false
        for index in rows.indices {
            if let replacement = updated(rows[index]) {
                result[index] = replacement
                changed = true
            }
        }
        return changed ? result : nil
    }

    private func canInsert(in allowed: [String], rows: [MediaItem]) -> Bool {
        !libraryIDs.isEmpty && libraryIDs.isSubset(of: allowed) && ContinuingCache.validItems([item])
            && rows.count < ServerBrowseFeed.maximumItems && !rows.contains { $0.id == item.id }
    }

    func applying(to entry: ContinuingCache.LibraryEntry) -> ContinuingCache.LibraryEntry? {
        guard let rows = applying(to: entry.items) else { return nil }
        return .init(libraries: entry.libraries, libraryID: entry.libraryID, items: rows)
    }

    func applying(to entry: ContinuingCache.BrowseEntry,
                  scope: ContinuingCache.BrowseScope) -> ContinuingCache.BrowseEntry? {
        var rows = applying(to: entry.items)
        if scope == .favorites, kind == .favorite, item.userData.isFavoriteKnown {
            if item.userData.isFavorite {
                if canInsert(in: entry.libraryIDs, rows: entry.items) {
                    rows = LibraryQuery(favoritesOnly: true).apply(to: entry.items + [item])
                }
            } else if entry.items.contains(where: matches) {
                rows = entry.items.filter { !matches($0) }
            }
        }
        let banner = applying(to: entry.recommendations)
        guard rows != nil || banner != nil else { return nil }
        return .init(libraryIDs: entry.libraryIDs, items: rows ?? entry.items,
                     seriesLibraryIDs: entry.seriesLibraryIDs, homeLibraryID: entry.homeLibraryID,
                     homeLibraries: entry.homeLibraries, recommendations: banner ?? entry.recommendations,
                     homeFallback: entry.homeFallback)
    }

    func applying(to entry: ContinuingCache.Entry, scope: ContinuingCache.Scope) -> ContinuingCache.Entry? {
        let updatedRows = applying(to: entry.items)
        var rows = updatedRows ?? entry.items
        var reordered = false
        if kind != .favorite {
            rows.removeAll { row in
                guard matches(row) else { return false }
                let state = row.userData
                return (state.playedKnown && state.played && state.resumePositionTicks == 0)
                    || (state.playbackPositionKnown && state.playbackPositionTicks == 0)
            }
            if kind == .progress, item.userData.playedKnown,
               item.userData.playbackPositionKnown, item.userData.resumePositionTicks > 0 {
                let ids = scope == .home ? (entry.homeLibraryID.map { [$0] } ?? entry.libraryIDs) : entry.libraryIDs
                let lastNewer = newerPlaybackIDs.isEmpty ? nil : rows.lastIndex { newerPlaybackIDs.contains($0.id) }
                let position = lastNewer.map { $0 + 1 } ?? 0
                if let index = rows.firstIndex(where: matches) {
                    let destination = index < position ? position - 1 : position
                    if index != destination {
                        let recent = rows.remove(at: index)
                        rows.insert(recent, at: destination)
                        reordered = true
                    }
                } else if item.isPlayable, canInsert(in: ids, rows: rows) {
                    rows.insert(item, at: position)
                }
            }
        }
        guard updatedRows != nil || rows.count != entry.items.count || reordered else { return nil }
        return .init(libraryIDs: entry.libraryIDs, homeLibraryID: entry.homeLibraryID, items: rows)
    }
}
