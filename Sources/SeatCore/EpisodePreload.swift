import Foundation

extension ServerConnection {
    /// Only regular Emby and Jellyfin support the static file route used here.
    /// Other services need their own negotiated URLs, headers or redirects.
    public var usesStandardMediaBrowserStream: Bool {
        !compatibilityMode && (kind == .emby || kind == .jellyfin)
    }
}

/// A short-lived original-file read. Retain a prefix only when HTTP identifies
/// the representation. A catalog tag alone supports a server warm-up only.
public struct EpisodePreload: Sendable {
    static let maximumBytes = 512 * 1_024
    static let warmupBytes = 64 * 1_024
    public static let lifetime: Duration = .seconds(150)
    private let connection: ServerConnection
    private let itemID: String
    private let seriesID: String
    private struct Original: Equatable, Sendable {
        let id: String
        let path: String?
        let container: String?
        let transport: String?
        let duration: Int64?
        let size: Int64?
        let tag: String?

        init(_ source: MediaSource) {
            id = source.id
            path = source.path
            container = source.container
            transport = source.protocolName
            duration = source.runTimeTicks
            size = source.size
            tag = source.entityTag
        }
    }
    private let source: Original
    private let originalURL: URL
    private var playbackURL: URL?
    private let expires: ContinuousClock.Instant
    let bytes: Data
    let total: Int64
    let entityTag: String?
    let lastModified: String?
    let contentType: String

    fileprivate init(connection: ServerConnection, itemID: String, seriesID: String, source: MediaSource,
                     url: URL, bytes: Data, total: Int64, response: HTTPURLResponse) {
        self.connection = connection
        self.itemID = itemID
        self.seriesID = seriesID
        self.source = Original(source)
        originalURL = url
        expires = .now.advanced(by: Self.lifetime)
        entityTag = Self.strongHTTPTag(response)
        self.bytes = entityTag == nil ? Data() : bytes
        self.total = total
        lastModified = response.value(forHTTPHeaderField: "Last-Modified")
        contentType = response.mimeType?.lowercased() ?? ""
    }

    /// The ordinary, fresh episode lookup remains authoritative. In particular,
    /// a new default version, a replaced file or a different account is a miss.
    public func matches(item: MediaItem, connection: ServerConnection) -> Bool {
        guard .now < expires, connection == self.connection, item.type == "Episode", item.id == itemID,
              item.seriesID == nil || item.seriesID == seriesID, item.mediaSources.count == 1,
              let fresh = item.mediaSources.first, Original(fresh) == source,
              fresh.requiresOpening != true, fresh.supportsDirectPlay != false else { return false }
        return true
    }

    public func validated(for plan: PlaybackPlan, connection: ServerConnection) -> Self? {
        guard entityTag != nil, !bytes.isEmpty, connection == self.connection, plan.method == .directPlay, plan.itemID == itemID,
              plan.mediaSourceID == source.id, MediaServerClient.validPlaybackIdentifier(plan.playSessionID),
              source.tag == nil || source.tag == plan.sourceEntityTag,
              .now < expires, playbackURL == nil || playbackURL == plan.url,
              matchesOriginal(url: plan.url, playSessionID: plan.playSessionID) else { return nil }
        var result = self
        result.playbackURL = plan.url
        return result
    }

    func matches(url: URL, serverURL: URL, pin: CertificatePin?) -> Bool {
        .now < expires && serverURL == connection.baseURL && pin == connection.certificatePin && playbackURL == url
    }

    /// Only the negotiated play session may differ. This also compares the credential,
    /// device, static route, base path and source, without logging any of them.
    private func matchesOriginal(url: URL, playSessionID: String) -> Bool {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = parts.queryItems else { return false }
        let sessions = items.filter { $0.name == "PlaySessionId" }
        guard sessions.count == 1, sessions.first?.value == playSessionID else { return false }
        parts.queryItems = items.filter { $0.name != "PlaySessionId" }
        return parts.url == originalURL
    }

    static func accepts(_ response: HTTPURLResponse, start: Int64, end: Int64, total: Int64) -> Bool {
        guard response.statusCode == 206,
              response.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end)/\(total)",
              response.expectedContentLength == end - start + 1,
              (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
              let mime = response.mimeType?.lowercased(), !mime.contains("mpegurl"),
              mime.hasPrefix("video/") || ["application/octet-stream", "binary/octet-stream", "application/x-matroska"].contains(mime)
        else { return false }
        return true
    }

    private static func validTag(_ value: String?, requireQuotes: Bool) -> Bool {
        guard let value, value.utf8.count <= 512, !value.lowercased().hasPrefix("w/") else { return false }
        let quoted = value.hasPrefix("\"") && value.hasSuffix("\"")
        guard quoted || !requireQuotes else { return false }
        let tag = quoted ? value.dropFirst().dropLast() : value[...]
        return !tag.isEmpty && tag != "*" && tag.utf8.allSatisfy { (33...126).contains($0) && $0 != 34 }
    }

    static func strongHTTPTag(_ response: HTTPURLResponse) -> String? {
        let tag = response.value(forHTTPHeaderField: "ETag")
        return validTag(tag, requireQuotes: true) ? tag : nil
    }

    fileprivate static func hasCatalogTag(_ source: MediaSource) -> Bool {
        validTag(source.entityTag, requireQuotes: false)
    }

    /// Never retain text playlists disguised as static video, including those
    /// returned with a generic binary content type by a reverse proxy.
    static func isContainer(_ bytes: Data, named container: String?) -> Bool {
        let head = [UInt8](bytes.prefix(384))
        guard head.count >= 12 else { return false }
        func tag(_ name: String, at index: Int = 0) -> Bool { head.dropFirst(index).starts(with: name.utf8) }
        switch container?.lowercased() {
        case "mp4", "mov", "m4v": return ["ftyp", "moov", "mdat", "wide", "free"].contains { tag($0, at: 4) }
        case "mkv", "matroska", "webm": return head.starts(with: [0x1a, 0x45, 0xdf, 0xa3])
        case "avi": return tag("RIFF") && tag("AVI ", at: 8)
        case "ts", "mpegts", "m2ts", "mts":
            return head.count > 196 && ((head[0] == 0x47 && head[188] == 0x47) || (head[4] == 0x47 && head[196] == 0x47))
        case "mpeg", "mpg", "vob": return head.starts(with: [0, 0, 1, 0xba])
        case "flv": return tag("FLV")
        case "wmv", "asf": return head.starts(with: [0x30, 0x26, 0xb2, 0x75])
        case "ogv": return tag("OggS")
        default: return false
        }
    }
}

extension MediaServerClient {
    /// Static file reads only. In particular do not POST PlaybackInfo with
    /// IsPlayback=true, issue a dynamic stream URL, or start a second decoder.
    public func preloadEpisode(_ target: MediaItem, seriesID: String, capability: PlaybackCapability) async throws -> EpisodePreload {
        try Task.checkCancellation()
        guard (try? ServerEndpoint(address: connection.baseURL.absoluteString, allowInsecureHTTP: connection.certificatePin == nil)) != nil,
              connection.usesStandardMediaBrowserStream, target.type == "Episode",
              target.seriesID == nil || target.seriesID == seriesID, Self.validPlaybackIdentifier(target.id),
              !target.requiresExplicitPlaybackVersion else { throw MediaServerError.unsupportedMedia }
        let fresh = try await item(id: target.id)
        try Task.checkCancellation()
        guard fresh.matchesPlaybackTarget(target), fresh.seriesID == nil || fresh.seriesID == seriesID,
              fresh.mediaSources.count == 1, let source = fresh.mediaSources.first,
              target.mediaSources.first.map({ $0.id == source.id }) ?? true,
              source.protocolName == nil || source.protocolName?.lowercased() == "file",
              let size = source.size, size >= 2_048 else { throw MediaServerError.unsupportedMedia }
        // Some catalog responses omit flags supplied only by PlaybackInfo.
        // Tentatively allow a static read, still checking container and codecs.
        var candidate = source
        candidate.supportsDirectPlay = source.supportsDirectPlay ?? true
        if candidate.mediaStreams?.isEmpty != false { candidate.mediaStreams = fresh.mediaStreams }
        let url = try originalStreamURL(item: fresh, source: candidate, capability: capability, playSessionID: nil)
        guard PlaybackRelayURL.isSameOrigin(url, connection.baseURL) else { throw PlaybackRelayError.invalidSource }
        if let pin = connection.certificatePin {
            guard PlaybackRelayURL.isSameSecureOrigin(url, connection.baseURL),
                  pin.origin == (try CertificatePin.origin(for: url)) else { throw PlaybackRelayError.invalidSource }
        }
        // Jellyfin commonly supplies only a catalog tag. Keep the speculative
        // read small when this may just warm the server's file cache.
        let catalogVersion = EpisodePreload.hasCatalogTag(source)
        let limit = catalogVersion ? EpisodePreload.warmupBytes : EpisodePreload.maximumBytes
        let length = min(Int64(limit), size / 2)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 7
        let session = CertificateSessionFactory.makeSession(pin: connection.certificatePin, configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.networkServiceType = .background
        request.allowsConstrainedNetworkAccess = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=0-\(length - 1)", forHTTPHeaderField: "Range")
        let (stream, response) = try await session.bytes(for: request, delegate: CertificateSessionDelegate(pin: connection.certificatePin))
        stream.task.priority = URLSessionTask.lowPriority
        defer { stream.task.cancel() }
        guard let response = response as? HTTPURLResponse, response.url == url,
              EpisodePreload.accepts(response, start: 0, end: length - 1, total: size) else { throw MediaServerError.invalidResponse }
        let reusable = EpisodePreload.strongHTTPTag(response) != nil
        guard reusable || (catalogVersion && response.value(forHTTPHeaderField: "ETag") == nil) else {
            throw MediaServerError.invalidResponse
        }
        let data = try await withTaskCancellationHandler {
            var result = Data()
            let keep = reusable ? Int(length) : 384
            result.reserveCapacity(keep)
            var received = 0
            for try await byte in stream {
                guard received < length else { throw MediaServerError.invalidResponse }
                received += 1
                if result.count < keep { result.append(byte) }
            }
            guard received == length else { throw MediaServerError.invalidResponse }
            return result
        } onCancel: { stream.task.cancel() }
        try Task.checkCancellation()
        guard EpisodePreload.isContainer(data, named: source.container) else { throw MediaServerError.invalidResponse }
        return EpisodePreload(connection: connection, itemID: fresh.id, seriesID: seriesID, source: source, url: url,
                              bytes: data, total: size, response: response)
    }
}

/// Only the first full playback read can claim the prefix. Keep small probes,
/// preview ranges, seeks and HEAD requests on the normal relay path. A matching
/// overlap and Last-Modified alone cannot detect a change near byte zero.
/// Require matching strong validators on the two HTTP responses themselves.
struct EpisodePreloadContinuation {
    private let prefix: EpisodePreload
    private let partial: Bool
    private var verified = 0
    let range: String
    private let offset: Int

    init?(_ prefix: EpisodePreload, request: PlaybackRelayRequest) {
        guard prefix.entityTag != nil, !prefix.bytes.isEmpty, request.method == "GET",
              request.range == nil || request.range == "bytes=0-" else { return nil }
        self.prefix = prefix
        partial = request.range != nil
        offset = prefix.bytes.count - min(16 * 1_024, prefix.bytes.count / 4)
        range = "bytes=\(offset)-"
    }

    var status: Int { partial ? 206 : 200 }
    var fields: [String: String] {
        var result = ["Accept-Ranges": "bytes", "Content-Length": String(prefix.total)]
        if partial { result["Content-Range"] = "bytes 0-\(prefix.total - 1)/\(prefix.total)" }
        return result
    }

    func accepts(_ response: HTTPURLResponse) -> Bool {
        EpisodePreload.accepts(response, start: Int64(offset), end: prefix.total - 1, total: prefix.total)
            && EpisodePreload.strongHTTPTag(response) == prefix.entityTag
            && response.value(forHTTPHeaderField: "Last-Modified") == prefix.lastModified
            && response.mimeType?.lowercased() == prefix.contentType
    }

    var complete: Bool { offset + verified == prefix.bytes.count }
    var bytes: Data { prefix.bytes }

    mutating func validateOverlap(in data: inout Data) -> Bool {
        let start = offset + verified
        let count = min(prefix.bytes.count - start, data.count)
        guard data.prefix(count).elementsEqual(prefix.bytes[start..<(start + count)]) else { return false }
        verified += count
        data.removeFirst(count)
        return true
    }
}
