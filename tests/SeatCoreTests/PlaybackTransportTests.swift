import Foundation
import Network
import XCTest
@testable import SeatCore

final class PlaybackTransportTests: XCTestCase {
    private let source = URL(string: "https://example.kinoflow.cn/emby/Videos/42/stream?Static=true&api_key=origin-only-secret")!
    private let tokenHeaders = ["X-Emby-Token": "header-only-secret", "Authorization": "MediaBrowser Token=\"header-only-secret\""]

    private func redirect(_ location: String, status: Int = 302, from: URL? = nil) -> URL? {
        let from = from ?? source
        let response = HTTPURLResponse(url: from, statusCode: status, httpVersion: nil, headerFields: ["Location": location])!
        return KinoFlowRedirect.target(response: response, sourceURL: from, headers: tokenHeaders)
    }

    func testKinoFlowRequiresAnExactOfficialHTTPSHostForCredentials() throws {
        for valid in ["https://kinoflow.cn/emby", "https://EXAMPLE.kinoflow.cn:443/emby"] {
            XCTAssertTrue(KinoFlowRedirect.acceptsServer(try XCTUnwrap(URL(string: valid))), valid)
        }
        for invalid in [
            "http://example.kinoflow.cn/emby", "https://example.kinoflow.cn:8443/emby",
            "https://kinoflow.cn.other.test/emby", "https://notkinoflow.cn/emby", "https://user@kinoflow.cn/emby",
            "https://kinoflow.cn/emby?token=secret", "https://kinoflow.cn/#fragment", "https://127.0.0.1/emby",
            "https://example.kinoflow.cn:/emby", "https://example.kinoflow.cn:9999999999999999999999/emby",
            "https://a..kinoflow.cn/emby", "https://.kinoflow.cn/emby", "https://a.kinoflow.cn./emby"
        ] {
            XCTAssertFalse(KinoFlowRedirect.acceptsServer(try XCTUnwrap(URL(string: invalid))), invalid)
        }
    }

    func testKinoFlowSignedDownloadURLSurvivesWithoutForwardingServerCredentials() throws {
        for host in ["cdnfhnfile.115cdn.net", "vip.123pan.cn", "hwbj02-httpdown.guangyacdn.com",
                     "download-cdn.123pan.cn", "edge.pd1.123pan.cn"] {
            let signed = "https://\(host)/download/file%20name%20100%25.mkv?sig=A%2fb%2FC%2B+D%3D&ts=42&ts=43"
            let download = try XCTUnwrap(redirect(signed))
            XCTAssertEqual(download.absoluteString, signed)
            for method in ["GET", "HEAD"] {
                let incoming = PlaybackRelayRequest(method: method, path: "/capability", range: "bytes=8-31", isPreview: false)
                let outgoing = incoming.upstream(url: download, sourceURL: source, headers: tokenHeaders, asManifest: false)
                XCTAssertEqual(outgoing.url?.absoluteString, signed)
                XCTAssertEqual(outgoing.httpMethod, method)
                XCTAssertEqual(outgoing.allHTTPHeaderFields, ["Range": "bytes=8-31", "Accept-Encoding": "identity"])
            }
        }
    }

    func testKinoFlowRejectsOtherOriginsHopsPlaylistsAndReflectedSecrets() throws {
        let allowed = "https://cdnfhnfile.115cdn.net/download/movie.mkv"
        for status in [200, 301, 303, 307, 308] {
            XCTAssertNil(redirect(allowed, status: status))
        }
        for sender in ["https://media.other.test/movie", "https://vip.123pan.cn/first", "http://127.0.0.1/movie"] {
            XCTAssertNil(redirect(allowed, from: try XCTUnwrap(URL(string: sender))))
        }
        let mismatch = HTTPURLResponse(url: source.appendingPathComponent("other"), statusCode: 302, httpVersion: nil,
                                       headerFields: ["Location": allowed])!
        XCTAssertNil(KinoFlowRedirect.target(response: mismatch, sourceURL: source, headers: tokenHeaders))
        for invalid in [
            "http://cdnfhnfile.115cdn.net/video", "//vip.123pan.cn/video", "/video", "https://127.0.0.1/video",
            "https://[::1]/video", "https://10.0.0.2/video", "https://example.local/video", "https://evil.test/video",
            "https://vip.123pan.cn.evil.test/video", "https://evilvip.123pan.cn/video", "https://notguangyacdn.com/video",
            "https://vip.123pan.cn@evil.test/video", "https://admin@vip.123pan.cn/video", "https://vip.123pan.cn:8443/video",
            "https://vip.123pan.cn/video.m3u8", "https://vip.123pan.cn/video%2Empd", allowed + "#fragment",
            "https://vip.123pan.cn/video.m3u8;v=1", "https://vip.123pan.cn:9999999999999999999999/video",
            "https://vip.123pan.cn/video.M3U8%2Findex", allowed + "?sig=%FFheader%2Donly%2Dsecret",
            allowed + "?api_KEY=value", allowed + "?x-Emby-token=value", allowed + "?X-Plex-Token=value",
            allowed + "?sig=origin-only-secret", allowed + "?sig=header-only-secret", allowed + "?sig=header%252Donly%2Dsecret",
            allowed + "/origin%2Donly%2Dsecret", allowed + "?sig=%0Avalue", allowed + "?sig=%5Cvalue",
            allowed + "?sig=" + String(repeating: "x", count: 16_384)
        ] {
            XCTAssertNil(redirect(invalid), String(invalid.prefix(120)))
        }
        for invalid in ["application/dash+xml", "application/vnd.apple.mpegurl", "audio/x-mpegurl", "audio/x-scpls", "text/html"] {
            XCTAssertFalse(KinoFlowRedirect.acceptsMediaType(invalid))
        }
        for valid in ["video/mp4", "video/x-matroska", "application/octet-stream"] {
            XCTAssertTrue(KinoFlowRedirect.acceptsMediaType(valid))
        }
    }

    func testOnlyOriginalReceivesAuthAndTransportHeadersCannotBeOverridden() {
        let headers = tokenHeaders.merging([
            "X-Plex-Token": "plex-secret", "X-Plex-Client-Identifier": "fixture", "X-Plex-Bad": "evil\r\nX-Injected: 1",
            "Host": "other.test", "Cookie": "tracking", "Referer": "other.test", "Range": "bytes=0-"
        ]) { _, next in next }
        let incoming = PlaybackRelayRequest(method: "GET", path: "/capability", range: "bytes=10-", isPreview: false)
        let appRequest = incoming.upstream(url: source, sourceURL: source, headers: headers, asManifest: false)
        XCTAssertEqual(appRequest.value(forHTTPHeaderField: "X-Plex-Token"), "plex-secret")
        XCTAssertEqual(appRequest.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), "fixture")
        XCTAssertEqual(appRequest.value(forHTTPHeaderField: "X-Emby-Token"), "header-only-secret")
        XCTAssertEqual(appRequest.value(forHTTPHeaderField: "Authorization"), tokenHeaders["Authorization"])
        XCTAssertEqual(appRequest.value(forHTTPHeaderField: "Range"), "bytes=10-")
        for header in ["Cookie", "Host", "Referer", "X-Plex-Bad", "X-Injected"] {
            XCTAssertNil(appRequest.value(forHTTPHeaderField: header))
        }
        let other = incoming.upstream(url: source.appendingPathComponent("other"), sourceURL: source,
                                      headers: headers, asManifest: false)
        XCTAssertEqual(other.allHTTPHeaderFields, ["Range": "bytes=10-", "Accept-Encoding": "identity"])
    }

    func testExplicitPlaybackVersionRejectsDuplicateIDsBeforeFilteringCandidates() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MediaServerResponseProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); MediaServerResponseProtocol.reset() }
        let movie = MediaItem(id: "movie", name: "Movie", type: "Movie")
        let selected: [String: Any] = [
            "Id": "cut-b", "Container": "mp4", "SupportsDirectPlay": true, "Protocol": "Http",
            "Path": "/emby/Videos/movie/original.mp4", "MediaStreams": [["Type": "Video", "Codec": "h264"]]
        ]
        var other = selected
        other["Id"] = "cut-a"
        other["Path"] = "/emby/Videos/movie/other.mp4"
        for kind in [ServerKind.emby, .jellyfin, .ugreen] {
            let connection = ServerConnection(kind: kind, name: kind.name, baseURL: URL(string: "https://media.test/emby")!,
                serverID: "server", userID: "viewer", username: "viewer")
            let api = MediaServerClient(connection: connection, token: "fixture", deviceID: "device", session: session)
            for requiresOpening in [false, true] {
                var duplicate = selected
                duplicate["Path"] = "/emby/Videos/movie/replacement.mp4"
                duplicate["RequiresOpening"] = requiresOpening
                let response: [String: Any] = ["PlaySessionId": "session", "MediaSources": [other, selected, duplicate]]
                MediaServerResponseProtocol.enqueue(response)
                do {
                    _ = try await api.playbackPlan(item: movie, mediaSourceID: "cut-b")
                    XCTFail("\(kind) accepted a duplicate selected ID, RequiresOpening=\(requiresOpening)")
                } catch { XCTAssertEqual(error as? MediaServerError, .invalidResponse) }

                // Duplicates elsewhere do not invalidate an unambiguous choice
                // or prevent an item with no declared edition from negotiating.
                for choice in ["cut-a", nil] {
                    MediaServerResponseProtocol.enqueue(response)
                    let plan = try await api.playbackPlan(item: movie, mediaSourceID: choice)
                    XCTAssertEqual(plan.mediaSourceID, "cut-a")
                }
            }
        }
    }

    func testPlexRelaySendsTokenOnlyUpstreamPreservesHeadAndRangesAndRefusesRedirects() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = expectation(description: "Synthetic upstream listening")
        let queue = DispatchQueue(label: "com.seat.test.playback-headers")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
            if case .failed(let error) = state { XCTFail("Upstream failed: \(error)"); ready.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Self.serve(connection)
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 4)
        let port = try XCTUnwrap(listener.port)
        let origin = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)"))
        let connection = ServerConnection(kind: .plex, name: "Fixture", baseURL: origin,
                                          serverID: "fixture-server", userID: "fixture-user", username: "fixture")
        let client = MediaServerClient(connection: connection, token: "fixture-only-plex", deviceID: "fixture-device")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for path in ["movie.mp4", "redirect"] {
            let plan = PlaybackPlan(itemID: "fixture", mediaSourceID: "original", playSessionID: "session",
                                    url: origin.appendingPathComponent(path), method: .directPlay, resumeTicks: 0)
            let relay = try client.playbackRelay(for: plan)
            let local = try await relay.start()
            XCTAssertNil(local.query)
            XCTAssertFalse(local.absoluteString.contains("fixture-only-plex"))
            for method in ["HEAD", "GET"] {
                var request = URLRequest(url: local, timeoutInterval: 5)
                request.httpMethod = method
                request.setValue("bytes=2-5", forHTTPHeaderField: "Range")
                request.setValue("forged", forHTTPHeaderField: "X-Plex-Token")
                let (data, rawResponse) = try await session.data(for: request)
                let response = try XCTUnwrap(rawResponse as? HTTPURLResponse)
                XCTAssertNil(response.value(forHTTPHeaderField: "X-Plex-Token"))
                XCTAssertNil(response.value(forHTTPHeaderField: "Location"))
                if path == "movie.mp4" {
                    XCTAssertEqual(response.statusCode, 206)
                    XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "bytes 2-5/8")
                    XCTAssertEqual(data, method == "HEAD" ? Data() : Data("2345".utf8))
                } else {
                    XCTAssertEqual(response.statusCode, 502)
                }
            }
            await relay.stop()
        }
    }

    private func kinoFlowRelay() throws -> PinnedPlaybackRelay {
        let server = try XCTUnwrap(URL(string: "https://example.kinoflow.cn/emby"))
        return PinnedPlaybackRelay(sourceURL: source, serverURL: server, certificatePin: nil, headers: tokenHeaders,
                                   allowsKinoFlowRedirect: true, upstreamConfiguration: {
            let localOnly = URLSessionConfiguration.ephemeral
            localOnly.protocolClasses = [MediaServerResponseProtocol.self]
            return localOnly
        })
    }

    func testKinoFlowPreviewKeepsItsRangeAndNeverForwardsPrivateHeaders() async throws {
        typealias Stub = MediaServerResponseProtocol
        defer { Stub.reset() }
        let signed = "https://fixture.115cdn.net/signed/movie.mp4?signature=a%2Fb%2Bz&expiry=10"
        let relay = try kinoFlowRelay()
        var request = URLRequest(url: try await relay.start(), timeoutInterval: 5)
        request.setValue("1", forHTTPHeaderField: "X-Seat-Preview")
        request.setValue("bytes=2-5", forHTTPHeaderField: "Range")
        for (status, interval, expected) in [(206, "bytes 2-5/8", 206), (206, "bytes 3-6/8", 502), (200, "bytes 0-3/4", 502)] {
            Stub.reset()
            Stub.enqueue(Data(), status: 302, headers: ["Location": signed])
            Stub.enqueue(Data("2345".utf8), status: status, headers: [
                "Content-Type": "video/mp4", "Content-Range": interval, "Content-Length": "4"
            ])
            let (body, result) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((result as? HTTPURLResponse)?.statusCode, expected)
            XCTAssertEqual(body, expected == 206 ? Data("2345".utf8) : Data())
            XCTAssertEqual(Stub.requests.map { $0.url?.absoluteString }, [source.absoluteString, signed])
            for upstream in Stub.requests {
                XCTAssertEqual(upstream.value(forHTTPHeaderField: "Range"), "bytes=2-5")
                XCTAssertNil(upstream.value(forHTTPHeaderField: "X-Seat-Preview"))
            }
            XCTAssertEqual(Stub.requests.first?.value(forHTTPHeaderField: "X-Emby-Token"), "header-only-secret")
            for name in ["X-Emby-Token", "X-Emby-Authorization", "Authorization", "Cookie", "Referer"] {
                XCTAssertNil(Stub.requests.last?.value(forHTTPHeaderField: name))
            }
        }
        await relay.stop()
    }

    func testKinoFlowRelayServesOneSignedHopWithoutCredentialLeakOrSecondRedirect() async throws {
        typealias Stub = MediaServerResponseProtocol
        defer { Stub.reset() }
        let signed = "https://fixture.115cdn.net/signed/movie.mp4?signature=a%2Fb%2Bz&expiry=10"
        let relay = try kinoFlowRelay()
        let url = try await relay.start()
        let player = URLSession(configuration: .ephemeral)
        defer { player.invalidateAndCancel() }
        let headers = ["Content-Type": "video/mp4", "Content-Range": "bytes 2-5/8", "Content-Length": "4"]
        for method in ["GET", "HEAD"] {
            Stub.reset()
            Stub.enqueue(Data(), status: 302, headers: ["Location": signed, "Set-Cookie": "sid=fixture; Secure"])
            Stub.enqueue(method == "HEAD" ? Data() : Data("2345".utf8), status: 206, headers: headers)
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = method
            request.setValue("bytes=2-5", forHTTPHeaderField: "Range")
            let (data, response) = try await player.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
            XCTAssertEqual(data, method == "HEAD" ? Data() : Data("2345".utf8))
            XCTAssertEqual(Stub.requests.map { $0.url?.absoluteString }, [source.absoluteString, signed])
            XCTAssertEqual(Stub.requests.first?.value(forHTTPHeaderField: "X-Emby-Token"), "header-only-secret")
            let download = try XCTUnwrap(Stub.requests.last)
            XCTAssertEqual(download.httpMethod, method)
            XCTAssertEqual(download.value(forHTTPHeaderField: "Range"), "bytes=2-5")
            for name in ["X-Emby-Token", "X-Emby-Authorization", "Authorization", "Cookie", "Referer"] {
                XCTAssertNil(download.value(forHTTPHeaderField: name))
            }
        }
        for status in [302, 200] {
            Stub.reset()
            Stub.enqueue(Data(), status: 302, headers: ["Location": signed])
            Stub.enqueue(Data(), status: status, headers: ["Location": signed, "Content-Type": "text/html"])
            let (_, response) = try await player.data(for: URLRequest(url: url, timeoutInterval: 5))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
            XCTAssertEqual(Stub.requests.count, 2)
        }
        await relay.stop()
    }

    func testFastUpstreamTransfersLargeRangesWithoutDroppingQueuedCallbacks() async throws {
        // On a fast LAN, URLSession may deliver a single callback larger than 1 MiB
        // or queue several callbacks before task.suspend() takes effect.
        let payload = Data(repeating: 0x7D, count: 8 * 1024 * 1024 + 1)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = expectation(description: "Fast local media server")
        let queue = DispatchQueue(label: "com.seat.test.playback-burst")
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, error in
                guard error == nil else { connection.cancel(); return }
                let headers = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\n" +
                    "Content-Range: bytes 1-\(payload.count)/\(payload.count + 1)\r\n" +
                    "Content-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(headers.utf8) + payload, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 4)
        let port = try XCTUnwrap(listener.port)
        let origin = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)"))
        let relay = PinnedPlaybackRelay(sourceURL: origin.appendingPathComponent("file.mp4"), serverURL: origin,
                                        certificatePin: nil, headers: ["X-Plex-Token": "fixture"], allowsKinoFlowRedirect: false)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: try await relay.start(), timeoutInterval: 10)
        request.setValue("bytes=1-", forHTTPHeaderField: "Range")
        do {
            for _ in 0..<3 {
                let (data, response) = try await session.data(for: request)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
                XCTAssertEqual(data.count, payload.count)
                XCTAssertTrue(data == payload)
            }
        } catch {
            await relay.stop()
            throw error
        }
        await relay.stop()
    }

    private static func serve(_ connection: NWConnection, accumulated: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { fragment, _, complete, error in
            guard error == nil, let fragment, accumulated.count + fragment.count <= 16_384 else { connection.cancel(); return }
            let data = accumulated + fragment
            let request = String(decoding: data, as: UTF8.self).lowercased()
            guard request.contains("\r\n\r\n") else {
                if complete { connection.cancel() } else { serve(connection, accumulated: data) }
                return
            }
            let response: String
            if !request.contains("\r\nx-plex-token: fixture-only-plex\r\n") ||
                !request.contains("\r\nx-plex-client-identifier: fixture-device\r\n") ||
                !request.contains("\r\nrange: bytes=2-5\r\n") {
                response = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"
            } else if request.contains(" /redirect ") {
                response = "HTTP/1.1 302 Found\r\nLocation: /movie.mp4\r\nContent-Length: 0\r\n\r\n"
            } else {
                response = "HTTP/1.1 206 Partial Content\r\nX-Plex-Token: fixture-only-plex\r\nContent-Type: video/mp4\r\nContent-Range: bytes 2-5/8\r\nContent-Length: 4\r\n\r\n" + (request.hasPrefix("head ") ? "" : "2345")
            }
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
