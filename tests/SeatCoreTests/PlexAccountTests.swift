import Foundation
import XCTest
@testable import SeatCore

final class PlexAccountTests: XCTestCase {
    private var session: URLSession!
    private var api: PlexAccountClient!
    private let deviceID = "seat-test-device"
    private let pinResponse: [String: Any] = ["id": 18, "code": "fixture-code", "expiresIn": 300]
    private let claimed: [String: Any] = ["id": 18, "code": "fixture-code", "authToken": "account-secret"]
    private let account: [String: Any] = ["id": 42, "username": "viewer", "email": "private@example.test"]

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MediaServerResponseProtocol.self]
        session = URLSession(configuration: configuration)
        api = PlexAccountClient(deviceID: deviceID, session: session)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        MediaServerResponseProtocol.reset()
        super.tearDown()
    }

    func testStrongPINUsesOfficialBrowserFragmentAndNoSessionCredential() async throws {
        let code = "fixture+code&forwardUrl=unsafe"
        MediaServerResponseProtocol.enqueue(["id": 18, "code": code, "clientIdentifier": deviceID, "expiresIn": 300], status: 201)
        let pin = try await api.requestPin()
        let call = try XCTUnwrap(MediaServerResponseProtocol.requests.first)
        XCTAssertEqual(call.url?.absoluteString, "https://plex.tv/api/v2/pins?strong=true")
        XCTAssertEqual(call.httpMethod, "POST")
        XCTAssertNil(call.value(forHTTPHeaderField: "X-Plex-Token"))
        XCTAssertEqual(pin.id, 18)
        XCTAssertEqual(pin.code, code)
        XCTAssertEqual(pin.expiresAt.timeIntervalSinceNow, 300, accuracy: 2)
        XCTAssertFalse(String(describing: pin).contains("fixture"))
        let url = try XCTUnwrap(URLComponents(url: pin.authorizationURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "app.plex.tv")
        XCTAssertEqual(url.path, "/auth")
        XCTAssertNil(url.query)
        let fragment = try XCTUnwrap(url.percentEncodedFragment)
        XCTAssertTrue(fragment.hasPrefix("?"))
        XCTAssertTrue(fragment.contains("%2B"))
        var params = URLComponents()
        params.percentEncodedQuery = String(fragment.dropFirst())
        XCTAssertEqual(params.queryItems, [
            URLQueryItem(name: "clientID", value: deviceID),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "context[device][product]", value: "Seat")
        ])
    }

    func testPendingPINPollsThenDiscoversOnlyDirectServersWithPerServerCredentials() async throws {
        let direct: [[String: Any]] = [
            ["uri": "http://192.168.0.25:32400", "local": true],
            ["uri": "https://remote.example.test:32401/plex/", "local": false],
            ["uri": "https://local.example.test:32400", "local": true],
            ["uri": "https://local.example.test:32400/", "local": true],
            ["uri": "https://relay.example.test", "relay": true],
            ["uri": "http://[fd12::50]:32400", "local": true],
            ["uri": 42]
        ]
        let shared: [String: Any] = [
            "name": "  Shared  ", "provides": "player, server", "accessToken": "server-secret",
            "clientIdentifier": "machine-1", "ownerId": 888, "relay": true, "connections": direct
        ]
        let noAccess: [String: Any] = ["clientIdentifier": "other", "provides": "server", "connections": direct]
        let player: [String: Any] = [
            "clientIdentifier": "player", "provides": "player,notserver", "accessToken": "ignore", "connections": direct
        ]
        let secure: [String: Any] = [
            "clientIdentifier": "machine-2", "provides": "server", "accessToken": "different-token",
            "httpsRequired": true, "connections": direct
        ]
        MediaServerResponseProtocol.enqueue(pinResponse)
        MediaServerResponseProtocol.enqueue(["id": 18, "authToken": NSNull()])
        MediaServerResponseProtocol.enqueue(claimed)
        MediaServerResponseProtocol.enqueue(account)
        MediaServerResponseProtocol.enqueue([player, shared, noAccess, shared, secure, ["unrelated": true]])
        let pin = try await api.requestPin()
        let resources = try await api.waitForServers(pin: pin)
        XCTAssertEqual(resources.map(\.identifier), ["machine-1", "machine-2"])
        let first = try XCTUnwrap(resources.first)
        XCTAssertEqual(first.name, "Shared")
        XCTAssertEqual(first.accountID, "42")
        XCTAssertEqual(first.accountName, "viewer")
        XCTAssertEqual(first.accessToken, "server-secret")
        XCTAssertFalse(String(describing: first).contains("secret"))
        XCTAssertEqual(first.connections.map(\.absoluteString), [
            "https://local.example.test:32400", "https://remote.example.test:32401/plex",
            "http://192.168.0.25:32400", "http://[fd12::50]:32400"
        ])
        XCTAssertEqual(resources.last?.connections, Array(first.connections.prefix(2)))
        let requests = MediaServerResponseProtocol.requests
        XCTAssertEqual(requests.compactMap { $0.url?.path }, [
            "/api/v2/pins", "/api/v2/pins/18", "/api/v2/pins/18", "/api/v2/user", "/api/v2/resources"
        ])
        XCTAssertEqual(requests.compactMap { $0.url?.host }, Array(repeating: "plex.tv", count: 4) + ["clients.plex.tv"])
        XCTAssertEqual(requests.compactMap { $0.httpMethod }, ["POST", "GET", "GET", "GET", "GET"])
        for (index, request) in requests.enumerated() {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), deviceID)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Product"), "Seat")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), index < 3 ? nil : "account-secret")
            XCTAssertFalse(request.url!.absoluteString.contains("secret"))
            XCTAssertEqual(request.url?.scheme, "https")
        }
    }

    func testUnsafeConnectionAndMissingCredentialNeverFallBackToCloudToken() async throws {
        var routes = [
            "http://remote.example.test:32400", "http://8.8.8.8", "http://127.0.0.1", "http://169.254.169.254",
            "http://[fc::1]", "https://name:password@example.test", "https://example.test?auth=1",
            "https://example.test/#secret", "https://example.test:65536", "https://example.test/%2e%2e/secret",
            "https://example.test/account-secret", "https://example.test/%73erver-secret",
            "https://example.test/%5csecret", "ftp://example.test", "file:///tmp/movie"
        ].map { ["uri": $0, "local": true] as [String: Any] }
        routes.append(["uri": "http://192.168.0.25", "local": false])
        routes.append(["uri": "https://relay.example.test", "relay": true])
        let safe = [["uri": "https://media.example.test"]]
        let resources: [[String: Any]] = [
            ["provides": "server", "clientIdentifier": "unsafe", "accessToken": "server-secret", "connections": routes],
            ["provides": "server", "clientIdentifier": "missing", "connections": safe],
            ["provides": "server", "clientIdentifier": "empty", "accessToken": "", "connections": safe],
            ["provides": "server", "clientIdentifier": "bad", "accessToken": "bad\r\nvalue", "connections": safe]
        ]
        MediaServerResponseProtocol.enqueue(pinResponse)
        MediaServerResponseProtocol.enqueue(claimed)
        MediaServerResponseProtocol.enqueue(account)
        MediaServerResponseProtocol.enqueue(resources)
        let pin = try await api.requestPin()
        let result = try await api.waitForServers(pin: pin)
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(MediaServerResponseProtocol.requests.count, 4)
    }

    func testExpiredMismatchedAndDeniedPinsFailClosedWithSafeMessages() async throws {
        for response in [
            ["id": 18, "code": "fixture", "expiresAt": "2000-01-01T00:00:00.000Z"],
            ["id": 18, "code": "fixture", "expiresIn": 0]
        ] as [[String: Any]] {
            MediaServerResponseProtocol.enqueue(response)
            do { _ = try await api.requestPin(); XCTFail("Expired PIN accepted") }
            catch { XCTAssertEqual(error as? PlexAccountError, .expired) }
        }

        let failures: [(Int, [String: Any], PlexAccountError)] = [
            (403, ["message": "private-message"], .denied),
            (404, [:], .expired), (410, [:], .expired), (429, [:], .rateLimited),
            (200, ["id": 18, "authToken": NSNull(), "expiresIn": 0], .expired),
            (200, ["id": 19, "authToken": "private-token"], .invalidResponse),
            (200, ["id": 18, "code": "wrong", "authToken": "private-token"], .invalidResponse),
            (200, ["id": 18, "clientIdentifier": "wrong", "authToken": "private-token"], .invalidResponse),
            (200, ["id": 18, "authToken": "private\r\nheader"], .invalidResponse)
        ]
        for (status, body, expected) in failures {
            MediaServerResponseProtocol.enqueue(pinResponse)
            MediaServerResponseProtocol.enqueue(body, status: status)
            let pin = try await api.requestPin()
            do { _ = try await api.waitForServers(pin: pin); XCTFail("Failed PIN accepted") }
            catch {
                XCTAssertEqual(error as? PlexAccountError, expected)
                XCTAssertFalse(error.localizedDescription.contains("private"))
            }
        }
        XCTAssertFalse(MediaServerResponseProtocol.requests.contains { $0.url?.path == "/api/v2/user" })
    }

    func testPINIsBoundToTheRequestingDeviceAndRequiresAViewerIdentity() async throws {
        MediaServerResponseProtocol.enqueue(pinResponse)
        let pin = try await api.requestPin()
        let other = PlexAccountClient(deviceID: "another-device", session: session)
        do { _ = try await other.waitForServers(pin: pin); XCTFail("PIN accepted on a different device") }
        catch { XCTAssertEqual(error as? PlexAccountError, .invalidResponse) }
        XCTAssertEqual(MediaServerResponseProtocol.requests.count, 1)

        MediaServerResponseProtocol.enqueue(claimed)
        MediaServerResponseProtocol.enqueue(["username": "viewer", "authToken": "account-secret"])
        do { _ = try await api.waitForServers(pin: pin); XCTFail("Missing viewer ID accepted") }
        catch {
            XCTAssertEqual(error as? PlexAccountError, .invalidResponse)
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }
        XCTAssertEqual(MediaServerResponseProtocol.requests.count, 3)
        XCTAssertEqual(MediaServerResponseProtocol.requests.last?.url?.path, "/api/v2/user")
    }

    func testCloudRedirectIsRejectedBeforeAnyServerRequest() async throws {
        MediaServerResponseProtocol.enqueue(pinResponse)
        MediaServerResponseProtocol.enqueue(claimed)
        MediaServerResponseProtocol.enqueue(account)
        MediaServerResponseProtocol.enqueue(["private": "account-secret"], status: 302,
                                    headers: ["Location": "https://unexpected.example.test"])
        let pin = try await api.requestPin()
        do { _ = try await api.waitForServers(pin: pin); XCTFail("Redirect accepted") }
        catch {
            XCTAssertEqual(error as? PlexAccountError, .unavailable)
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }
        XCTAssertEqual(MediaServerResponseProtocol.requests.count, 4)
        XCTAssertEqual(MediaServerResponseProtocol.requests.last?.url?.host, "clients.plex.tv")
    }

    func testCancellationStopsPollingAndPreventsAccountLookup() async throws {
        let polling = expectation(description: "First pending poll")
        MediaServerResponseProtocol.enqueue(pinResponse)
        MediaServerResponseProtocol.enqueue(["id": 18, "authToken": NSNull()], onRequest: { polling.fulfill() })
        let pin = try await api.requestPin()
        let task = Task { try await api.waitForServers(pin: pin) }
        await fulfillment(of: [polling], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation ignored") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(MediaServerResponseProtocol.requests.count, 2)
    }
}
