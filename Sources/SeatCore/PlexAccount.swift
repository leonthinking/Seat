import Darwin
import Foundation

/// The browser receives a one-time code in a URL fragment. Neither the PIN nor
/// the account token is part of a saved server connection.
public struct PlexPin: Sendable, Equatable, CustomStringConvertible {
    public let id: Int
    public let code: String
    public let authorizationURL: URL
    public let expiresAt: Date
    public var description: String { "PlexPin" }
}

public struct PlexServerResource: Sendable, Equatable, Identifiable, CustomStringConvertible {
    public let identifier: String
    public let name: String
    public let accessToken: String
    public let connections: [URL]
    public let accountID: String?
    public let accountName: String?

    public var id: String { identifier }
    public var description: String { "PlexServerResource(\(connections.count) connections)" }

    public init(identifier: String, name: String, accessToken: String, connections: [URL],
                accountID: String? = nil, accountName: String? = nil) {
        self.identifier = identifier
        self.name = name
        self.accessToken = accessToken
        self.connections = connections
        self.accountID = accountID
        self.accountName = accountName
    }
}

public enum PlexAccountError: Error, LocalizedError, Sendable {
    case expired, denied, invalidResponse, unavailable, rateLimited

    public var errorDescription: String? {
        switch self {
        case .expired: return "Plex 授权已过期，请重新发起授权。"
        case .denied: return "Plex 未授权此次登录，请重新登录并允许 Seat 访问。"
        case .invalidResponse: return "Plex 返回了无法识别的账户信息，请重新登录。"
        case .unavailable: return "无法连接 Plex 账户服务，请检查网络后重试。"
        case .rateLimited: return "Plex 登录请求过于频繁，请稍后重试。"
        }
    }
}

/// Plex's browser-based PIN flow. Cloud credentials are used only at the two
/// fixed Plex API origins. Selecting and verifying a PMS is a separate step.
public struct PlexAccountClient: Sendable {
    private let deviceID: String
    private let session: URLSession

    public init(deviceID: String, session: URLSession? = nil) {
        self.deviceID = deviceID
        if let session { self.session = session; return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        self.session = URLSession(configuration: configuration)
    }

    public func requestPin() async throws -> PlexPin {
        guard MediaServerClient.validPlaybackIdentifier(deviceID) else { throw PlexAccountError.invalidResponse }
        let response: PinResponse = try await fetch(.newPin)
        guard response.id > 0, let code = response.code, Self.isSafeValue(code),
              response.clientIdentifier == nil || response.clientIdentifier == deviceID,
              response.authToken == nil else { throw PlexAccountError.invalidResponse }
        let now = Date()
        let deadline = try response.deadline(relativeTo: now) ?? now.addingTimeInterval(900)
        guard deadline > now else { throw PlexAccountError.expired }
        return PlexPin(id: response.id, code: code, authorizationURL: try authorizationURL(code: code),
                       expiresAt: min(deadline, now.addingTimeInterval(1800)))
    }

    private func authorizationURL(code: String) throws -> URL {
        var parameters = URLComponents()
        parameters.queryItems = [
            URLQueryItem(name: "clientID", value: deviceID),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "context[device][product]", value: "Seat")
        ]
        guard let fragment = parameters.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B"),
              let url = URL(string: "https://app.plex.tv/auth#?" + fragment) else { throw PlexAccountError.invalidResponse }
        return url
    }

    public func waitForServers(pin: PlexPin) async throws -> [PlexServerResource] {
        guard pin.authorizationURL == (try authorizationURL(code: pin.code)) else { throw PlexAccountError.invalidResponse }
        var deadline = pin.expiresAt
        while true {
            try Task.checkCancellation()
            guard Date() < deadline else { throw PlexAccountError.expired }
            let status: PinResponse = try await fetch(.poll(pin.id))
            guard status.id == pin.id, status.code == nil || status.code == pin.code,
                  status.clientIdentifier == nil || status.clientIdentifier == deviceID else { throw PlexAccountError.invalidResponse }
            let now = Date()
            if let expiry = try status.deadline(relativeTo: now) { deadline = min(deadline, expiry) }
            guard deadline > now else { throw PlexAccountError.expired }
            if let token = status.authToken {
                guard Self.isSafeValue(token) else { throw PlexAccountError.invalidResponse }
                return try await servers(accountToken: token)
            }
            try await Task.sleep(for: .seconds(min(1, deadline.timeIntervalSince(now))))
        }
    }

    private func servers(accountToken: String) async throws -> [PlexServerResource] {
        // A shared server's ownerId is not the signed-in viewer's account ID.
        let account: Account = try await fetch(.user, token: accountToken)
        guard account.id > 0 else { throw PlexAccountError.invalidResponse }
        let results: [Entry<Resource>] = try await fetch(.resources, token: accountToken)
        var seen: Set<String> = []
        return results.compactMap { entry in
            guard let server = entry.value, server.provides.split(separator: ",").contains(where: {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == "server"
            }), MediaServerClient.validPlaybackIdentifier(server.clientIdentifier),
            let token = server.accessToken, Self.isSafeValue(token) else { return nil }
            let connections = server.directConnections.filter { url in
                // The selected endpoint is persisted. Do not retain a malformed
                // resource URL that echoes a credential in its host or path.
                let address = url.absoluteString.removingPercentEncoding ?? url.absoluteString
                return !address.contains(token) && !address.contains(accountToken)
            }
            guard !connections.isEmpty, !server.clientIdentifier.contains(token), !server.clientIdentifier.contains(accountToken),
                  seen.insert(server.clientIdentifier).inserted else { return nil }
            func label(_ raw: String?) -> String? {
                guard let name = Self.displayName(raw), !name.contains(token), !name.contains(accountToken) else { return nil }
                return name
            }
            return PlexServerResource(identifier: server.clientIdentifier,
                name: label(server.name) ?? "Plex Media Server", accessToken: token, connections: connections,
                accountID: String(account.id), accountName: label(account.username) ?? label(account.title))
        }
    }

    private static func isSafeValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 8192 && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func displayName(_ value: String?) -> String? {
        guard let name = value?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return name
    }

    private enum Endpoint {
        case newPin, poll(Int), user, resources

        var url: URL {
            switch self {
            case .newPin: return URL(string: "https://plex.tv/api/v2/pins?strong=true")!
            case .poll(let id): return URL(string: "https://plex.tv/api/v2/pins/\(id)")!
            case .user: return URL(string: "https://plex.tv/api/v2/user")!
            case .resources: return URL(string: "https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=0&includeIPv6=1")!
            }
        }
    }

    private func fetch<Value: Decodable>(_ endpoint: Endpoint, token: String? = nil) async throws -> Value {
        try Task.checkCancellation()
        var request = URLRequest(url: endpoint.url, cachePolicy: .reloadIgnoringLocalCacheData)
        if case .newPin = endpoint { request.httpMethod = "POST" }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Seat", forHTTPHeaderField: "X-Plex-Product")
        request.setValue(SeatVersion.current, forHTTPHeaderField: "X-Plex-Version")
        request.setValue("macOS", forHTTPHeaderField: "X-Plex-Platform")
        request.setValue(deviceID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: NoRedirectDelegate())
        } catch {
            try Task.checkCancellation()
            throw PlexAccountError.unavailable
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw PlexAccountError.invalidResponse }
        switch http.statusCode {
        case 200..<300: break
        case 401, 403: throw PlexAccountError.denied
        case 404, 410:
            if case .poll = endpoint { throw PlexAccountError.expired }
            throw PlexAccountError.unavailable
        case 429: throw PlexAccountError.rateLimited
        default: throw PlexAccountError.unavailable
        }
        guard let value = try? JSONDecoder().decode(Value.self, from: data) else { throw PlexAccountError.invalidResponse }
        return value
    }

    private struct PinResponse: Decodable {
        let id: Int
        let code: String?
        let clientIdentifier: String?
        let expiresIn: Int?
        let expiresAt: String?
        let authToken: String?

        func deadline(relativeTo now: Date) throws -> Date? {
            let relative = expiresIn.map { now.addingTimeInterval(TimeInterval($0)) }
            guard let expiresAt else { return relative }
            guard let absolute = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(expiresAt))
                ?? (try? Date.ISO8601FormatStyle().parse(expiresAt)) else { throw PlexAccountError.invalidResponse }
            return min(relative ?? absolute, absolute)
        }
    }

    private struct Account: Decodable {
        let id: Int
        let username: String?
        let title: String?
    }

    /// Plex lists all devices. One unrelated client or obsolete route must not
    /// hide the valid servers and connection choices in the same response.
    private struct Entry<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) { value = try? Value(from: decoder) }
    }

    private struct Resource: Decodable {
        let name: String?
        let provides: String
        let clientIdentifier: String
        let accessToken: String?
        let httpsRequired: Bool?
        let connections: [Entry<Connection>]

        var directConnections: [URL] {
            let candidates = connections.compactMap { $0.value?.validated(httpsRequired: httpsRequired == true) }
            var seen: Set<URL> = []
            return candidates.sorted { $0.rank < $1.rank }.map(\.url).filter { seen.insert($0).inserted }
        }
    }

    private struct Connection: Decodable {
        let uri: String
        let local: Bool?
        let relay: Bool?

        func validated(httpsRequired: Bool) -> (url: URL, rank: Int)? {
            guard relay != true, uri.utf8.count <= 4096, !uri.contains("\\"),
                  let parts = URLComponents(string: uri, encodingInvalidCharacters: false),
                  let host = parts.host, !host.isEmpty, parts.percentEncodedHost?.contains("%") == false,
                  !parts.path.contains("\\"), !parts.path.contains("?"), !parts.path.contains("#"),
                  !parts.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            let allowHTTP = !httpsRequired && local == true && Self.isPrivateAddress(host)
            guard let endpoint = try? ServerEndpoint(address: uri, allowInsecureHTTP: allowHTTP) else { return nil }
            let rank = endpoint.baseURL.scheme == "http" ? 2 : (local == true ? 0 : 1)
            return (endpoint.baseURL, rank)
        }

        // Resource URLs can be supplied by shared servers. Only explicitly
        // local private IPs may be offered as a plaintext fallback.
        private static func isPrivateAddress(_ host: String) -> Bool {
            var v4 = in_addr()
            if inet_pton(AF_INET, host, &v4) == 1 {
                // RFC 1918 prefixes 10/8, 172.16/12 and 192.168/16.
                let ip = UInt32(bigEndian: v4.s_addr)
                return ip >> 24 == 10 || ip >> 20 == 0xac1 || ip >> 16 == 0xc0a8
            }
            var v6 = in6_addr()
            let address = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard inet_pton(AF_INET6, address, &v6) == 1 else { return false }
            return withUnsafeBytes(of: v6) { $0[0] & 0xfe == 0xfc } // Unique local fc00::/7
        }
    }
}
