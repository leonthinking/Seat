import Foundation
import XCTest
@testable import SeatCore

private typealias Stub = MediaServerResponseProtocol

final class NASMediaServerTests: XCTestCase {
    private var session: URLSession!
    private let html = Data("<!doctype html><html>Login</html>".utf8)
    private let token = "fixture-only-access-token"
    private let device = "fixture-device"

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        Stub.reset()
        super.tearDown()
    }

    private func address(_ kind: ServerKind) -> String {
        switch kind {
        case .fnos: return "http://192.168.1.2:8005"
        case .zspace: return "http://192.168.1.2:8021/emby"
        case .kinoflow: return "https://media.kinoflow.cn/emby"
        default: return "https://nas.local:9443/emby"
        }
    }

    private func login(_ kind: ServerKind, url: String? = nil) async throws -> AuthenticatedServer {
        try await MediaServerClient.authenticate(kind: kind, address: url ?? address(kind), username: "viewer",
            password: kind == .kinoflow ? "fixture-login-token" : "", allowInsecureHTTP: true, deviceID: device, session: session)
    }

    private func client(_ kind: ServerKind) -> MediaServerClient {
        let connection = ServerConnection(kind: kind, name: kind.name, baseURL: URL(string: address(kind))!,
            serverID: "server", userID: "user", username: "viewer", libraryIDs: ["1"])
        return MediaServerClient(connection: connection, token: token, deviceID: device, session: session)
    }

    private func row(_ id: String, _ type: String, parent: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["Id": id, "Name": "Item " + id, "Type": type]
        row["ParentId"] = parent
        return row
    }

    private func source(_ id: String) -> [String: Any] {
        ["Id": id, "Protocol": "File", "Path": "/private/media/path", "Container": "mp4", "SupportsDirectPlay": true,
         "MediaStreams": [["Type": "Video", "Codec": "h264"], ["Type": "Audio", "Codec": "aac"]]]
    }

    private func query(_ request: URLRequest) -> [String: String] {
        let entries = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(entries.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
    }

    func testPresetsAuthenticateDirectlyKeepIdentityAndUseTheirOwnHeaders() async throws {
        for kind in [ServerKind.fnos, .zspace, .ugreen, .kinoflow] {
            Stub.reset()
            Stub.enqueue(["AccessToken": token, "UserId": "user"])
            Stub.enqueue(["Items": [["Id": "1", "Name": "Movies", "CollectionType": "movies"],
                                    ["Id": "2", "Name": "Music", "CollectionType": "music"]]])
            let result = try await login(kind)
            XCTAssertEqual(result.connection.kind, kind)
            XCTAssertEqual(result.connection.compatibilityMode, kind == .ugreen)
            XCTAssertEqual(result.connection.userID, "user")
            XCTAssertTrue(result.connection.directPlayOnly)
            XCTAssertTrue(result.connection.serverID.hasPrefix(kind.rawValue + ":"))
            let saved = try JSONEncoder().encode(result.connection)
            XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(token))
            XCTAssertEqual(try JSONDecoder().decode(ServerConnection.self, from: saved), result.connection)
            let libraries = try await MediaServerClient(connection: result.connection, token: result.token,
                deviceID: device, session: session).libraries()
            XCTAssertEqual(libraries.map(\.id), ["1"])
            XCTAssertEqual(Stub.requests.map { $0.url?.absoluteString }, [address(kind) + "/Users/AuthenticateByName",
                                                                        address(kind) + "/Users/user/Views"])
            XCTAssertNil(Stub.requests[0].value(forHTTPHeaderField: "X-Emby-Token"))
            XCTAssertEqual(Stub.requests[1].value(forHTTPHeaderField: "X-Emby-Token"), token)
            XCTAssertEqual(Stub.requests[1].value(forHTTPHeaderField: "X-Emby-Authorization")?.contains(token), kind == .fnos)
            XCTAssertEqual(Stub.requests[1].value(forHTTPHeaderField: "Authorization") == nil, kind == .ugreen)
            XCTAssertNil(Stub.requests[1].value(forHTTPHeaderField: "X-Plex-Token"))
        }
    }

    func testDifferentNASesWithIdenticalNumericIDsDoNotShareProgressAndLegacyUGREENKeepsIdentity() async throws {
        var ids: Set<String> = []
        for (kind, url) in [(ServerKind.fnos, "https://a.local"), (.zspace, "https://a.local"), (.zspace, "https://b.local")] {
            Stub.enqueue(["ServerId": "1", "User": ["Id": "1"], "AccessToken": token])
            let result = try await login(kind, url: url)
            XCTAssertTrue(ids.insert(result.connection.serverID).inserted)
        }
        Stub.enqueue(["ServerId": "legacy", "User": ["Id": "1"], "AccessToken": token])
        let legacy = try await login(.ugreen)
        XCTAssertEqual(legacy.connection.serverID, "legacy")
        Stub.enqueue(["User": ["Id": "1"], "UserId": "2", "AccessToken": token])
        do { _ = try await login(.fnos); XCTFail("Conflicting user IDs") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidResponse) }
    }

    func testKinoFlowCredentialsNeverGoToArbitraryOrigins() async throws {
        for url in ["https://example.test/emby", "https://kinoflow.cn.example.test", "http://127.0.0.1/emby",
                    "https://media.kinoflow.cn:9999/emby"] {
            do { _ = try await login(.kinoflow, url: url); XCTFail("Invalid origin") }
            catch { XCTAssertEqual(error as? MediaServerError, .invalidAddress) }
        }
        var stale = client(.kinoflow).connection
        stale.baseURL = URL(string: "https://other.invalid/emby")!
        let api = MediaServerClient(connection: stale, token: token, deviceID: device, session: session)
        do { _ = try await api.libraries(); XCTFail("Sent credentials from a modified profile") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidAddress) }
        XCTAssertTrue(Stub.requests.isEmpty)
    }

    func testFnosSeparateMovieAndSeriesPagesDeduplicateAndStayInSelectedLibrary() async throws {
        let api = client(.fnos)
        Stub.enqueue(["Items": [row("100", "Movie")], "StartIndex": 0, "TotalRecordCount": 1])
        Stub.enqueue(["Items": [row("100", "Movie"), row("200", "Series"), row("201", "Episode")],
                      "StartIndex": 0, "TotalRecordCount": 3])
        let library = try await api.libraryCatalog(libraryID: "1")
        XCTAssertEqual(library.items.map(\.id), ["100", "200"])
        XCTAssertEqual(library.total, 2)
        XCTAssertTrue(library.isComplete)
        XCTAssertEqual(Stub.requests.map { query($0)["IncludeItemTypes"] }, ["Movie", "Series"])
        do { _ = try await api.libraryCatalog(libraryID: "2"); XCTFail("Unselected library") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidScope) }
        let resume = try await api.resumeItems()
        XCTAssertTrue(resume.isEmpty)
        XCTAssertEqual(Stub.requests.count, 2)
    }

    func testZSpaceExpandsNestedBoxSetsOnceAndSupportsAbsentTotalsAndMixedChildren() async throws {
        let api = client(.zspace)
        Stub.enqueue(["Items": [row("10", "BoxSet"), row("11", "Episode")]])
        Stub.enqueue(["Items": [row("20", "BoxSet"), row("30", "Movie")]])
        Stub.enqueue(["Items": [row("10", "BoxSet"), row("30", "Movie"), row("40", "Series")]])
        let library = try await api.libraryCatalog(libraryID: "1")
        XCTAssertEqual(library.items.map(\.id), ["30", "40"])
        XCTAssertEqual(Stub.requests.map { query($0)["ParentId"] }, ["1", "10", "20"])
        Stub.enqueue([:], status: 404)
        Stub.enqueue(["Items": [row("41", "Season", parent: "40"), row("42", "Episode", parent: "41")]])
        let seasons = try await api.seasons(seriesID: "40")
        XCTAssertEqual(seasons.map(\.id), ["41"])
        Stub.enqueue([:], status: 404)
        Stub.enqueue(["Items": [row("42", "Episode", parent: "wrong")]])
        do { _ = try await api.episodes(seriesID: "40", seasonID: "41"); XCTFail("Cross-season episode") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidResponse) }
    }

    func testFnosMissingShowRoutesAndHTMLPlaybackInfoFallBackOnlyToTheSelectedItem() async throws {
        let api = client(.fnos)
        Stub.enqueue(html)
        Stub.enqueue(["Items": [row("41", "Season", parent: "40")], "TotalRecordCount": 1])
        let seasons = try await api.seasons(seriesID: "40")
        XCTAssertEqual(seasons.map(\.id), ["41"])
        XCTAssertEqual(query(Stub.requests[1])["ParentId"], "40")
        var detail = row("100", "Movie")
        detail["MediaSources"] = [["Id": "original", "Container": "mkv"]]
        Stub.enqueue(html)
        Stub.enqueue(detail)
        let item = MediaItem(id: "100", name: "Movie", type: "Movie")
        let plan = try await api.playbackPlan(item: item, capability: .localDecoder)
        XCTAssertEqual(plan.mediaSourceID, "original")
        XCTAssertEqual(Stub.requests.last?.url?.path, "/Users/user/Items/100")
        Stub.enqueue([:], status: 403)
        do { _ = try await api.playbackPlan(item: item); XCTFail("Bypassed denial") }
        catch { XCTAssertEqual(error as? MediaServerError, .httpStatus(403)) }
        Stub.enqueue([:], status: 401)
        do { _ = try await api.episodes(seriesID: "40"); XCTFail("Bypassed denial") }
        catch { XCTAssertEqual(error as? MediaServerError, .httpStatus(401)) }
        XCTAssertEqual(Stub.requests.count, 6)
    }

    func testStaticStreamsPinVersionUseOriginalBytesAndRejectUnsupportedActions() async throws {
        for kind in [ServerKind.fnos, .zspace, .kinoflow] {
            Stub.reset()
            let api = client(kind)
            let item = MediaItem(id: "100", name: "Movie", type: "Movie")
            Stub.enqueue(["MediaSources": [source("first"), source("second")], "PlaySessionId": "session"])
            let plan = try await api.playbackPlan(item: item, mediaSourceID: "second", startTicks: 500)
            XCTAssertEqual(plan.url.path, (kind == .fnos ? "" : "/emby") + "/Videos/100/stream")
            XCTAssertEqual(plan.method, .directPlay)
            XCTAssertEqual(plan.resumeTicks, 500)
            XCTAssertEqual(plan.mediaSourceID, "second")
            XCTAssertEqual(query(URLRequest(url: plan.url))["Static"], "true")
            XCTAssertEqual(query(URLRequest(url: plan.url))["MediaSourceId"], "second")
            XCTAssertEqual(query(Stub.requests[0])["EnableTranscoding"], "false")
            XCTAssertFalse(plan.url.absoluteString.contains(token))
            do { _ = try await api.playbackPlan(item: item, mode: .compatible); XCTFail("Server transcode") }
            catch { XCTAssertEqual(error as? MediaServerError, .directPlayUnavailable) }
            XCTAssertFalse(MediaUserStateCapabilities.canFavorite(item: item, connection: api.connection))
            XCTAssertFalse(MediaUserStateCapabilities.canSetPlayed(item: item, connection: api.connection))
            do { _ = try await api.libraryCatalog(libraryID: "1", requestFavorites: true); XCTFail("Unsupported favorites") }
            catch { XCTAssertEqual(error as? MediaUserStateError, .unsupportedAction) }
            XCTAssertEqual(Stub.requests.count, 1)
        }
    }

    func testStaticStreamsRejectDuplicateSelectedIDBeforeFilteringOpeningRequiredSources() async throws {
        let movie = MediaItem(id: "100", name: "Movie", type: "Movie")
        for kind in [ServerKind.fnos, .zspace, .kinoflow] {
            let api = client(kind)
            var duplicate = source("selected")
            duplicate["Path"] = "/private/media/alternate"
            duplicate["RequiresOpening"] = true
            let versions = [source("selected"), duplicate, source("unique")]
            Stub.enqueue(["MediaSources": versions])
            do {
                _ = try await api.playbackPlan(item: movie, mediaSourceID: "selected")
                XCTFail("\(kind) accepted a duplicate selected ID")
            } catch { XCTAssertEqual(error as? MediaServerError, .invalidResponse) }

            Stub.enqueue(["MediaSources": versions])
            let plan = try await api.playbackPlan(item: movie, mediaSourceID: "unique")
            XCTAssertEqual(plan.mediaSourceID, "unique")
            XCTAssertEqual(query(URLRequest(url: plan.url))["MediaSourceId"], "unique")

            // Static streams also require distinct playable IDs during automatic negotiation.
            duplicate["RequiresOpening"] = false
            Stub.enqueue(["MediaSources": [source("selected"), duplicate]])
            do {
                _ = try await api.playbackPlan(item: movie)
                XCTFail("\(kind) negotiated duplicate playable IDs")
            } catch { XCTAssertEqual(error as? MediaServerError, .invalidResponse) }
        }
    }

    func testUGREENUsesReturnedSameOriginPathAndNeverFollowsExternalMedia() async throws {
        let api = client(.ugreen)
        let item = MediaItem(id: "100", name: "Movie", type: "Movie")
        for path in ["/emby/videos/100/stream.bin?signature=a%2Bb", "https://other.invalid/media"] {
            var media = source("100")
            media["Path"] = path
            media["Protocol"] = "Http"
            Stub.enqueue(["MediaSources": [media], "PlaySessionId": "session"])
        }
        let plan = try await api.playbackPlan(item: item)
        XCTAssertEqual(plan.url.path, "/emby/videos/100/stream.bin")
        XCTAssertEqual(query(URLRequest(url: plan.url))["signature"], "a+b")
        do { _ = try await api.playbackPlan(item: item); XCTFail("Cross-origin media") }
        catch { XCTAssertEqual(error as? MediaServerError, .externalStream) }
    }

    func testHTMLCannotConfirmProgressOrTriggerBlindRetries() async throws {
        let api = client(.fnos)
        Stub.enqueue(["MediaSources": [source("first")], "PlaySessionId": "session"])
        let plan = try await api.playbackPlan(item: MediaItem(id: "100", name: "Movie", type: "Movie"))
        let reporter = PlaybackReporter(client: api, plan: plan)
        Stub.enqueue(Data(), status: 204)
        try await reporter.start()
        Stub.enqueue(html)
        do { try await reporter.stop(positionTicks: 700); XCTFail("HTML falsely confirmed a save") }
        catch { XCTAssertEqual(error as? MediaServerError, .webPage) }
        let status = await reporter.status()
        XCTAssertEqual(status, .uncertain)
        do { try await reporter.stop(positionTicks: 700); XCTFail("Repeated an uncertain save") }
        catch { XCTAssertEqual(error as? MediaServerError, .reportingUncertain) }
        XCTAssertEqual(Stub.requests.count, 3)
    }
}
