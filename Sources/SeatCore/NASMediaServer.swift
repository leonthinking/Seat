import Foundation

extension MediaServerError {
    var isMissingMediaBrowserRoute: Bool {
        switch self {
        case .httpStatus(404), .httpStatus(405), .httpStatus(501), .webPage: return true
        default: return false
        }
    }
}

extension MediaServerClient {
    static func isHTML(_ data: Data) -> Bool {
        let prefix = String(decoding: data.prefix(128), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
    }

    /// fnOS can ignore a comma-separated IncludeItemTypes, whereas ZSpace can
    /// return children even for a top-level query. Advance by raw server rows,
    /// then publish only distinct, supported library entries.
    func nasCatalog(libraryID: String, maximumItems: Int,
                    onProgress: @escaping @Sendable (LibraryCatalogSnapshot) async -> Void) async throws -> LibraryCatalogSnapshot {
        let types = connection.kind == .fnos ? ["Movie", "Series"] : ["Movie,Series,Video,BoxSet"]
        var requests = types.map { (parent: libraryID, types: $0) }
        var parents = Set(connection.libraryIDs)
        var items: [MediaItem] = []
        var seen: Set<String> = []
        var rawRows = 0
        var index = 0
        while index < requests.count {
            let request = requests[index]
            index += 1
            let completed = items
            let completedIDs = seen
            @Sendable func visible(_ item: MediaItem) -> Bool {
                ["Movie", "Series", "Video"].contains(item.type) && !completedIDs.contains(item.id)
            }
            let page = try await readCatalog(libraryID: request.parent, types: request.types, requestFavorites: false,
                                             maximumItems: maximumItems) { progress in
                // A full page can still reveal another collection to read.
                guard !progress.isComplete else { return }
                let rows = completed + progress.items.filter(visible)
                guard rows.count <= maximumItems else { return }
                await onProgress(LibraryCatalogSnapshot(items: rows,
                    total: max(rows.count, progress.total), isComplete: false))
            }
            // Some ZSpace versions only list a BoxSet even with Recursive=true.
            // Expand each returned collection once and bound duplicated raw work.
            rawRows += page.items.count
            guard rawRows <= 200_000 else { throw LibraryCatalogError.tooLarge }
            for item in page.items {
                if connection.kind == .zspace, item.type == "BoxSet", parents.insert(item.id).inserted {
                    guard requests.count < 10_000 else { throw LibraryCatalogError.tooLarge }
                    requests.append((item.id, request.types))
                }
                if visible(item) {
                    guard items.count < maximumItems else { throw LibraryCatalogError.tooLarge }
                    seen.insert(item.id)
                    items.append(item)
                }
            }
            let snapshot = LibraryCatalogSnapshot(items: items, total: items.count, isComplete: index == requests.count)
            await onProgress(snapshot)
            try Task.checkCancellation()
            if snapshot.isComplete { return snapshot }
        }
        throw LibraryCatalogError.invalidPage
    }

    /// Some compatible servers implement only the user Items endpoint, without
    /// the Shows routes. Never retry a denial as a different request.
    func nasChildren(seriesID: String, seasonID: String?, seasons: Bool) async throws -> [MediaItem] {
        let parent = seasonID ?? seriesID
        let type = seasons ? "Season" : "Episode"
        var rows: [MediaItem] = []
        var seen: Set<String> = []
        var total: Int?
        while true {
            try Task.checkCancellation()
            let query = ["ParentId": parent, "Recursive": seasons ? "false" : "true", "IncludeItemTypes": type,
                         "Fields": "Overview,MediaSources,MediaStreams,ParentId,PrimaryImageAspectRatio",
                         "StartIndex": String(rows.count), "Limit": "100", "EnableTotalRecordCount": "true",
                         "EnableImages": "true", "EnableUserData": "true"]
            let page: SeriesPage = try await decode(path: ["Users", connection.userID, "Items"], query: query)
            if let count = page.totalRecordCount {
                guard count >= 0, count <= 10_000, total == nil || total == count else { throw MediaServerError.invalidResponse }
                total = count
            } else if connection.kind == .zspace {
                if total == nil, page.items.count < 100 { total = rows.count + page.items.count }
            } else { throw MediaServerError.invalidResponse }
            guard page.startIndex == nil || page.startIndex == rows.count,
                  page.items.count <= (total ?? 10_000) - rows.count,
                  !page.items.isEmpty || total == rows.count else { throw MediaServerError.invalidResponse }
            for item in page.items {
                guard Self.validPlaybackIdentifier(item.id), seen.insert(item.id).inserted else { throw MediaServerError.invalidResponse }
                rows.append(item)
                guard item.type == type else { continue }
                if let series = item.seriesID, series != seriesID { throw MediaServerError.invalidResponse }
                if seasons || seasonID != nil, item.parentID != nil, item.parentID != parent { throw MediaServerError.invalidResponse }
                if let seasonID, let actual = item.seasonID, actual != seasonID { throw MediaServerError.invalidResponse }
            }
            if rows.count == total { return rows.filter { $0.type == type } }
        }
    }

    /// These servers expose a static stream for a specific source. A filesystem
    /// Path from the metadata is never passed to a decoder or used as a URL.
    func nasPlaybackPlan(item: MediaItem, mediaSourceID: String?, startTicks: Int64, local: Bool) async throws -> PlaybackPlan {
        var query = ["UserId": connection.userID, "StartTimeTicks": "0", "IsPlayback": "true",
                     "EnableDirectPlay": "true", "EnableDirectStream": "false", "EnableTranscoding": "false"]
        if let mediaSourceID { query["MediaSourceId"] = mediaSourceID }
        let info: PlaybackInfo
        do {
            info = try await decode(path: ["Items", item.id, "PlaybackInfo"], method: "POST", query: query, body: [:])
        } catch let error as MediaServerError where error.isMissingMediaBrowserRoute {
            info = try await fallbackPlaybackInfo(item: item)
        }
        try Task.checkCancellation()
        guard info.errorCode == nil else { throw MediaServerError.directPlayUnavailable }
        let sessionID = info.playSessionID ?? UUID().uuidString
        guard Self.validPlaybackIdentifier(sessionID) else { throw MediaServerError.invalidResponse }
        let candidates = info.mediaSources.filter { Self.isPlaybackCandidate($0) && (mediaSourceID == nil || $0.id == mediaSourceID) }
        guard Set(candidates.map(\.id)).count == candidates.count else { throw MediaServerError.invalidResponse }
        guard let source = candidates.first(where: { candidate in
            guard candidate.supportsDirectPlay != false, Self.localContainerExtension(candidate.container) != nil else { return false }
            var source = candidate
            source.supportsDirectPlay = true
            // Minimal NAS responses sometimes omit streams. Only the bundled
            // decoder can inspect original bytes without a codec declaration.
            if local && (source.mediaStreams ?? []).isEmpty { return true }
            return local ? Self.canPlayLocally(source) : Self.canPlayDirectly(source)
        }) else { throw MediaServerError.directPlayUnavailable }
        let stream = try url(path: ["Videos", item.id, "stream"], query: [
            "Static": "true", "MediaSourceId": source.id, "PlaySessionId": sessionID, "DeviceId": deviceID
        ])
        return PlaybackPlan(itemID: item.id, mediaSourceID: source.id, playSessionID: sessionID, url: stream,
                            method: .directPlay, resumeTicks: max(0, startTicks), runtimeTicks: source.runTimeTicks ?? item.runTimeTicks,
                            externalSubtitles: externalSubtitles(itemID: item.id, source: source))
    }

    private func fallbackPlaybackInfo(item: MediaItem) async throws -> PlaybackInfo {
        let detail = try await self.item(id: item.id)
        guard detail.matchesPlaybackTarget(item) else { throw MediaServerError.invalidResponse }
        return PlaybackInfo(mediaSources: detail.mediaSources, playSessionID: nil, errorCode: nil)
    }
}
