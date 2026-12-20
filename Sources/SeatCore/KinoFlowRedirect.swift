import Foundation

/// A KinoFlow playback request can redirect once to a signed original on a cloud drive.
/// The CDN receives a new request with system trust, never credentials from the media server.
enum KinoFlowRedirect {
    private static let tokenNames: Set<String> = ["api_key", "apikey", "x-emby-token", "x-plex-token", "access_token", "authorization", "x-emby-authorization"]
    private static let playlistExtensions: Set<String> = ["m3u", "m3u8", "mpd", "pls", "ffconcat", "sdp", "strm", "xspf", "asx"]

    static func acceptsServer(_ url: URL) -> Bool {
        guard url.query == nil, let host = secureHost(url) else { return false }
        return host == "kinoflow.cn" || host.hasSuffix(".kinoflow.cn")
    }

    static func target(response: HTTPURLResponse, sourceURL: URL, headers: [String: String]) -> URL? {
        guard response.statusCode == 302, response.url == sourceURL,
              var source = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false) else { return nil }
        let sourceItems = source.queryItems ?? []
        source.query = nil
        guard let origin = source.url, acceptsServer(origin),
              let location = response.value(forHTTPHeaderField: "Location"), location.utf8.count <= 16_384,
              let target = URL(string: location, encodingInvalidCharacters: false),
              let host = secureHost(target),
              host.hasSuffix(".115cdn.net") || host.hasSuffix(".guangyacdn.com") || host == "vip.123pan.cn"
                  || host == "download-cdn.123pan.cn" || host.hasSuffix(".pd1.123pan.cn"),
              let parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
              !parts.path.isEmpty, !parts.path.split(whereSeparator: { $0 == "/" || $0 == ";" }).contains(where: {
                  playlistExtensions.contains((String($0) as NSString).pathExtension.lowercased())
              }),
              !(parts.queryItems ?? []).contains(where: { tokenNames.contains($0.name.lowercased()) }) else { return nil }

        // A broken redirect may echo the origin's query or token under a different key.
        // Inspect without rebuilding: signed download URLs depend on the exact wire spelling.
        var secrets = sourceItems.filter { tokenNames.contains($0.name.lowercased()) }.compactMap(\.value)
        secrets += headers.filter { tokenNames.contains($0.key.lowercased()) }.map(\.value)
        var candidate = location
        for _ in 0..<4 {
            guard !candidate.contains("\\"), !candidate.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !secrets.contains(where: { !$0.isEmpty && candidate.contains($0) }) else { return nil }
            guard candidate.contains("%") else { return target }
            // A filename may contain a literal percent after the first decode.
            let escaped = candidate.replacingOccurrences(of: "%(?![0-9a-fA-F]{2})", with: "%25", options: .regularExpression)
            guard let decoded = escaped.removingPercentEncoding else { return nil }
            guard decoded != candidate else { return target }
            candidate = decoded
        }
        return nil
    }

    static func acceptsMediaType(_ mimeType: String?) -> Bool {
        let type = mimeType?.lowercased() ?? ""
        guard !type.contains("mpegurl"), !type.contains("scpls") else { return false }
        return type.hasPrefix("video/") || type.hasPrefix("audio/") || type == "application/octet-stream"
            || type == "binary/octet-stream" || type == "application/x-matroska"
    }

    private static func secureHost(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", (url.port ?? 443) == 443, url.user == nil, url.password == nil,
              url.fragment == nil, let host = url.host(percentEncoded: true)?.lowercased(), host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        // URL.port is nil for both absent and overflowing ports. Verify the raw
        // authority too, so malformed suffixes cannot masquerade as the default.
        let authority = url.absoluteString.dropFirst("https://".count).prefix { !"/?#".contains($0) }.lowercased()
        guard authority == host || authority == host + ":443" else { return nil }
        return host
    }
}
