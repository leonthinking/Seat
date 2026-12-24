import CryptoKit
import Darwin
import Foundation
import SeatCore

extension ContinuingCache {
    /// One ordinary, unfiltered catalog supplies Recent, Movies and Series.
    /// Favorites can contain additional episodes and has its own server query.
    enum BrowseScope: String, CaseIterable, Sendable {
        case home, catalog, favorites

        fileprivate var domain: String { "browse-\(rawValue)" }

        fileprivate func grant(_ ids: [String], for connection: ServerConnection) -> Data? {
            guard let data = try? JSONEncoder().encode(ids) else { return nil }
            return ContinuingCache.checksum(data, domain: domain + "-views", for: connection)
        }
    }

    struct BrowseEntry: Sendable, Equatable {
        let libraryIDs: [String]
        let items: [MediaItem]
        var seriesLibraryIDs: [String: Set<String>] = [:]
        var homeLibraryID: String? = nil
        var homeLibraries: [MediaLibrary] = []
        var recommendations: [MediaItem] = []
        var homeFallback: Bool = false

        fileprivate func isValid(_ scope: BrowseScope, for connection: ServerConnection) -> Bool {
            guard ContinuingCache.validLibraries(libraryIDs, for: connection),
                  ContinuingCache.validItems(items) else { return false }
            if scope == .home {
                guard let homeLibraryID, libraryIDs.contains(homeLibraryID),
                      homeLibraries.map(\.id) == libraryIDs,
                      homeLibraries.allSatisfy({ ContinuingCache.validTitle($0.name) }),
                      seriesLibraryIDs.isEmpty, items.count <= 12, recommendations.count <= 10 else { return false }
                return ContinuingCache.validItems(recommendations)
            }
            guard homeLibraryID == nil, homeLibraries.isEmpty, recommendations.isEmpty, !homeFallback else { return false }
            if scope == .favorites {
                return connection.kind.supportsFavorites && seriesLibraryIDs.isEmpty && items.allSatisfy {
                    $0.userData.isFavoriteKnown && $0.userData.isFavorite
                        && ($0.type == "Movie" || $0.type == "Series" || (!connection.compatibilityMode && $0.isPlayable))
                }
            }
            // Cross-library duplicates must remain ambiguous when grouping seasons.
            guard !seriesLibraryIDs.isEmpty else { return true }
            let rowIDs = Set(items.map(\.id)), permitted = Set(libraryIDs)
            return seriesLibraryIDs.allSatisfy { id, origins in
                rowIDs.contains(id) && !origins.isEmpty && origins.isSubset(of: permitted)
            }
        }
    }

    func loadBrowse(_ scope: BrowseScope, for connection: ServerConnection, maximumBytes: Int? = nil) async -> BrowseEntry? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readBrowse(scope, for: connection, maximumBytes: maximumBytes)) }
        }
    }

    private func readBrowse(_ scope: BrowseScope, for connection: ServerConnection, requiring token: Data? = nil,
                            maximumBytes: Int? = nil) -> BrowseEntry? {
        let file = Self.browseFilename(scope, connection.id)
        guard let payload = readMetadata(file, domain: scope.domain, for: connection,
                                         headerSize: SHA256.Digest.byteCount, maximumBytes: maximumBytes),
              token.map({ payload.data.range(of: $0) != nil }) ?? true,
              let snapshot = try? Self.metadataDecoder(for: connection).decode(BrowseSnapshot.self, from: payload.data),
              scope.grant(snapshot.libraryIDs, for: connection) == payload.header else { return nil }
        let entry = snapshot.entry
        return entry.isValid(scope, for: connection) ? entry : nil
    }

    func saveBrowse(_ entry: BrowseEntry, scope: BrowseScope, for connection: ServerConnection) {
        queue.async { self.writeBrowse(entry, scope: scope, for: connection) }
    }

    private func writeBrowse(_ entry: BrowseEntry, scope: BrowseScope, for connection: ServerConnection,
                             intent: MetadataWrite = .scan) {
        let file = Self.browseFilename(scope, connection.id)
        guard entry.isValid(scope, for: connection), let grant = scope.grant(entry.libraryIDs, for: connection) else {
            if intent == .scan { delete(file) }
            return
        }
        writeMetadata(BrowseSnapshot(entry), to: file, domain: scope.domain, for: connection, header: grant, intent: intent)
    }

    func removeBrowse(_ scope: BrowseScope, connectionID: UUID) {
        queue.async { self.delete(Self.browseFilename(scope, connectionID)) }
    }

    /// A library can share IDs with other libraries. Never reconstruct it from
    /// the deduplicated cross-library catalog or a filtered view of that list.
    struct LibraryEntry: Sendable {
        let libraries: [MediaLibrary]
        let libraryID: String
        let items: [MediaItem]
        var libraryIDs: [String] { libraries.map(\.id) }

        fileprivate func isValid(for connection: ServerConnection) -> Bool {
            let ids = libraryIDs
            return ids.contains(libraryID) && ContinuingCache.validLibraries(ids, for: connection)
                && libraries.allSatisfy { ContinuingCache.validTitle($0.name) }
                && ContinuingCache.validItems(items)
        }
    }

    func loadLibrary(_ libraryID: String, for connection: ServerConnection) async -> LibraryEntry? {
        guard MediaServerClient.validPlaybackIdentifier(libraryID), connection.libraryIDs.contains(libraryID) else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readLibrary(libraryID, for: connection)) }
        }
    }

    private func readLibrary(_ libraryID: String, for connection: ServerConnection, requiring token: Data? = nil) -> LibraryEntry? {
        let file = Self.libraryFilename(libraryID, connection.id)
        guard let payload = readMetadata(file, domain: "library", for: connection, headerSize: SHA256.Digest.byteCount),
              token.map({ payload.data.range(of: $0) != nil }) ?? true,
              let snapshot = try? Self.metadataDecoder(for: connection).decode(LibrarySnapshot.self, from: payload.data),
              snapshot.libraryID == libraryID,
              BrowseScope.catalog.grant(snapshot.libraries.map(\.id), for: connection) == payload.header else { return nil }
        let entry = LibraryEntry(libraries: snapshot.libraries.map(\.value), libraryID: libraryID, items: snapshot.items.map(\.item))
        return entry.isValid(for: connection) ? entry : nil
    }

    func saveLibrary(_ entry: LibraryEntry, for connection: ServerConnection) {
        queue.async { self.writeLibrary(entry, for: connection) }
    }

    private func writeLibrary(_ entry: LibraryEntry, for connection: ServerConnection, intent: MetadataWrite = .scan) {
        let file = Self.libraryFilename(entry.libraryID, connection.id)
        guard entry.isValid(for: connection),
              let grant = BrowseScope.catalog.grant(entry.libraryIDs, for: connection) else {
            if intent == .scan { delete(file) }
            return
        }
        let snapshot = LibrarySnapshot(libraries: entry.libraries.map(StoredLibrary.init),
                                       libraryID: entry.libraryID, items: entry.items.map { Row(item: $0, fields: .browse) })
        writeMetadata(snapshot, to: file, domain: "library", for: connection, header: grant, intent: intent)
        trimLibraries(connection.id, keeping: file)
    }

    func applyToBrowseOnQueue(_ change: MediaCacheChange, for connection: ServerConnection) {
        dispatchPrecondition(condition: .onQueue(queue))
        // An ordinary catalog only edits existing rows. For a single ID in
        // the unescaped ASCII identifier alphabet, skip decoding unrelated
        // catalogs. A match always goes through full decoding and validation.
        let ids = change.changedIDs
        let token: Data?
        if ids.count == 1, let id = ids.first, MediaServerClient.validPlaybackIdentifier(id) {
            token = Data("\"\(id)\"".utf8)
        } else {
            token = nil
        }
        for scope in BrowseScope.allCases {
            guard let original = readBrowse(scope, for: connection, requiring: scope == .catalog ? token : nil),
                  let updated = change.applying(to: original, scope: scope),
                  updated.libraryIDs == original.libraryIDs, updated.homeLibraryID == original.homeLibraryID else { continue }
            writeBrowse(updated, scope: scope, for: connection, intent: .patch)
        }
        for id in Set(connection.libraryIDs) where MediaServerClient.validPlaybackIdentifier(id) {
            guard let original = readLibrary(id, for: connection, requiring: token),
                  let updated = change.applying(to: original),
                  updated.libraryIDs == original.libraryIDs, updated.libraryID == id else { continue }
            writeLibrary(updated, for: connection, intent: .patch)
        }
    }

    func removeLibrary(_ libraryID: String, connectionID: UUID) {
        queue.async { self.delete(Self.libraryFilename(libraryID, connectionID)) }
    }

    func removeLibraries(connectionID: UUID) {
        queue.async { self.removeLibrariesOnQueue(connectionID) }
    }

    func removeLibrariesOnQueue(_ connectionID: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        for file in libraryFiles(connectionID) { delete(file) }
    }

    /// Check even the pages that haven't been visited in this process.
    /// Read only the version and the ordered Views fingerprint, never the rows.
    func pruneBrowse(except libraryIDs: [String], for connection: ServerConnection) {
        queue.async {
            for scope in BrowseScope.allCases {
                let file = Self.browseFilename(scope, connection.id)
                guard let grant = scope.grant(libraryIDs, for: connection),
                      self.metadataStartsWith(file, header: grant) else {
                    self.delete(file)
                    continue
                }
            }
            // Library files share the catalog's ordered Views grant. Check the
            // header of even unopened libraries before they can be reused.
            let grant = BrowseScope.catalog.grant(libraryIDs, for: connection)
            for file in self.libraryFiles(connection.id) {
                if let grant, self.metadataStartsWith(file, header: grant) { continue }
                self.delete(file)
            }
        }
    }

    static func browseFilename(_ scope: BrowseScope, _ id: UUID) -> String {
        "\(id.uuidString.lowercased())-\(scope.domain).cache"
    }

    static func libraryFilename(_ libraryID: String, _ id: UUID) -> String {
        let digest = SHA256.hash(data: Data(libraryID.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(id.uuidString.lowercased())-library-\(digest).cache"
    }

    private func libraryFiles(_ connectionID: UUID) -> [String] {
        guard let fd = openDirectory(create: false) else { return [] }
        defer { Darwin.close(fd) }
        let prefix = connectionID.uuidString.lowercased() + "-library-", suffix = ".cache"
        let folder = directory.appendingPathComponent("ContinuingCache", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { name in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
            let digest = name.dropFirst(prefix.count).dropLast(suffix.count)
            return digest.utf8.count == 2 * SHA256.Digest.byteCount && digest.allSatisfy(\.isHexDigit)
        }
    }

    // Limit the combined footprint per profile as well as each file. Re-read
    // the directory so a second cache instance cannot stale an in-memory index.
    private func trimLibraries(_ connectionID: UUID, keeping newest: String) {
        guard let fd = openDirectory(create: false) else { return }
        defer { Darwin.close(fd) }
        let files = libraryFiles(connectionID).compactMap { name -> (name: String, bytes: Int64, modified: Double)? in
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
            return (name, info.st_size, name == newest ? .infinity : modified)
        }
        var remaining: Int64 = 128 * 1024 * 1024
        for (index, file) in files.sorted(by: { $0.modified > $1.modified }).enumerated() {
            if index < 64, file.bytes <= remaining {
                remaining -= file.bytes
            } else {
                delete(file.name)
            }
        }
    }

    private struct StoredLibrary: Codable {
        let id: String
        let name: String
        let collectionType: String?

        init(_ library: MediaLibrary) {
            id = library.id
            name = library.name
            collectionType = library.collectionType.flatMap { MediaServerClient.validPlaybackIdentifier($0) ? $0 : nil }
        }

        var value: MediaLibrary { MediaLibrary(id: id, name: name, collectionType: collectionType) }
    }

    private struct LibrarySnapshot: Codable {
        let libraries: [StoredLibrary]
        let libraryID: String
        let items: [Row]
    }

    private struct BrowseSnapshot: Codable {
        let libraryIDs: [String]
        let items: [Row]
        let seriesLibraryIDs: [String: Set<String>]
        let homeLibraryID: String?
        let homeLibraries: [StoredLibrary]
        let recommendations: [Row]
        let homeFallback: Bool

        init(_ entry: BrowseEntry) {
            libraryIDs = entry.libraryIDs
            items = entry.items.map { Row(item: $0, fields: .browse) }
            seriesLibraryIDs = entry.seriesLibraryIDs
            homeLibraryID = entry.homeLibraryID
            homeLibraries = entry.homeLibraries.map(StoredLibrary.init)
            recommendations = entry.recommendations.map { Row(item: $0, fields: .recommendation) }
            homeFallback = entry.homeFallback
        }

        var entry: BrowseEntry {
            BrowseEntry(libraryIDs: libraryIDs, items: items.map(\.item), seriesLibraryIDs: seriesLibraryIDs,
                        homeLibraryID: homeLibraryID, homeLibraries: homeLibraries.map(\.value),
                        recommendations: recommendations.map(\.item), homeFallback: homeFallback)
        }
    }
}
