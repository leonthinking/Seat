import CryptoKit
import Foundation

/// The Plex account service discovers servers. From here on, all requests are
/// scoped to a single PMS and use that server's token, never a cloud login URL.
extension MediaServerClient {
    static func authenticatePlex(endpoint: ServerEndpoint, resource: PlexServerResource?, manualToken: String,
                                 deviceID: String, pin: CertificatePin?, session: URLSession?) async throws -> AuthenticatedServer {
        let token = resource?.accessToken ?? manualToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.count <= 8192, token.utf8.allSatisfy({ (33...126).contains($0) }),
              validPlaybackIdentifier(deviceID) else { throw MediaServerError.invalidPlexToken }
        let address = endpoint.baseURL.absoluteString
        guard !(address.removingPercentEncoding ?? address).contains(token),
              resource?.identifier.contains(token) != true, resource?.accountID?.contains(token) != true
        else { throw MediaServerError.invalidPlexToken }
        func safeName(_ candidate: String?) -> String? {
            guard let name = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  !name.contains(token), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return nil }
            return name
        }
        var connection = ServerConnection(kind: .plex, name: "Plex", baseURL: endpoint.baseURL, serverID: "",
                                          userID: "", username: safeName(resource?.accountName) ?? "Plex", certificatePin: pin)
        if let resource {
            guard resource.connections.contains(endpoint.baseURL), validPlaybackIdentifier(resource.identifier)
            else { throw MediaServerError.plexServerMismatch }
            let anonymous = MediaServerClient(connection: connection, token: "", deviceID: deviceID, session: session)
            let identity: PlexContainer = try await anonymous.decode(path: ["identity"])
            guard identity.machineIdentifier == resource.identifier else { throw MediaServerError.plexServerMismatch }
            try Task.checkCancellation()
        }
        let authenticated = MediaServerClient(connection: connection, token: token, deviceID: deviceID, session: session)
        let root = endpoint.baseURL.appendingPathComponent("", isDirectory: true)
        let data = try await authenticated.request(url: root, method: "GET", body: nil)
        guard let server = try? JSONDecoder().decode(PlexContainer.self, from: data),
              let identifier = server.machineIdentifier, validPlaybackIdentifier(identifier), !identifier.contains(token) else { throw MediaServerError.wrongServerKind }
        guard resource == nil || resource?.identifier == identifier else { throw MediaServerError.plexServerMismatch }
        connection.serverID = "plex:" + identifier
        if let accountID = resource?.accountID, validPlaybackIdentifier(accountID) {
            connection.userID = "account:" + accountID
        } else {
            // A manually supplied server token identifies a viewer, not necessarily
            // the owner named in the server root. Never merge different viewers.
            connection.userID = "manual:" + SHA256.hash(data: Data((identifier + "\n" + token).utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        connection.name = safeName(server.friendlyName) ?? safeName(resource?.name) ?? endpoint.baseURL.host ?? "Plex"
        return AuthenticatedServer(connection: connection, token: token)
    }

    func plexLibraries() async throws -> [MediaLibrary] {
        let container: PlexContainer = try await decode(path: ["library", "sections"])
        guard container.directoryCount != nil || container.size == 0,
              container.size == nil || container.size == (container.directoryCount ?? 0) else {
            throw MediaServerError.invalidResponse
        }
        return container.libraries
    }

    private static func plexID(_ value: String) -> Bool {
        guard let id = Int(value), id > 0 else { return false }
        return String(id) == value
    }

    private func plexRows(_ container: PlexContainer, libraryID: String? = nil) throws -> [MediaItem] {
        guard container.size == nil || container.size == container.metadata.count,
              container.size == 0 || !container.metadata.isEmpty else { throw MediaServerError.invalidResponse }
        let allowed = libraryID.map { [$0] } ?? connection.libraryIDs
        func verifyScope(_ id: String?) throws {
            if let id, !allowed.contains(id) { throw MediaServerError.invalidScope }
        }
        try verifyScope(container.librarySectionID)
        return try container.metadata.map { row in
            try verifyScope(row.librarySectionID)
            if let containerID = container.librarySectionID, let rowID = row.librarySectionID, rowID != containerID {
                throw MediaServerError.invalidScope
            }
            return try row.mediaItem()
        }
    }

    func plexItem(id: String) async throws -> MediaItem {
        guard Self.plexID(id) else { throw MediaServerError.invalidResponse }
        let container: PlexContainer = try await decode(path: ["library", "metadata", id])
        let rows = try plexRows(container)
        guard rows.count == 1, let item = rows.first, item.id == id else { throw MediaServerError.invalidResponse }
        return item
    }

    private func plexPage(path: [String], libraryID: String?, offset: Int, count: Int,
                          query: [String: String] = [:]) async throws -> SeriesPage {
        guard offset >= 0, offset <= Int(Int32.max) else { throw LibraryCatalogError.invalidPage }
        var query = query
        query["X-Plex-Container-Start"] = String(offset)
        query["X-Plex-Container-Size"] = String(count)
        let (data, response) = try await responseData(url: url(path: path, query: query), method: "GET", body: nil)
        guard let container = try? JSONDecoder().decode(PlexContainer.self, from: data) else { throw MediaServerError.invalidResponse }
        let items = try plexRows(container, libraryID: libraryID)
        // PMS can return pagination in HTTP headers, in the JSON body, or both.
        // Without either marker the response is unpaged, even at an exact page size.
        func pageValue(_ field: String, body: Int?) throws -> Int? {
            guard let raw = response.value(forHTTPHeaderField: field) else { return body }
            guard let value = Int(raw), value >= 0, body == nil || body == value else { throw LibraryCatalogError.invalidPage }
            return value
        }
        let start = try pageValue("X-Plex-Container-Start", body: container.offset)
        let total = try pageValue("X-Plex-Container-Total-Size", body: container.totalSize)
        guard start == nil || start == offset, total.map({ $0 >= offset + items.count }) ?? true,
              !items.isEmpty || total == nil || total == offset else { throw LibraryCatalogError.invalidPage }
        let inferredEnd = items.isEmpty || (offset == 0 && start == nil) ? offset + items.count : nil
        return SeriesPage(items: items, totalRecordCount: total ?? inferredEnd, startIndex: offset)
    }

    func plexSectionPage(libraryID: String, offset: Int, search: String? = nil) async throws -> SeriesPage {
        guard Self.plexID(libraryID) else { throw MediaServerError.invalidScope }
        var query = ["sort": "titleSort:asc"]
        if let term = search?.trimmingCharacters(in: .whitespacesAndNewlines), !term.isEmpty { query["title"] = term }
        return try await plexPage(path: ["library", "sections", libraryID, "all"], libraryID: libraryID,
                                  offset: offset, count: 60, query: query)
    }

    private func plexList(path: [String], libraryID: String? = nil, limit: Int? = nil,
                          maximumItems: Int) async throws -> [MediaItem] {
        var rows: [MediaItem] = []
        var seen: Set<String> = []
        var expectedTotal: Int?
        while true {
            try Task.checkCancellation()
            let page = try await plexPage(path: path, libraryID: libraryID, offset: rows.count, count: limit ?? 100)
            try Task.checkCancellation()
            if let total = page.totalRecordCount {
                if let expectedTotal, total != expectedTotal { throw LibraryCatalogError.changedDuringLoading }
                guard limit != nil || total <= maximumItems else { throw LibraryCatalogError.tooLarge }
                expectedTotal = total
            }
            guard page.items.count <= maximumItems - rows.count else { throw LibraryCatalogError.tooLarge }
            for row in page.items {
                guard seen.insert(row.id).inserted else { throw LibraryCatalogError.invalidPage }
                rows.append(row)
            }
            if let limit, rows.count >= limit { return Array(rows.prefix(limit)) }
            if rows.count == expectedTotal { return rows }
            guard !page.items.isEmpty else { throw LibraryCatalogError.invalidPage }
        }
    }

    func plexChildren(seriesID: String, seasonID: String?, seasons: Bool) async throws -> [MediaItem] {
        guard Self.plexID(seriesID), seasonID.map(Self.plexID) ?? true else { throw MediaServerError.invalidResponse }
        let route = seasons || seasonID != nil ? "children" : "allLeaves"
        let rows = try await plexList(path: ["library", "metadata", seasonID ?? seriesID, route], maximumItems: 10_000)
        for row in rows {
            guard row.type == (seasons ? "Season" : "Episode"),
                  row.seriesID == nil || row.seriesID == seriesID,
                  seasonID == nil || row.seasonID == seasonID else { throw MediaServerError.invalidResponse }
        }
        return rows
    }

    func plexResume(libraryID: String, limit: Int? = nil, maximumItems: Int = 100_000) async throws -> [MediaItem] {
        guard Self.plexID(libraryID) else { throw MediaServerError.invalidScope }
        let rows = try await plexList(path: ["hubs", "sections", libraryID, "continueWatching", "items"],
                                      libraryID: libraryID, limit: limit, maximumItems: maximumItems)
        // Continue Watching can also include a never-started next episode.
        return rows.filter { $0.isPlayable && $0.userData.playbackPositionTicks > 0 }
    }

    /// Only the specific relative path formats emitted by PMS are allowed.
    /// Rebuild against the configured reverse-proxy prefix with no URL credentials.
    func plexImageURL(source: MediaArtworkSource) throws -> URL {
        let path = source.tag
        guard path.range(of: #"\A/library/metadata/[0-9]+/(thumb|art)(/[0-9]+)?\z"#, options: .regularExpression) != nil
        else { throw MediaServerError.externalStream }
        return try url(path: path.split(separator: "/").map(String.init))
    }

    func plexSubtitleURL(key: String) throws -> URL {
        guard key.range(of: #"\A/library/streams/[0-9]+\z"#, options: .regularExpression) != nil
        else { throw MediaServerError.externalStream }
        return try url(path: key.split(separator: "/").map(String.init))
    }

    func plexPlaybackPlan(item: MediaItem, mediaSourceID: String?, startTicks: Int64, local: Bool) async throws -> PlaybackPlan {
        // Refresh the exact ratingKey before playing. A catalog row may omit streams,
        // refer to a retired edition, or have been superseded by a library scan.
        let current = try await plexItem(id: item.id)
        guard current.isPlayable, current.matchesPlaybackTarget(item) else { throw MediaServerError.invalidResponse }
        let playable: (MediaSource) -> Bool = local ? Self.canPlayLocally : Self.canPlayDirectly
        let candidates = current.mediaSources.filter { Self.isPlaybackCandidate($0) && (mediaSourceID == nil || $0.id == mediaSourceID) }
        guard let source = candidates.first(where: playable), let key = source.directStreamURL else {
            throw MediaServerError.directPlayUnavailable
        }
        guard key.utf8.count < 1024,
              key.range(of: #"\A/library/parts/[0-9]+/[0-9]+/file\.[a-zA-Z0-9]+\z"#, options: .regularExpression) != nil,
              Self.localContainerExtension((key as NSString).pathExtension) != nil else { throw MediaServerError.externalStream }
        let stream = try url(path: key.split(separator: "/").map(String.init))
        return PlaybackPlan(itemID: current.id, mediaSourceID: source.id, playSessionID: UUID().uuidString,
                            url: stream, method: .directPlay, resumeTicks: max(0, startTicks),
                            runtimeTicks: source.runTimeTicks ?? current.runTimeTicks,
                            externalSubtitles: externalSubtitles(itemID: current.id, source: source))
    }

    func plexPlayedURL(id: String, played: Bool) throws -> URL {
        guard Self.plexID(id) else { throw MediaServerError.invalidResponse }
        return try url(path: [":", played ? "scrobble" : "unscrobble"],
                       query: ["identifier": "com.plexapp.plugins.library", "key": id])
    }

    func reportPlex(_ event: PlaybackEvent, plan: PlaybackPlan) async throws {
        guard Self.plexID(plan.itemID) else { throw MediaServerError.invalidResponse }
        let state = event.kind == .stopped ? "stopped" : (event.isPaused ? "paused" : "playing")
        var query = ["key": "/library/metadata/" + plan.itemID, "ratingKey": plan.itemID,
                     "identifier": "com.plexapp.plugins.library", "state": state,
                     "time": String(max(0, event.positionTicks) / 10_000), "X-Plex-Session-Identifier": plan.playSessionID]
        if let runtime = plan.runtimeTicks, runtime > 0 { query["duration"] = String(runtime / 10_000) }
        _ = try await request(url: url(path: [":", "timeline"], query: query), method: "POST", body: nil)
    }
}
