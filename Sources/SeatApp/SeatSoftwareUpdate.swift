import Foundation
import Combine
import SeatCore

enum SeatProject {
    #if SEAT_OFFLINE_DEMO
    static let allowsOnlineActions = false
    #else
    static let allowsOnlineActions = true
    #endif
    static let repository = URL(string: "https://github.com/leonthinking/Seat")!
    static let license = repository.appending(path: "blob/HEAD/LICENSE")
    static func release(tag: String) -> URL {
        repository.appending(path: "releases/tag").appending(component: tag)
    }
    static let releaseAPI = URL(string: "https://api.github.com/repos/leonthinking/Seat/releases/latest")!
    static let featureRequest = issue(title: "[需求] ", body: "使用场景\n\n希望增加的功能\n")
    static let bugReport = issue(title: "[Bug] ", body: """
        请隐去地址、账号、令牌和私人媒体信息。

        复现步骤

        预期结果

        实际结果

        Seat 版本、macOS 版本、Mac 芯片和服务器类型
        """)

    // Never append device, server or error-log data to a public issue URL.
    private static func issue(title: String, body: String) -> URL {
        repository.appending(path: "issues/new").appending(queryItems: [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "body", value: body)
        ])
    }
}

@MainActor
final class SeatSoftwareUpdate: ObservableObject {
    enum Status: Equatable {
        case idle, checking, current, available(String), failed
    }

    @Published private(set) var status: Status = .idle
    private let fetch: (URLRequest) async throws -> (Data, URLResponse)

    init(fetch: @escaping (URLRequest) async throws -> (Data, URLResponse) = SeatSoftwareUpdate.fetchRelease) {
        self.fetch = fetch
    }

    func check() async {
        guard SeatProject.allowsOnlineActions, status != .checking else { return }
        status = .checking
        var request = URLRequest(url: SeatProject.releaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Seat-macOS", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await fetch(request)
            guard let http = response as? HTTPURLResponse, http.url == SeatProject.releaseAPI,
                  http.statusCode == 200 else { status = .failed; return }
            status = Self.compare(data, current: SeatVersion.current)
        } catch {
            status = .failed
        }
    }

    private struct Release: Decodable {
        let tag_name: String
        let prerelease: Bool
        let draft: Bool
    }

    // Seat publishes stable vMAJOR.MINOR.PATCH tags. Never follow a download
    // URL supplied by the response or mistake an invalid tag for an update.
    static func compare(_ data: Data, current: String) -> Status {
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              !release.draft, !release.prerelease, release.tag_name.first == "v",
              let latest = version(String(release.tag_name.dropFirst())),
              let installed = version(current) else { return .failed }
        return installed.lexicographicallyPrecedes(latest) ? .available(release.tag_name) : .current
    }

    private static func version(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init).joined(separator: ".") == value else { return nil }
        return numbers
    }

    nonisolated private static func fetchRelease(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request, delegate: NoRedirect())
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
