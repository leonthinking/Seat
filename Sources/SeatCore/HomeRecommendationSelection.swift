import Foundation

/// Recommendations come from a completed, unfiltered library snapshot. The caller
/// owns the source scope and keeps the chosen order until the next catalog load.
public enum HomeRecommendationSelection {
    public static func select(from items: [MediaItem], retainingIDs: [String] = [], limit: Int = 10) -> [MediaItem] {
        var generator = SystemRandomNumberGenerator()
        return select(from: items, retainingIDs: retainingIDs, limit: limit, using: &generator)
    }

    public static func select<R: RandomNumberGenerator>(from items: [MediaItem], retainingIDs: [String] = [], limit: Int = 10,
                                                        using generator: inout R) -> [MediaItem] {
        let count = min(10, max(0, limit))
        guard count > 0 else { return [] }
        func eligible(_ item: MediaItem) -> Bool {
            (item.type == "Movie" || item.type == "Series" || item.type == "Video")
                && !item.landscapeArtworkSources.isEmpty
        }
        // On a warm return the visible lineup is normally still complete.
        // Validate those IDs against the new rows before preparing a pool.
        if retainingIDs.count >= count {
            var missing: Set<String> = []
            var wanted: [String] = []
            for id in retainingIDs where missing.insert(id).inserted {
                wanted.append(id)
                if wanted.count == count { break }
            }
            if wanted.count == count {
                var matches: [String: MediaItem] = [:]
                for item in items where missing.contains(item.id) && eligible(item) {
                    matches[item.id] = item
                    missing.remove(item.id)
                    if missing.isEmpty { return wanted.compactMap { matches[$0] } }
                }
            }
        }
        var seen: Set<String> = []
        let pool = items.filter { eligible($0) && seen.insert($0.id).inserted }
        let byID = Dictionary(uniqueKeysWithValues: pool.map { ($0.id, $0) })
        var retainedIDs: Set<String> = []
        let retained = Array(retainingIDs.compactMap { id -> MediaItem? in
            guard retainedIDs.insert(id).inserted else { return nil }
            return byID[id]
        }.prefix(count))
        guard retained.count < count else { return retained }
        let remaining = pool.filter { !retainedIDs.contains($0.id) }
        return retained + Array(remaining.shuffled(using: &generator).prefix(count - retained.count))
    }
}
