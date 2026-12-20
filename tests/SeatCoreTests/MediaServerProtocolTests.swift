import Foundation
import XCTest
@testable import SeatCore

private typealias Stub = MediaServerResponseProtocol

final class MediaServerProtocolTests: XCTestCase {
    private var session: URLSession!
    private let endpoint = URL(string: "https://pms.example.test/reverse/proxy")!
    private let machine = "pms-fixture"
    private let device = "seat-device"
    private let serverToken = "fixture-server-token"

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        Stub.reset()
        super.tearDown()
    }

    private func client(_ kind: ServerKind = .plex, libraries: [String] = ["1", "2"]) -> MediaServerClient {
        let connection = ServerConnection(kind: kind, name: kind.name, baseURL: endpoint, serverID: machine,
                                          userID: "user", username: "viewer", libraryIDs: libraries)
        return MediaServerClient(connection: connection, token: serverToken, deviceID: device, session: session)
    }

    private func plex(_ rows: [[String: Any]], offset: Int? = nil, total: Int? = nil, library: String? = nil) {
        var container: [String: Any] = ["size": rows.count, "Metadata": rows]
        container["offset"] = offset
        container["totalSize"] = total
        container["librarySectionID"] = library
        Stub.enqueue(["MediaContainer": container])
    }

    private func movie(_ id: Int = 7, partKey: String = "/library/parts/41/123/file.mp4") -> [String: Any] {
        let part: [String: Any] = ["id": 41, "key": partKey, "Stream": [
            ["id": 61, "streamType": 3, "codec": "srt", "key": "/library/streams/61"]
        ]]
        let version: [String: Any] = ["id": 20, "container": "mp4", "videoCodec": "h264", "audioCodec": "aac", "Part": [part]]
        return ["ratingKey": String(id), "type": "movie", "title": "电影 \(id)", "Media": [version],
                "thumb": "/library/metadata/\(id)/thumb/100", "duration": 60000, "viewOffset": 2500]
    }

    private func query(_ request: URLRequest) throws -> [String: String] {
        let items = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false)).queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
    }

    func testPlexAccountPreflightsMachineAndUsesOnlySelectedResourceToken() async throws {
        let resource = PlexServerResource(identifier: machine, name: "Server", accessToken: serverToken,
                                        connections: [endpoint], accountID: "22", accountName: "Viewer")
        Stub.enqueue(["MediaContainer": ["machineIdentifier": machine]])
        Stub.enqueue(["MediaContainer": ["machineIdentifier": machine, "friendlyName": "家庭影院", "myPlexUsername": "owner"]])
        Stub.enqueue(["MediaContainer": ["size": 3, "Directory": [
            ["key": "1", "type": "movie", "title": "电影"], ["key": "2", "type": "show", "title": "剧集"],
            ["key": "3", "type": "artist", "title": "音乐"]]]])
        let auth = try await MediaServerClient.authenticate(kind: .plex, address: endpoint.absoluteString, username: "",
            password: "never-forward", deviceID: device, plexResource: resource, session: session)
        XCTAssertEqual(auth.connection.serverID, "plex:" + machine)
        XCTAssertEqual(auth.connection.userID, "account:22")
        XCTAssertEqual(auth.connection.username, "Viewer")
        XCTAssertEqual(auth.connection.name, "家庭影院")
        let libraries = try await MediaServerClient(connection: auth.connection, token: auth.token, deviceID: device, session: session).libraries()
        XCTAssertEqual(libraries.map(\.id), ["1", "2"])
        XCTAssertEqual(Stub.requests.map { $0.url?.path }, ["/reverse/proxy/identity", "/reverse/proxy", "/reverse/proxy/library/sections"])
        XCTAssertNil(Stub.requests.first?.value(forHTTPHeaderField: "X-Plex-Token"))
        for call in Stub.requests.dropFirst() {
            XCTAssertEqual(call.value(forHTTPHeaderField: "X-Plex-Token"), serverToken)
            XCTAssertEqual(call.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), device)
            XCTAssertEqual(call.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertNil(call.value(forHTTPHeaderField: "X-Emby-Authorization"))
            XCTAssertNil(call.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(call.url?.query)
        }
        let json = String(decoding: try JSONEncoder().encode(auth.connection), as: UTF8.self)
        XCTAssertFalse(json.contains(serverToken))
        XCTAssertFalse(json.contains("never-forward"))
    }

    func testPlexEditedDestinationOrChangedMachineCannotReceiveDiscoveredToken() async throws {
        let resource = PlexServerResource(identifier: machine, name: "Fixture", accessToken: serverToken, connections: [endpoint])
        for address in ["https://other.example.test", endpoint.absoluteString] {
            if address == endpoint.absoluteString { Stub.enqueue(["MediaContainer": ["machineIdentifier": "wrong"]]) }
            do {
                _ = try await MediaServerClient.authenticate(kind: .plex, address: address, username: "", password: "",
                    deviceID: device, plexResource: resource, session: session)
                XCTFail("Unselected server must fail")
            } catch { XCTAssertEqual(error as? MediaServerError, .plexServerMismatch) }
        }
        XCTAssertEqual(Stub.requests.count, 1)
        XCTAssertNil(Stub.requests.first?.value(forHTTPHeaderField: "X-Plex-Token"))
    }

    func testPlexManualTokenIsScopedToViewerAndDoesNotReachSavedConfiguration() async throws {
        var viewers: [String] = []
        for token in ["viewer-A", "viewer-A", "viewer-B"] {
            Stub.enqueue(["MediaContainer": ["machineIdentifier": machine]])
            let auth = try await MediaServerClient.authenticate(kind: .plex, address: endpoint.absoluteString, username: "",
                password: token, deviceID: device, session: session)
            viewers.append(auth.connection.userID)
            XCTAssertEqual(auth.token, token)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(auth.connection), as: UTF8.self).contains(token))
        }
        XCTAssertEqual(viewers[0], viewers[1])
        XCTAssertNotEqual(viewers[1], viewers[2])
        for token in ["", " \n", "token\ninjected"] {
            do {
                _ = try await MediaServerClient.authenticate(kind: .plex, address: endpoint.absoluteString, username: "",
                    password: token, deviceID: device, session: session)
                XCTFail("Invalid Plex token accepted")
            } catch { XCTAssertEqual(error as? MediaServerError, .invalidPlexToken) }
        }
        XCTAssertEqual(Stub.requests.count, 3)
    }

    func testPlexCatalogUsesRawOffsetsRespectsSelectionAndHandlesMissingTotals() async throws {
        let api = client()
        plex([movie()], offset: 0, total: 2, library: "1")
        plex([movie(8)], offset: 1, total: 2, library: "1")
        let result = try await api.libraryCatalog(libraryID: "1")
        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.items.map(\.id), ["7", "8"])
        XCTAssertEqual(try Stub.requests.map { try query($0)["X-Plex-Container-Start"] }, ["0", "1"])
        XCTAssertTrue(Stub.requests.allSatisfy { $0.url?.path == "/reverse/proxy/library/sections/1/all" })
        XCTAssertEqual(try query(Stub.requests[0])["X-Plex-Container-Size"], "60")
        plex([movie()], offset: 0)
        plex([movie(8)], offset: 1)
        plex([], offset: 2)
        let withoutTotal = try await api.libraryCatalog(libraryID: "2")
        XCTAssertEqual(withoutTotal, result)
        do { _ = try await api.libraryCatalog(libraryID: "3"); XCTFail("Unselected section queried") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidScope) }
        XCTAssertEqual(Stub.requests.count, 5)
        plex([movie()], offset: 0, total: 1, library: "2")
        do { _ = try await api.libraryCatalog(libraryID: "1"); XCTFail("Wrong section accepted") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidScope) }
    }

    func testPlexPaginationUsesResponseHeadersAndRejectsConflictingBody() async throws {
        let api = client()
        for index in 0...1 {
            Stub.enqueue(["MediaContainer": ["size": 1, "Metadata": [movie(index + 7)]]],
                         headers: ["X-Plex-Container-Start": String(index), "X-Plex-Container-Total-Size": "2"])
        }
        let rows = try await api.libraryCatalog(libraryID: "1")
        XCTAssertEqual(rows.items.map(\.id), ["7", "8"])
        XCTAssertTrue(rows.isComplete)
        for headers in [["X-Plex-Container-Start": "3"], ["X-Plex-Container-Total-Size": "2"],
                        ["X-Plex-Container-Start": "bad"]] {
            Stub.enqueue(["MediaContainer": ["size": 1, "offset": 0, "totalSize": 1, "Metadata": [movie()]]], headers: headers)
            do { _ = try await api.libraryCatalog(libraryID: "1"); XCTFail("Inconsistent page accepted") }
            catch { XCTAssertEqual(error as? LibraryCatalogError, .invalidPage) }
        }
    }

    func testUnpagedHundredEpisodesAndRewatchUseTheCorrectEpisode() async throws {
        let episodes: [[String: Any]] = (1...100).map { index in
            var row: [String: Any] = ["ratingKey": String(1000 + index), "title": "Episode \(index)", "type": "episode",
                                      "parentRatingKey": "66", "grandparentRatingKey": "55", "index": index, "parentIndex": 1]
            if index == 1 { row["viewCount"] = 2; row["viewOffset"] = 90000 }
            return row
        }
        plex(episodes)
        let items = try await client().episodes(seriesID: "55")
        XCTAssertEqual(items.count, 100)
        XCTAssertEqual(Stub.requests.count, 1)
        let first = try XCTUnwrap(items.first)
        XCTAssertTrue(first.userData.played)
        XCTAssertEqual(first.userData.resumePositionTicks, 900_000_000)
        let sequence = EpisodeSequence(seriesID: "55", episodes: items, seasons: [])
        XCTAssertEqual(sequence.resumeCandidate?.id, first.id)
        let watched = MediaUserData(playbackPositionTicks: 1000, played: true)
        XCTAssertEqual(watched.resumePositionTicks, 0, "MediaBrowser played flags still override stale offsets")
    }

    func testPlexCannotPlayReassignedEpisodeOrConflictingLibraryEvenIfBothLibrariesAreEnabled() async throws {
        let api = client()
        var selected = MediaItem(id: "7", name: "ep", type: "Episode")
        selected.seriesID = "55"; selected.seasonID = "66"; selected.indexNumber = 2
        var row = movie()
        row["type"] = "episode"; row["parentRatingKey"] = "44"; row["grandparentRatingKey"] = "33"
        plex([row])
        do { _ = try await api.playbackPlan(item: selected, mediaSourceID: "20"); XCTFail("Wrong show") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidResponse) }
        row["parentRatingKey"] = "66"; row["grandparentRatingKey"] = "55"; row["index"] = 3
        plex([row])
        do { _ = try await api.playbackPlan(item: selected); XCTFail("Wrong number") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidResponse) }
        row["librarySectionID"] = "2"
        plex([row], library: "1")
        do { _ = try await api.item(id: "7"); XCTFail("Conflicting library") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidScope) }
    }

    func testPlexReflectedTokenDoesNotEnterTheSavedConnection() async throws {
        Stub.enqueue(["MediaContainer": ["machineIdentifier": machine, "friendlyName": "Plex " + serverToken]])
        let result = try await MediaServerClient.authenticate(kind: .plex, address: endpoint.absoluteString,
            username: "", password: serverToken, deviceID: device, session: session)
        XCTAssertEqual(result.connection.name, endpoint.host)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result.connection), as: UTF8.self).contains(serverToken))
        Stub.enqueue(["MediaContainer": ["machineIdentifier": machine + serverToken]])
        do {
            _ = try await MediaServerClient.authenticate(kind: .plex, address: endpoint.absoluteString,
                username: "", password: serverToken, deviceID: device, session: session)
            XCTFail("Reflected credential in an identifier")
        } catch { XCTAssertEqual(error as? MediaServerError, .wrongServerKind) }
    }

    func testPlexChangedTotalDuplicateOffsetAndOversizedPageCannotCompleteCatalog() async throws {
        let api = client()
        plex([movie()], offset: 0, total: 2)
        plex([movie(8)], offset: 1, total: 3)
        do { _ = try await api.libraryCatalog(libraryID: "1"); XCTFail("Changed total accepted") }
        catch { XCTAssertEqual(error as? LibraryCatalogError, .changedDuringLoading) }
        plex([movie()], offset: 0, total: 2)
        plex([movie()], offset: 1, total: 2)
        do { _ = try await api.libraryCatalog(libraryID: "1"); XCTFail("Duplicate accepted") }
        catch { XCTAssertEqual(error as? LibraryCatalogError, .invalidPage) }
        plex([movie()], offset: 1, total: 2)
        do { _ = try await api.libraryCatalog(libraryID: "1"); XCTFail("Bad offset accepted") }
        catch { XCTAssertEqual(error as? LibraryCatalogError, .invalidPage) }
        plex([movie()], offset: 0, total: 2)
        do { _ = try await api.libraryCatalog(libraryID: "1", maximumItems: 1); XCTFail("Limit ignored") }
        catch { XCTAssertEqual(error as? LibraryCatalogError, .tooLarge) }
    }

    func testPlexSeriesChildrenAndResumeKeepEpisodeAndSectionIdentity() async throws {
        let api = client()
        let season: [String: Any] = ["type": "season", "ratingKey": "10", "title": "第一季", "index": 1, "parentRatingKey": "9"]
        var episode: [String: Any] = ["type": "episode", "ratingKey": "11", "title": "第一集", "index": 1,
            "parentRatingKey": "10", "grandparentRatingKey": "9", "parentIndex": 1, "viewOffset": 1_250]
        plex([season]); plex([episode]); plex([episode])
        let seasons = try await api.seasons(seriesID: "9")
        let full = try await api.episodes(seriesID: "9")
        let scoped = try await api.episodes(seriesID: "9", seasonID: "10")
        XCTAssertEqual(full, scoped)
        XCTAssertEqual(EpisodeSequence(seriesID: "9", episodes: full, seasons: seasons).resumeCandidate?.id, "11")
        XCTAssertEqual(Stub.requests.map { $0.url?.path }, ["/reverse/proxy/library/metadata/9/children",
            "/reverse/proxy/library/metadata/9/allLeaves", "/reverse/proxy/library/metadata/10/children"])
        var next = episode
        next["viewOffset"] = nil; next["ratingKey"] = "12"
        plex([episode, next], library: "2")
        let resume = try await api.completeResumeItems(libraryIDs: ["2"])
        XCTAssertEqual(resume.map(\.id), ["11"])
        XCTAssertEqual(Stub.requests.last?.url?.path, "/reverse/proxy/hubs/sections/2/continueWatching/items")
        episode["librarySectionID"] = "1"
        plex([episode], library: "2")
        do { _ = try await api.resumeItems(libraryIDs: ["2"]); XCTFail("Wrong section accepted") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidScope) }
        episode["grandparentRatingKey"] = "8"
        plex([episode])
        do { _ = try await api.episodes(seriesID: "9"); XCTFail("Wrong series accepted") }
        catch { XCTAssertEqual(error as? MediaServerError, .invalidResponse) }
    }

    func testPlexPlaybackRefreshesTheSelectedEditionAndReportsMilliseconds() async throws {
        let api = client()
        let item = MediaItem(id: "7", name: "电影", type: "Movie")
        var detail = movie()
        var versions = try XCTUnwrap(detail["Media"] as? [[String: Any]])
        versions.insert(["id": 14, "container": "mp4", "videoCodec": "h264", "audioCodec": "aac",
                         "Part": [["id": 19, "key": "/library/parts/19/132/file.mp4"]]], at: 0)
        detail["Media"] = versions
        plex([detail])
        let plan = try await api.playbackPlan(item: item, mediaSourceID: "20", startTicks: 25_000_000, capability: .localDecoder)
        XCTAssertEqual(plan.url.absoluteString, "https://pms.example.test/reverse/proxy/library/parts/41/123/file.mp4")
        XCTAssertEqual(plan.mediaSourceID, "20")
        XCTAssertEqual(plan.externalSubtitles.first?.requestURL.path, "/reverse/proxy/library/streams/61")
        XCTAssertEqual(plan.resumeTicks, 25_000_000)
        XCTAssertEqual(plan.method, .directPlay)
        for _ in 0..<3 { Stub.enqueue([:], status: 204) }
        let reporter = PlaybackReporter(client: api, plan: plan)
        try await reporter.start(positionTicks: plan.resumeTicks)
        try await reporter.progress(positionTicks: 45_000_000, isPaused: true)
        try await reporter.stop(positionTicks: 59_000_000)
        let reports = Stub.requests.dropFirst()
        XCTAssertTrue(reports.allSatisfy { $0.url?.path == "/reverse/proxy/:/timeline" && $0.httpMethod == "POST" })
        XCTAssertEqual(try reports.map { try query($0)["state"] }, ["playing", "paused", "stopped"])
        XCTAssertEqual(try reports.map { try query($0)["time"] }, ["2500", "4500", "5900"])
        for report in reports {
            let params = try query(report)
            XCTAssertEqual(params["duration"], "60000")
            XCTAssertEqual(params["key"], "/library/metadata/7")
            XCTAssertEqual(params["ratingKey"], "7")
            XCTAssertEqual(params["X-Plex-Session-Identifier"], plan.playSessionID)
            XCTAssertFalse(report.url!.absoluteString.contains(serverToken))
        }
        plex([detail])
        do { _ = try await api.playbackPlan(item: item, mediaSourceID: "other"); XCTFail("Substituted an unavailable edition") }
        catch { XCTAssertEqual(error as? MediaServerError, .directPlayUnavailable) }
    }

    func testPlexRejectsUntrustedPartAndArtworkRoutesWithoutFollowingURLs() async throws {
        let api = client()
        let item = MediaItem(id: "7", name: "电影", type: "Movie")
        for key in ["https://outside.example/file.mp4", "/library/parts/41/123/file.m3u8",
                    "/library/parts/41/123/file.mp4?token=stale", "/library/parts/41/123/file.mp4\n", "/:/scrobble"] {
            plex([movie(partKey: key)])
            do { _ = try await api.playbackPlan(item: item); XCTFail("Unsafe part key accepted") }
            catch { XCTAssertEqual(error as? MediaServerError, .externalStream) }
        }
        XCTAssertNil(api.imageURL(source: .init(itemID: "7", type: .primary, tag: "https://outside.example/cover.jpg")))
        plex([movie()])
        let full = try await api.item(id: "7")
        Stub.enqueue(["served": true])
        let data = try await api.imageData(item: full)
        XCTAssertNotNil(data)
        let call = try XCTUnwrap(Stub.requests.last)
        XCTAssertEqual(call.url?.path, "/reverse/proxy/library/metadata/7/thumb/100")
        XCTAssertEqual(call.value(forHTTPHeaderField: "X-Plex-Token"), serverToken)
        XCTAssertTrue(Stub.requests.allSatisfy { $0.url?.host == "pms.example.test" })
    }

    func testPlexPlayedUsesReadbackAndDoesNotTreatUserRatingAsFavorite() async throws {
        let api = client()
        let item = MediaItem(id: "7", name: "电影", type: "Movie")
        do { _ = try await api.setFavorite(item: item, isFavorite: true); XCTFail("Rating write allowed") }
        catch { XCTAssertEqual(error as? MediaUserStateError, .unsupportedAction) }
        XCTAssertTrue(Stub.requests.isEmpty)
        var watched = movie()
        watched["viewCount"] = 1
        Stub.enqueue([:], status: 204); plex([watched])
        let result = try await api.setPlayed(item: item, played: true)
        XCTAssertTrue(result.userData.played)
        XCTAssertFalse(result.userData.isFavoriteKnown)
        XCTAssertEqual(Stub.requests.first?.url?.path, "/reverse/proxy/:/scrobble")
        XCTAssertEqual(Stub.requests.first?.httpMethod, "PUT")
        Stub.enqueue([:], status: 204); plex([watched])
        do { _ = try await api.setPlayed(item: item, played: false); XCTFail("Unconfirmed write reported as saved") }
        catch { XCTAssertEqual(error as? MediaUserStateError, .outcomeUncertain) }
        XCTAssertEqual(Stub.requests[2].url?.path, "/reverse/proxy/:/unscrobble")
    }
}
