import CryptoKit
import Darwin
import Foundation
import SeatCore

/// The caller publishes only completed scans. Keep the short home rail and the
/// full list independent even when both happen to have the same first rows.
final class ContinuingCache: Sendable {
    enum Scope: String, Sendable { case all, home }

    struct Entry: Sendable {
        let libraryIDs: [String]
        let homeLibraryID: String?
        let items: [MediaItem]

        fileprivate func isValid(_ scope: Scope, for connection: ServerConnection) -> Bool {
            // Views order can differ from the saved selection. Bind both, while
            // permitting selected libraries which Views no longer returns.
            guard ContinuingCache.validLibraries(libraryIDs, for: connection) else { return false }
            if scope == .home && connection.usesCatalogResume {
                guard let homeLibraryID, libraryIDs.contains(homeLibraryID) else { return false }
            } else if homeLibraryID != nil { return false }

            return ContinuingCache.validItems(items)
        }
    }

    static func validLibraries(_ ids: [String], for connection: ServerConnection) -> Bool {
        let permitted = Set(ids)
        return !ids.isEmpty && permitted.count == ids.count
            && ids.allSatisfy(MediaServerClient.validPlaybackIdentifier)
            && permitted.isSubset(of: Set(connection.libraryIDs))
    }

    static func validItems(_ items: [MediaItem]) -> Bool {
        guard items.count <= ServerBrowseFeed.maximumItems else { return false }
        var seen = Set<String>()
        return items.allSatisfy {
            MediaServerClient.validPlaybackIdentifier($0.id) && seen.insert($0.id).inserted
                && MediaServerClient.validPlaybackIdentifier($0.type)
                && validTitle($0.name) && ($0.seriesName.map(validTitle) ?? true)
        }
    }

    static func validTitle(_ title: String) -> Bool {
        // Most names contain none of the delimiters. Avoid locale-aware
        // substring searches per title and per genre across a whole catalog.
        guard title.utf8.count <= 4096, !title.hasPrefix("/"), !title.contains("\\") else { return false }
        if title.contains(":"), title.contains("://") || title.localizedCaseInsensitiveContains("authorization:") { return false }
        if title.contains("="), title.localizedCaseInsensitiveContains("api_key=") || title.localizedCaseInsensitiveContains("token=") {
            return false
        }
        return true
    }

    // Reopening the same profile during a read-modify-write must not let a
    // second instance remove a record between its read and its replacement.
    // Only queue lookup takes a lock. Different directories run independently.
    private final class MetadataQueues: @unchecked Sendable {
        private let lock = NSLock()
        private let queues = NSMapTable<NSString, DispatchQueue>.strongToWeakObjects()

        func queue(for directory: URL) -> DispatchQueue {
            let key = directory.standardizedFileURL.path as NSString
            lock.lock()
            defer { lock.unlock() }
            if let existing = queues.object(forKey: key) { return existing }
            let created = DispatchQueue(label: "Seat.ContinuingCache", qos: .utility)
            queues.setObject(created, forKey: key)
            return created
        }
    }

    private static let metadataQueues = MetadataQueues()
    let directory: URL
    let queue: DispatchQueue
    let artworkStore = ArtworkStore()
    private static let maximumBytes = 64 * 1024 * 1024
    private static let version: UInt8 = 1

    init(directory: URL) {
        self.directory = directory
        queue = Self.metadataQueues.queue(for: directory)
    }

    func load(_ scope: Scope, for connection: ServerConnection) async -> Entry? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readEntry(scope, for: connection)) }
        }
    }

    private func readEntry(_ scope: Scope, for connection: ServerConnection) -> Entry? {
        let file = Self.filename(scope, connection.id)
        guard let payload = readMetadata(file, domain: scope.rawValue, for: connection),
              let snapshot = try? Self.metadataDecoder(for: connection).decode(Snapshot.self, from: payload.data) else { return nil }
        let entry = Entry(libraryIDs: snapshot.libraryIDs, homeLibraryID: snapshot.homeLibraryID,
                          items: snapshot.items.map(\.item))
        return entry.isValid(scope, for: connection) ? entry : nil
    }

    func save(_ entry: Entry, scope: Scope, for connection: ServerConnection) {
        queue.async { self.writeEntry(entry, scope: scope, for: connection) }
    }

    // A rejected scan invalidates the previous (possibly wider) scope.
    // A rejected patch must leave the already validated snapshot intact.
    enum MetadataWrite { case scan, patch }

    private func writeEntry(_ entry: Entry, scope: Scope, for connection: ServerConnection, intent: MetadataWrite = .scan) {
        let file = Self.filename(scope, connection.id)
        guard entry.isValid(scope, for: connection) else {
            if intent == .scan { delete(file) }
            return
        }
        writeMetadata(Snapshot(entry), to: file, domain: scope.rawValue, for: connection, intent: intent)
    }

    /// One queue turn covers the read, transformation and atomic replacement
    /// of every affected file. Never enqueue a delayed save after revocation.
    func apply(_ change: MediaCacheChange, for connection: ServerConnection) {
        queue.async {
            for scope in [Scope.home, .all] {
                guard let original = self.readEntry(scope, for: connection),
                      let updated = change.applying(to: original, scope: scope),
                      updated.libraryIDs == original.libraryIDs, updated.homeLibraryID == original.homeLibraryID else { continue }
                self.writeEntry(updated, scope: scope, for: connection, intent: .patch)
            }
            self.applyToBrowseOnQueue(change, for: connection)
        }
    }

    func remove(connectionID: UUID) {
        queue.async {
            self.delete(Self.filename(.all, connectionID))
            self.delete(Self.filename(.home, connectionID))
            for scope in BrowseScope.allCases { self.delete(Self.browseFilename(scope, connectionID)) }
            self.removeLibrariesOnQueue(connectionID)
        }
        removeAllArtwork(connectionID: connectionID)
    }

    func remove(_ scope: Scope, connectionID: UUID) {
        queue.async { self.delete(Self.filename(scope, connectionID)) }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
        await withCheckedContinuation { continuation in
            artworkStore.queue.async { continuation.resume() }
        }
    }

    private static func filename(_ scope: Scope, _ id: UUID) -> String {
        "\(id.uuidString.lowercased())-\(scope.rawValue).cache"
    }

    // Only the digest leaves memory. Bind the exact payload bytes to the
    // connection (including account, certificate and selection order) and scope.
    static func fingerprint(_ connection: ServerConnection) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let identity = try? encoder.encode(connection) else { return nil }
        return Data(SHA256.hash(data: identity))
    }

    static func checksum(_ data: Data, domain: String, for connection: ServerConnection, header: Data = Data()) -> Data? {
        guard let identity = fingerprint(connection) else { return nil }
        var hash = SHA256()
        hash.update(data: Data(domain.utf8))
        hash.update(data: identity)
        hash.update(data: header)
        hash.update(data: data)
        return Data(hash.finalize())
    }

    // The verified profile determines playback semantics. A cache row cannot
    // opt an Emby-compatible connection into Plex rewatch behavior.
    private static let plexProfile = CodingUserInfoKey(rawValue: "Seat.PlexProfile")!

    static func metadataDecoder(for connection: ServerConnection) -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[plexProfile] = connection.kind == .plex
        return decoder
    }

    // The original continuing records have no extra header. Browse records
    // add a fixed-size grant fingerprint so revocation can skip the full JSON.
    func writeMetadata(_ snapshot: some Encodable, to file: String, domain: String, for connection: ServerConnection,
                       header: Data = Data(), intent: MetadataWrite) {
        let encoder = JSONEncoder()
        encoder.userInfo[Self.plexProfile] = connection.kind == .plex
        guard let data = try? encoder.encode(snapshot),
              data.count + 1 + header.count + SHA256.Digest.byteCount <= Self.maximumBytes,
              let digest = Self.checksum(data, domain: domain, for: connection, header: header) else {
            if intent == .scan { delete(file) }
            return
        }
        write(Data([Self.version]) + header + digest + data, to: file)
    }

    func readMetadata(_ file: String, domain: String, for connection: ServerConnection,
                      headerSize: Int = 0, maximumBytes: Int? = nil) -> (header: Data, data: Data)? {
        let prefix = 1 + headerSize + SHA256.Digest.byteCount
        let limit = min(maximumBytes ?? Self.maximumBytes, Self.maximumBytes)
        guard let record = read(file, maximumBytes: limit), record.first == Self.version,
              record.count > prefix else { return nil }
        let header = record.dropFirst().prefix(headerSize)
        let data = record.dropFirst(prefix)
        guard let digest = Self.checksum(data, domain: domain, for: connection, header: header),
              digest == record.dropFirst(1 + headerSize).prefix(SHA256.Digest.byteCount) else { return nil }
        return (header, data)
    }

    private struct Snapshot: Codable {
        let libraryIDs: [String]
        let homeLibraryID: String?
        let items: [Row]

        init(_ entry: Entry) {
            libraryIDs = entry.libraryIDs
            homeLibraryID = entry.homeLibraryID
            items = entry.items.map { Row(item: $0) }
        }
    }

    /// Use the existing MediaItem decoder's keys, but never persist a response,
    /// media sources, streams, paths or credits. A short synopsis is only
    /// needed on the handful of titles in the featured carousel.
    struct Row: Codable {
        enum Fields { case continuing, browse, recommendation }
        let item: MediaItem
        private let fields: Fields

        private enum Key: String, CodingKey {
            case requiresVersionChoice, plexThumb, plexArt, plexParentArt
            case additionDate, releaseDate, Overview, CommunityRating, SortName, Genres, OfficialRating
            case Id, Name, itemType = "Type", ProductionYear, RunTimeTicks, UserData, SeriesName, SeriesId, SeasonId, ParentId
            case IndexNumber, IndexNumberEnd, ParentIndexNumber, ImageTags, PrimaryImageAspectRatio, BackdropImageTags
            case ParentBackdropItemId, ParentBackdropImageTags, ParentThumbItemId, ParentThumbImageTag, SeriesThumbImageTag
        }
        private enum UserKey: String, CodingKey { case Played, IsFavorite, PlaybackPositionTicks }

        init(item: MediaItem, fields: Fields = .continuing) { self.item = item; self.fields = fields }

        init(from decoder: Decoder) throws {
            var row = try MediaItem(from: decoder)
            let values = try decoder.container(keyedBy: Key.self)
            row.mediaSources = []
            row.requiresVersionReadback = try values.decodeIfPresent(Bool.self, forKey: .requiresVersionChoice) ?? false
            row.dateCreated = try values.decodeIfPresent(Date.self, forKey: .additionDate)
            row.premiereDate = try values.decodeIfPresent(Date.self, forKey: .releaseDate)
            if decoder.userInfo[ContinuingCache.plexProfile] as? Bool == true {
                row.userData.permitsRewatchProgress = true
                func path(_ key: Key, _ owner: String?, _ type: String) throws -> String? {
                    guard let version = try values.decodeIfPresent(String.self, forKey: key),
                          let owner, !owner.isEmpty, owner.utf8.allSatisfy(Self.isDigit),
                          version.utf8.allSatisfy(Self.isDigit) else { return nil }
                    let path = "/library/metadata/\(owner)/\(type)" + (version.isEmpty ? "" : "/" + version)
                    return path.utf8.count <= 4096 ? path : nil
                }
                row.imageTags["Primary"] = try path(.plexThumb, row.id, "thumb")
                if row.type == "Episode" { row.imageTags["Thumb"] = row.imageTags["Primary"] }
                if let art = try path(.plexArt, row.id, "art") { row.backdropImageTags = [art] }
                if let art = try path(.plexParentArt, row.parentBackdropItemID, "art") { row.parentBackdropImageTags = [art] }
            }
            item = row
            fields = .continuing
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: Key.self)
            if item.requiresExplicitPlaybackVersion {
                try values.encode(true, forKey: .requiresVersionChoice)
            }
            try values.encode(item.id, forKey: .Id)
            try values.encode(item.name, forKey: .Name)
            try values.encode(item.type, forKey: .itemType)
            try values.encodeIfPresent(item.productionYear, forKey: .ProductionYear)
            try values.encodeIfPresent(item.runTimeTicks, forKey: .RunTimeTicks)
            try values.encodeIfPresent(item.seriesName, forKey: .SeriesName)
            try values.encodeIfPresent(identifier(item.seriesID), forKey: .SeriesId)
            try values.encodeIfPresent(identifier(item.seasonID), forKey: .SeasonId)
            try values.encodeIfPresent(identifier(item.parentID), forKey: .ParentId)
            try values.encodeIfPresent(item.indexNumber, forKey: .IndexNumber)
            try values.encodeIfPresent(item.indexNumberEnd, forKey: .IndexNumberEnd)
            try values.encodeIfPresent(item.parentIndexNumber, forKey: .ParentIndexNumber)

            var user = values.nestedContainer(keyedBy: UserKey.self, forKey: .UserData)
            let state = item.userData
            if state.playedKnown { try user.encode(state.played, forKey: .Played) }
            if state.isFavoriteKnown { try user.encode(state.isFavorite, forKey: .IsFavorite) }
            if state.playbackPositionKnown { try user.encode(state.playbackPositionTicks, forKey: .PlaybackPositionTicks) }

            // PMS uses relative paths as tags. Keep only numeric revisions:
            // an empty revision means that the server omitted the timestamp.
            if encoder.userInfo[ContinuingCache.plexProfile] as? Bool == true {
                func encodeVersion(_ tag: String?, _ owner: String?, _ type: String, _ key: Key) throws {
                    guard let tag, tag.utf8.count <= 4096, let owner, !owner.isEmpty,
                          owner.utf8.allSatisfy(Self.isDigit) else { return }
                    let prefix = "/library/metadata/\(owner)/\(type)"
                    if tag == prefix { try values.encode("", forKey: key); return }
                    guard tag.hasPrefix(prefix + "/") else { return }
                    let version = tag.dropFirst(prefix.count + 1)
                    guard !version.isEmpty, version.utf8.allSatisfy(Self.isDigit) else { return }
                    try values.encode(String(version), forKey: key)
                }
                try encodeVersion(item.imageTags["Primary"], item.id, "thumb", .plexThumb)
                try encodeVersion(item.backdropImageTags.first, item.id, "art", .plexArt)
                try encodeVersion(item.parentBackdropImageTags.first, item.parentBackdropItemID, "art", .plexParentArt)
            }
            var tags = ["Primary": tag(item.imageTags["Primary"]), "Thumb": tag(item.imageTags["Thumb"])].compactMapValues { $0 }
            if fields != .continuing {
                // Date stores the server's parsed subsecond value directly,
                // avoiding a string conversion that can change recent ordering.
                try values.encodeIfPresent(item.dateCreated, forKey: .additionDate)
                try values.encodeIfPresent(item.premiereDate, forKey: .releaseDate)
                try values.encodeIfPresent(item.communityRating, forKey: .CommunityRating)
                try values.encodeIfPresent(item.sortName.flatMap { ContinuingCache.validTitle($0) ? $0 : nil }, forKey: .SortName)
                try values.encodeIfPresent(safeText(item.officialRating), forKey: .OfficialRating)
                let genres = item.genres.compactMap { safeText($0) }
                if !genres.isEmpty { try values.encode(genres, forKey: .Genres) }
                tags["Logo"] = tag(item.imageTags["Logo"])
                if fields == .recommendation, let overview = item.overview {
                    try values.encodeIfPresent(safeText(String(overview.prefix(1024))), forKey: .Overview)
                }
            }
            if !tags.isEmpty { try values.encode(tags, forKey: .ImageTags) }
            try values.encodeIfPresent(item.primaryImageAspectRatio, forKey: .PrimaryImageAspectRatio)
            try values.encodeIfPresent(backdrops(item.backdropImageTags), forKey: .BackdropImageTags)
            try values.encodeIfPresent(identifier(item.parentBackdropItemID), forKey: .ParentBackdropItemId)
            try values.encodeIfPresent(backdrops(item.parentBackdropImageTags), forKey: .ParentBackdropImageTags)
            try values.encodeIfPresent(identifier(item.parentThumbItemID), forKey: .ParentThumbItemId)
            try values.encodeIfPresent(tag(item.parentThumbImageTag), forKey: .ParentThumbImageTag)
            try values.encodeIfPresent(tag(item.seriesThumbImageTag), forKey: .SeriesThumbImageTag)
        }

        private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }

        private func safeText(_ text: String?) -> String? {
            guard let text, ContinuingCache.validTitle(text), !text.contains("/") else { return nil }
            return text
        }

        private func identifier(_ value: String?) -> String? {
            guard let value, MediaServerClient.validPlaybackIdentifier(value) else { return nil }
            return value
        }

        private func tag(_ value: String?) -> String? {
            guard let value, value.utf8.count <= 4096, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:?&=")) == nil else { return nil }
            return value
        }

        private func backdrops(_ tags: [String]) -> [String]? {
            // Preserve server image indices, including gaps before usable tags.
            var result = [String]()
            var valid = 0
            for value in tags.prefix(64) {
                let safe = tag(value) ?? ""
                result.append(safe)
                if !safe.isEmpty { valid += 1 }
                if valid == 3 { break }
            }
            return valid == 0 ? nil : result
        }
    }

    // Metadata and artwork have independent queues and disjoint generated
    // names. Each operation opens and closes its own private directory handle.
    private func isFilename(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    func openDirectory(create: Bool) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = Darwin.open(directory.path, flags)
        guard parent >= 0 else { return nil }
        defer { Darwin.close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return nil }
        let name = "ContinuingCache"
        if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { return nil }
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { return nil }
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    func read(_ name: String, maximumBytes: Int = 64 * 1024 * 1024, prefixLength: Int? = nil) -> Data? {
        guard isFilename(name), let folder = openDirectory(create: false) else { return nil }
        defer { Darwin.close(folder) }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600,
              info.st_size > 0, info.st_size <= maximumBytes else { return nil }
        let count = prefixLength ?? Int(info.st_size)
        guard count > 0, count <= info.st_size,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: count),
              data.count == count else { return nil }
        return data
    }

    func metadataStartsWith(_ file: String, header: Data) -> Bool {
        let expected = Data([Self.version]) + header
        return read(file, maximumBytes: Self.maximumBytes, prefixLength: expected.count) == expected
    }

    @discardableResult
    func write(_ data: Data, to name: String) -> Bool {
        guard isFilename(name), let folder = openDirectory(create: true) else { return false }
        defer { Darwin.close(folder) }
        let temporary = ".\(UUID().uuidString).tmp"
        let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return false }
        defer {
            Darwin.close(fd)
            _ = unlinkat(folder, temporary, 0)
        }
        guard fchmod(fd, 0o600) == 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch { return false }
        return renameat(folder, temporary, folder, name) == 0
    }

    func delete(_ name: String) {
        guard isFilename(name), let folder = openDirectory(create: false) else { return }
        defer { Darwin.close(folder) }
        _ = unlinkat(folder, name, 0)
    }
}
