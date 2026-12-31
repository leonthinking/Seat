import AppKit
import Darwin
import Network
import XCTest
import SeatPlayback
@testable import SeatCore
@testable import SeatApp

/// Only the loopback interface is reachable. A decoder must prove reuse with the
/// *upstream* ranges it causes, independent of any preload status in the UI.
final class EpisodeOrigin: @unchecked Sendable {
    enum Behavior {
        case normal, ignoreRange, malformedRange, playlist, disguisedPlaylist, redirect, stall, hugeResponse, partialStall
        case replaced, changedETag, unauthorized, wrongEpisode, renumbered, ambiguous, transcodeOnly
        case noValidator, weakOnly, changedHead, bothTags, shiftedRange, partialAsFull, slowStart
    }
    private let queue = DispatchQueue(label: "seat.tests.episode-origin")
    private let listener: NWListener
    private var clients = [UUID: NWConnection]()
    private var log = [String]()
    private var cancelledReads = 0
    private var forwardedMarkers = 0
    private var behavior = Behavior.normal
    private var startup: CheckedContinuation<URL, Error>?
    var requests: [String] { queue.sync { log } }
    var cancellations: Int { queue.sync { cancelledReads } }
    var leakedPreviewHeaders: Int { queue.sync { forwardedMarkers } }
    func serve(_ value: Behavior) { queue.sync { behavior = value } }
    let media: Data
    let current: MediaItem
    let next: MediaItem
    let sequence: EpisodeSequence
    private(set) var connection: ServerConnection!
    var client: MediaServerClient { MediaServerClient(connection: connection, token: "test-only", deviceID: "fixture") }
    var count: Int { min(media.count / 2, connection.kind == .jellyfin ? 64 * 1_024 : 512 * 1_024) }
    var offset: Int { count - min(count / 4, 16_384) }
    var replacement: Data { Data(repeating: 17, count: media.count) }
    var changedHead: Data {
        var changed = media
        changed[12] ^= 1
        return changed
    }

    init(media: Data? = nil, kind: ServerKind = .jellyfin) async throws {
        self.media = media ?? Data([0, 0, 0, 24] + Array("ftyp".utf8)) + Data(repeating: 3, count: 1_200_000)
        current = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"e1","Type":"Episode","SeriesId":"show","ParentIndexNumber":1,"IndexNumber":1}"#.utf8))
        next = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"e2","Type":"Episode","SeriesId":"show","ParentIndexNumber":1,"IndexNumber":2}"#.utf8))
        sequence = EpisodeSequence(seriesID: "show", episodes: [next, current])
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let url = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            startup = continuation
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, let startup = self.startup else { return }
                switch state {
                case .ready:
                    self.startup = nil
                    startup.resume(returning: URL(string: "http://127.0.0.1:\(self.listener.port!.rawValue)/base")!)
                case .failed(let error):
                    self.startup = nil
                    startup.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] socket in
                guard let self else { socket.cancel(); return }
                let id = UUID()
                self.clients[id] = socket
                socket.start(queue: self.queue)
                self.read(socket, id: id, received: Data())
            }
            listener.start(queue: queue)
        }
        connection = ServerConnection(kind: kind, name: "fixture", baseURL: url, serverID: "test", userID: "u", username: "fixture")
    }

    func stop() {
        queue.sync {
            listener.cancel()
            for socket in clients.values { socket.cancel() }
            clients.removeAll()
        }
    }

    // Send one second of the 2 Mbps fixture for probing, then approximately
    // 0.8 Mbps until the test restores bandwidth. Keep the same range open.
    private func sendSlowly(_ packet: Data, from start: Int, to socket: NWConnection, id: UUID) {
        guard clients[id] != nil else { return }
        let amount = start == 0 ? 256 * 1024 : 10 * 1024
        let end = behavior == .slowStart ? min(packet.count, start + amount) : packet.count
        socket.send(content: packet.subdata(in: start..<end), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            guard error == nil, end < packet.count else {
                socket.cancel()
                self.clients.removeValue(forKey: id)
                return
            }
            self.queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.sendSlowly(packet, from: end, to: socket, id: id)
            }
        })
    }

    private func read(_ socket: NWConnection, id: UUID, received: Data) {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, done, error in
            guard let self else { return }
            guard let data, error == nil else { socket.cancel(); return }
            let bytes = received + data
            let raw = String(decoding: bytes, as: UTF8.self)
            func header(_ name: String) -> String? {
                raw.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix(name + ": ") }).map { String($0.dropFirst(name.count + 2)) }
            }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8))?.upperBound,
                  bytes.count >= end + (Int(header("content-length") ?? "") ?? 0) else {
                if !done && bytes.count < 65_536 { self.read(socket, id: id, received: bytes) }
                else { socket.cancel() }
                return
            }
            let parts = raw.split(separator: " ")
            let method = String(parts[0])
            let path = URLComponents(string: String(parts[1]))!
            let range = header("range")
            if header("x-seat-preview") != nil { self.forwardedMarkers += 1 }
            let query = Dictionary(uniqueKeysWithValues: (path.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            let playing = query["PlaySessionId"] == "real-session"
            self.log.append("\(method) \(path.path) \(range ?? "-") \(playing ? "playing" : "unclaimed")")
            func send(_ code: Int, _ body: Data, type: String = "application/json", extra: String = "") {
                var packet = Data("HTTP/1.1 \(code) Test\r\nConnection: close\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(extra)\r\n".utf8)
                if method != "HEAD" { packet.append(body) }
                if self.behavior == .slowStart && type == "video/mp4" {
                    self.sendSlowly(packet, from: 0, to: socket, id: id)
                    return
                }
                socket.send(content: packet, completion: .contentProcessed { [weak self] _ in
                    socket.cancel()
                    self?.clients.removeValue(forKey: id)
                })
            }
            var source: [String: Any] = ["Id": "version", "Container": "mp4", "Protocol": "File",
                                         "Path": "/fixture.mp4", "Size": self.media.count, "SupportsDirectPlay": self.behavior != .transcodeOnly,
                                         "MediaStreams": [["Type": "Video", "Codec": "h264"]]]
            if self.behavior == .slowStart { source["RunTimeTicks"] = 240_000_000 }
            // Mirror both server variants. Jellyfin provides a MediaSource tag
            // and Last-Modified, while Emby returns a strong HTTP ETag.
            var validator = "Last-Modified: Thu, 10 Dec 2026 12:00:00 GMT\r\n"
            switch self.behavior {
            case .noValidator, .changedHead: break
            case .weakOnly:
                validator += "ETag: W/\"original\"\r\n"
                source["ETag"] = "W/\"original\""
            case .changedETag: validator = "ETag: \"different\"\r\n"
            case .bothTags:
                validator += "ETag: \"original\"\r\n"
                source["ETag"] = "file-v1"
            default:
                if self.connection.kind == .emby { validator = "ETag: \"original\"\r\n" }
                else { source["ETag"] = "file-v1" }
            }
            if path.path == "/base/Users/u/Items/e2" {
                var item: [String: Any] = ["Id": self.behavior == .wrongEpisode ? "e3" : "e2", "Type": "Episode",
                                           "SeriesId": "show", "MediaSources": self.behavior == .ambiguous ? [source, source] : [source],
                                           "UserData": ["PlaybackPositionTicks": 10_000_000]]
                if self.behavior == .renumbered { item["IndexNumber"] = 4 }
                send(200, try! JSONSerialization.data(withJSONObject: item))
                return
            }
            if path.path == "/base/Items/e2/PlaybackInfo" {
                send(200, try! JSONSerialization.data(withJSONObject: ["MediaSources": [source], "PlaySessionId": "real-session"]))
                return
            }
            if path.path.hasPrefix("/base/Sessions/Playing") { send(200, Data()); return }
            guard path.path == "/base/Videos/e2/stream.mp4", query["Static"] == "true", query["MediaSourceId"] == "version",
                  query["api_key"] == "test-only", query["DeviceId"] == "fixture", query["StartTimeTicks"] == "0",
                  header("accept-encoding") == "identity" else { send(403, Data()); return }
            switch self.behavior {
            case .redirect: send(302, Data(), extra: "Location: /base/forbidden\r\n"); return
            case .unauthorized: send(401, Data()); return
            case .partialAsFull:
                send(200, self.media.subdata(in: 1..<33), type: "video/mp4", extra: "Content-Range: bytes 1-32/\(self.media.count)\r\n")
                return
            case .stall, .hugeResponse, .partialStall:
                if self.behavior != .stall {
                    let length = range == "bytes=0-262143" ? min(262_144, self.media.count) : self.count
                    let reply = self.behavior == .hugeResponse
                        ? "HTTP/1.1 200 OK\r\nContent-Length: 4294967296\r\n"
                        : "HTTP/1.1 206 Partial Content\r\nContent-Length: \(length)\r\nContent-Range: bytes 0-\(length - 1)/\(self.media.count)\r\n"
                    let header = reply + "Content-Type: video/mp4\r\nConnection: close\r\n\r\nx"
                    socket.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
                }
                socket.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, done, error in
                    if done || error != nil { self?.cancelledReads += 1 }
                    socket.cancel()
                    self?.clients.removeValue(forKey: id)
                }
                return
            default: break
            }
            var media = self.behavior == .replaced ? self.replacement : self.media
            if self.behavior == .changedHead { media = self.changedHead }
            if self.behavior == .disguisedPlaylist { media.replaceSubrange(0..<7, with: "#EXTM3U".utf8) }
            guard let range, self.behavior != .ignoreRange else { send(200, media, type: "video/mp4"); return }
            let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let lower = (Int(bounds[0]) ?? 0) + (self.behavior == .shiftedRange ? 1 : 0)
            let upper = min(media.count - 1, Int(bounds[1]) ?? media.count - 1)
            guard upper >= lower else { send(416, Data()); return }
            let reported = self.behavior == .malformedRange ? lower + 1 : lower
            let mime = self.behavior == .playlist ? "application/vnd.apple.mpegurl" : "video/mp4"
            send(206, media.subdata(in: lower..<(upper + 1)), type: mime, extra: "Accept-Ranges: bytes\r\nContent-Range: bytes \(reported)-\(upper)/\(media.count)\r\n" + validator)
        }
    }
}

@MainActor
final class EpisodePreloadTests: XCTestCase {
    private func tick(_ loader: EpisodePreloader, _ origin: EpisodeOrigin, enabled: Bool = true, playing: Bool = true,
                      seconds: Double = 9, mode: PlaybackMode = .automatic, item: MediaItem? = nil, buffering: Bool = false) {
        loader.observe(enabled: enabled, playing: playing, seconds: seconds, duration: 12, settings: .init(),
                       current: item ?? origin.current, sequence: origin.sequence, mode: mode,
                       capability: .localDecoder, client: origin.client, buffering: buffering)
    }

    private func waitWhileLoading(_ loader: EpisodePreloader) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while loader.state == .loading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotEqual(loader.state, .loading)
    }

    private func prepare(_ origin: EpisodeOrigin) async throws -> (EpisodePreload, PlaybackPlan) {
        let loader = EpisodePreloader()
        var states = [EpisodePreloader.State]()
        loader.onStateChange = { states.append($0) }
        for _ in 0..<12 { tick(loader, origin) }
        try await waitWhileLoading(loader)
        XCTAssertEqual(states, [.loading, .ready])
        loader.finish()
        XCTAssertEqual(origin.requests, ["GET /base/Users/u/Items/e2 - unclaimed",
                                         "GET /base/Videos/e2/stream.mp4 bytes=0-\(origin.count - 1) unclaimed"])
        let fresh = try await origin.client.item(id: "e2")
        let prefix = try XCTUnwrap(loader.take(for: fresh, connection: origin.connection))
        XCTAssertNil(loader.take(for: fresh, connection: origin.connection))
        XCTAssertEqual(states, [.loading, .ready, .idle])
        let plan = try await origin.client.playbackPlan(item: fresh, startTicks: fresh.userData.playbackPositionTicks, capability: .localDecoder)
        XCTAssertEqual(plan.resumeTicks, 10_000_000)
        XCTAssertEqual(plan.playSessionID, "real-session")
        return (try XCTUnwrap(prefix.validated(for: plan, connection: origin.connection)), plan)
    }

    func testOnlyPlayingTrustedSuccessorNearEffectiveEndIsEligible() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        let loader = EpisodePreloader()
        XCTAssertFalse(EpisodePreloader.isNearEnd(seconds: 1_455 - 1, duration: 1_600, settings: .init(outroSeconds: 100)))
        XCTAssertTrue(EpisodePreloader.isNearEnd(seconds: 1_455, duration: 1_600, settings: .init(outroSeconds: 100)))
        XCTAssertFalse(EpisodePreloader.isNearEnd(seconds: 2, duration: 12, settings: .init(outroSeconds: 12)))
        XCTAssertFalse(EpisodePreloader.isNearEnd(seconds: 8, duration: .infinity, settings: .init()))
        XCTAssertFalse(EpisodePreloader.isNearEnd(seconds: .nan, duration: 12, settings: .init()))
        XCTAssertTrue(EpisodePreloader.isNearEnd(seconds: 8, duration: 12, settings: .init()))
        tick(loader, origin, enabled: false)
        tick(loader, origin, playing: false)
        tick(loader, origin, seconds: 7)
        tick(loader, origin, mode: .compatible)
        tick(loader, origin, item: origin.next)
        XCTAssertEqual(loader.state, .idle)
        XCTAssertTrue(origin.requests.isEmpty)
    }

    func testDirectOnlyServersNeverRequestEpisodePreloads() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        for kind in [ServerKind.plex, .fnos, .zspace, .ugreen, .kinoflow, .emby, .jellyfin] {
            let connection = ServerConnection(kind: kind, name: "fixture", baseURL: origin.connection.baseURL,
                serverID: "test", userID: "u", username: "fixture", compatibilityMode: kind == .emby || kind == .jellyfin)
            let client = MediaServerClient(connection: connection, token: "test-only", deviceID: "fixture")
            let loader = EpisodePreloader()
            loader.observe(enabled: true, playing: true, seconds: 9, duration: 12, settings: .init(),
                           current: origin.current, sequence: origin.sequence, mode: .automatic,
                           capability: .localDecoder, client: client)
            XCTAssertEqual(loader.state, .idle, kind.name)
            do {
                _ = try await client.preloadEpisode(origin.next, seriesID: "show", capability: .localDecoder)
                XCTFail("Unexpected speculative read for " + kind.name)
            } catch MediaServerError.unsupportedMedia {}
            XCTAssertTrue(origin.requests.isEmpty, kind.name)
        }
    }

    func testPreloadRejectsUnresolvedVersionsAndReassignedEpisodeNumbers() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        var summary = origin.next
        summary.requiresVersionReadback = true
        do {
            _ = try await origin.client.preloadEpisode(summary, seriesID: "show", capability: .localDecoder)
            XCTFail("A compact summary awaiting a version choice must not prefetch")
        } catch MediaServerError.unsupportedMedia {}
        XCTAssertTrue(origin.requests.isEmpty)

        origin.serve(.renumbered)
        do {
            _ = try await origin.client.preloadEpisode(origin.next, seriesID: "show", capability: .localDecoder)
            XCTFail("The same item ID now identifies another episode")
        } catch MediaServerError.unsupportedMedia {}
        XCTAssertEqual(origin.requests, ["GET /base/Users/u/Items/e2 - unclaimed"])
    }

    func testTimeoutRewindDisableAndEOFNeverWaitForUnfinishedPrefix() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        origin.serve(.stall)
        let loader = EpisodePreloader(timeout: .milliseconds(300))
        tick(loader, origin)
        try await waitWhileLoading(loader)
        XCTAssertEqual(loader.state, .unavailable)
        tick(loader, origin)
        XCTAssertEqual(loader.state, .unavailable, "Never retry on every sample")
        tick(loader, origin, playing: false, seconds: 1)
        XCTAssertEqual(loader.state, .idle)
        tick(loader, origin)
        tick(loader, origin, enabled: false)
        XCTAssertEqual(loader.state, .idle)
        tick(loader, origin)
        XCTAssertEqual(loader.state, .loading)
        loader.finish()
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(loader.state, .idle)
        XCTAssertNil(loader.take(for: origin.next, connection: origin.connection))
    }

    func testRejectsHuge200AtHeadersAndStopsInFlightReadsWhenBufferingOrRewindingPaused() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        for (index, behavior) in [EpisodeOrigin.Behavior.hugeResponse, .partialStall, .stall].enumerated() {
            origin.serve(behavior)
            let loader = EpisodePreloader()
            let deadline = ContinuousClock.now + .seconds(2)
            tick(loader, origin)
            while origin.requests.count < 2 * (index + 1), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(origin.requests.count, 2 * (index + 1))
            if behavior == .partialStall {
                tick(loader, origin, playing: false, buffering: true)
                tick(loader, origin)
            } else if behavior == .stall {
                tick(loader, origin, playing: false, seconds: 1)
            }
            while origin.cancellations <= index || loader.state == .loading, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(origin.cancellations, index + 1, "\(behavior)")
            XCTAssertEqual(loader.state, behavior == .stall ? .idle : .unavailable)
        }
    }

    func testRefusesUnsafeMetadataAndNonPartialOrDisguisedManifestResponses() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        for behavior in [EpisodeOrigin.Behavior.wrongEpisode, .ambiguous, .transcodeOnly, .playlist, .disguisedPlaylist,
                         .ignoreRange, .malformedRange, .redirect, .unauthorized] {
            origin.serve(behavior)
            let loader = EpisodePreloader()
            let before = origin.requests.count
            tick(loader, origin)
            try await waitWhileLoading(loader)
            XCTAssertEqual(loader.state, .unavailable, "\(behavior)")
            XCTAssertEqual(origin.requests.count - before, [.wrongEpisode, .ambiguous, .transcodeOnly].contains(behavior) ? 1 : 2)
        }
        XCTAssertFalse(origin.requests.contains { $0.contains("forbidden") || $0.contains("POST") })
    }

    func testPrefixCannotCrossAccountVersionEpisodeTokenOrTranscodeBoundary() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        origin.serve(.bothTags)
        let (prefix, plan) = try await prepare(origin)
        var changed = origin.connection!
        changed.userID = "other"
        XCTAssertNil(prefix.validated(for: plan, connection: changed))
        var candidate = plan
        candidate.method = .transcode
        XCTAssertNil(prefix.validated(for: candidate, connection: origin.connection))
        candidate = plan
        candidate.itemID = "other"
        XCTAssertNil(prefix.validated(for: candidate, connection: origin.connection))
        candidate = plan
        candidate.mediaSourceID = "other"
        XCTAssertNil(prefix.validated(for: candidate, connection: origin.connection))
        candidate = plan
        XCTAssertEqual(candidate.sourceEntityTag, "file-v1")
        candidate.sourceEntityTag = "new-file"
        XCTAssertNil(prefix.validated(for: candidate, connection: origin.connection))
        candidate.sourceEntityTag = nil
        XCTAssertNil(prefix.validated(for: candidate, connection: origin.connection))
        candidate = plan
        candidate.url = URL(string: plan.url.absoluteString.replacingOccurrences(of: "test-only", with: "other"))!
        XCTAssertNil(prefix.validated(for: candidate, connection: origin.connection))
        candidate = plan
        candidate.playSessionID = "another-session"
        candidate.url = URL(string: plan.url.absoluteString.replacingOccurrences(of: "real-session", with: candidate.playSessionID))!
        XCTAssertNil(prefix.validated(for: candidate, connection: origin.connection))
        var metadata = try await origin.client.item(id: "e2")
        XCTAssertEqual(metadata.mediaSources[0].entityTag, "file-v1")
        metadata.mediaSources[0].entityTag = "replaced"
        XCTAssertFalse(prefix.matches(item: metadata, connection: origin.connection))
        metadata.mediaSources[0].entityTag = "file-v1"
        metadata.mediaSources[0].path = "/replacement.mp4"
        XCTAssertFalse(prefix.matches(item: metadata, connection: origin.connection))
        XCTAssertFalse(prefix.matches(item: origin.current, connection: origin.connection))
    }

    func testStrongHTTPETagReusesBytesAndPreservesBoundedProbesAndSeeks() async throws {
        let origin = try await EpisodeOrigin(kind: .emby)
        defer { origin.stop() }
        let (prefix, plan) = try await prepare(origin)
        let relay = try origin.client.playbackRelay(for: plan, preload: prefix)
        let local = try await relay.start()
        XCTAssertFalse(local.absoluteString.contains("test-only"))
        var request = URLRequest(url: local)
        request.httpMethod = "HEAD"
        let (_, head) = try await URLSession.shared.data(for: request)
        XCTAssertEqual(head.expectedContentLength, Int64(origin.media.count))
        request.httpMethod = "GET"
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        let (probe, _) = try await URLSession.shared.data(for: request)
        XCTAssertEqual(probe, origin.media.prefix(2))
        request.setValue("bytes=0-700000", forHTTPHeaderField: "Range")
        let (preview, _) = try await URLSession.shared.data(for: request)
        XCTAssertEqual(preview, origin.media.prefix(700_001))
        let bytesBeforePlayback = relay.inputByteCount()
        XCTAssertEqual(bytesBeforePlayback, 700_003)
        request.setValue("bytes=0-", forHTTPHeaderField: "Range")
        let (full, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"), "bytes 0-\(origin.media.count - 1)/\(origin.media.count)")
        XCTAssertEqual(full, origin.media)
        XCTAssertEqual(relay.inputByteCount() - bytesBeforePlayback, UInt64(origin.media.count - origin.count),
                       "Do not bill the preloaded prefix or overlap twice")
        request.setValue("bytes=123-456", forHTTPHeaderField: "Range")
        let (seek, _) = try await URLSession.shared.data(for: request)
        XCTAssertEqual(seek, origin.media.subdata(in: 123..<457))
        await relay.stop()
        XCTAssertEqual(origin.requests.suffix(5), ["HEAD /base/Videos/e2/stream.mp4 - playing",
                                                 "GET /base/Videos/e2/stream.mp4 bytes=0-1 playing",
                                                 "GET /base/Videos/e2/stream.mp4 bytes=0-700000 playing",
                                                 "GET /base/Videos/e2/stream.mp4 bytes=\(origin.offset)- playing",
                                                 "GET /base/Videos/e2/stream.mp4 bytes=123-456 playing"])
    }

    func testFallbackNeverSplicesAReplacementOrLeaksRejectedBytes() async throws {
        let origin = try await EpisodeOrigin(kind: .emby)
        defer { origin.stop() }
        let (prefix, plan) = try await prepare(origin)
        for behavior in [EpisodeOrigin.Behavior.replaced, .changedETag, .changedHead, .ignoreRange, .unauthorized] {
            origin.serve(behavior)
            let relay = PinnedPlaybackRelay(sourceURL: plan.url, serverURL: origin.connection.baseURL, preload: prefix)
            let local = try await relay.start()
            let data: Data, response: URLResponse
            do { (data, response) = try await URLSession.shared.data(from: local) }
            catch {
                await relay.stop()
                XCTFail("Fallback for \(behavior) failed with \((error as NSError).code). Requests: \(origin.requests)")
                continue
            }
            await relay.stop()
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, behavior == .unauthorized ? 401 : 200)
            switch behavior {
            case .unauthorized: XCTAssertTrue(data.isEmpty)
            case .replaced: XCTAssertEqual(data, origin.replacement)
            case .changedHead: XCTAssertEqual(data, origin.changedHead)
            default: XCTAssertEqual(data, origin.media)
            }
            XCTAssertEqual(origin.requests.suffix(2), ["GET /base/Videos/e2/stream.mp4 bytes=\(origin.offset)- playing",
                                                      "GET /base/Videos/e2/stream.mp4 - playing"])
        }
    }

    func testUnversionedOrWeaklyTaggedReplacementNeverReusesStaleHead() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        for behavior in [EpisodeOrigin.Behavior.noValidator, .weakOnly] {
            origin.serve(behavior)
            let loader = EpisodePreloader()
            tick(loader, origin)
            try await waitWhileLoading(loader)
            XCTAssertEqual(loader.state, .unavailable)
            origin.serve(.changedHead)
            let fresh = try await origin.client.item(id: "e2")
            let prefix = loader.take(for: fresh, connection: origin.connection)
            XCTAssertNil(prefix)
            let plan = try await origin.client.playbackPlan(item: fresh, capability: .localDecoder)
            let relay = PinnedPlaybackRelay(sourceURL: plan.url, serverURL: origin.connection.baseURL, preload: prefix)
            var request = URLRequest(url: try await relay.start())
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
            let (data, _) = try await URLSession.shared.data(for: request)
            await relay.stop()
            XCTAssertEqual(data, origin.changedHead)
            XCTAssertEqual(origin.requests.last, "GET /base/Videos/e2/stream.mp4 bytes=0- playing")
        }
    }

    func testMetadataOnlyTagNeverSplicesAfterEitherReplacementRace() async throws {
        for replacedBeforePlan in [true, false] {
            let origin = try await EpisodeOrigin(kind: .jellyfin)
            defer { origin.stop() }
            let loader = EpisodePreloader()
            tick(loader, origin)
            try await waitWhileLoading(loader)
            XCTAssertEqual(loader.state, .ready)
            let fresh = try await origin.client.item(id: "e2")
            let warmup = try XCTUnwrap(loader.take(for: fresh, connection: origin.connection))
            XCTAssertTrue(warmup.bytes.isEmpty, "The warm-up must not retain video bytes without a strong HTTP validator")
            if replacedBeforePlan { origin.serve(.changedHead) }
            let plan = try await origin.client.playbackPlan(item: fresh, capability: .localDecoder)
            XCTAssertEqual(plan.sourceEntityTag, replacedBeforePlan ? nil : "file-v1")
            if !replacedBeforePlan { origin.serve(.changedHead) }
            let prefix = warmup.validated(for: plan, connection: origin.connection)
            XCTAssertNil(prefix)
            let relay = PinnedPlaybackRelay(sourceURL: plan.url, serverURL: origin.connection.baseURL, preload: prefix)
            var request = URLRequest(url: try await relay.start())
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
            let (data, _) = try await URLSession.shared.data(for: request)
            await relay.stop()
            XCTAssertEqual(data, origin.changedHead, "A matching overlap and Last-Modified cannot detect byte 12 changing")
            XCTAssertEqual(origin.requests.last, "GET /base/Videos/e2/stream.mp4 bytes=0- playing")
        }
    }

    func testFallbackRejectsContentRangeOutsideOriginalRequest() async throws {
        let origin = try await EpisodeOrigin(kind: .emby)
        defer { origin.stop() }
        let (prefix, plan) = try await prepare(origin)
        origin.serve(.shiftedRange)
        let relay = PinnedPlaybackRelay(sourceURL: plan.url, serverURL: origin.connection.baseURL, preload: prefix)
        var request = URLRequest(url: try await relay.start())
        for range in ["bytes=0-", "bytes=123-456"] {
            request.setValue(range, forHTTPHeaderField: "Range")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
            XCTAssertTrue(data.isEmpty)
        }
        XCTAssertEqual(origin.requests.suffix(3), ["GET /base/Videos/e2/stream.mp4 bytes=\(origin.offset)- playing",
                                                  "GET /base/Videos/e2/stream.mp4 bytes=0- playing",
                                                  "GET /base/Videos/e2/stream.mp4 bytes=123-456 playing"])
        origin.serve(.partialAsFull)
        let (data, response) = try await URLSession.shared.data(for: request)
        await relay.stop()
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
        XCTAssertTrue(data.isEmpty)
    }

    private func makeRelay(_ origin: EpisodeOrigin) async throws -> (PinnedPlaybackRelay, URL) {
        let item = try await origin.client.item(id: "e2")
        let plan = try await origin.client.playbackPlan(item: item, capability: .localDecoder)
        let relay = PinnedPlaybackRelay(sourceURL: plan.url, serverURL: origin.connection.baseURL)
        return (relay, try await relay.start())
    }

    private func preview(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-262143", forHTTPHeaderField: "Range")
        request.setValue("1", forHTTPHeaderField: "X-Seat-Preview")
        return request
    }

    private func waitForOrigin(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate())
    }

    func testPreviewCancellationImmediatelyReleasesStalledUpstreamsAndKeepsPlaybackAvailable() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        let (relay, url) = try await makeRelay(origin)
        let initial = origin.requests.count
        origin.serve(.stall)
        for index in 1...8 {
            let session = URLSession(configuration: .ephemeral)
            let task = session.dataTask(with: preview(url))
            task.resume()
            try await waitForOrigin { origin.requests.count == initial + index }
            try await Task.sleep(for: .milliseconds(25))
            task.cancel()
            session.invalidateAndCancel()
            try await Task.sleep(for: .milliseconds(220))
            XCTAssertEqual(origin.cancellations, index, "Preview \(index) is still using a stalled upstream")
        }
        origin.serve(.normal)
        var playback = URLRequest(url: url)
        playback.setValue("bytes=0-", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: playback)
        await relay.stop()
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(data, origin.media)
        XCTAssertEqual(origin.leakedPreviewHeaders, 0)
    }

    func testPreviewCancelsMidBodyAndRejectsUnexpectedFullResponseAtHeaders() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        let (relay, url) = try await makeRelay(origin)
        origin.serve(.partialStall)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (stream, partial) = try await session.bytes(for: preview(url))
        XCTAssertEqual((partial as? HTTPURLResponse)?.statusCode, 206)
        var iterator = stream.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first, Character("x").asciiValue)
        stream.task.cancel()
        try await waitForOrigin { origin.cancellations == 1 }

        origin.serve(.hugeResponse)
        let (body, response) = try await session.data(for: preview(url))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
        XCTAssertTrue(body.isEmpty)
        try await waitForOrigin { origin.cancellations == 2 }
        XCTAssertEqual(origin.leakedPreviewHeaders, 0)
        await relay.stop()
    }

    /// An ordinary HTTP client can send FIN after the GET and still read its
    /// response. Only the explicitly marked preview client waives that right.
    private nonisolated static func halfClosedGET(_ url: URL) throws -> Data {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0, let port = url.port else { throw PlaybackRelayError.failedToStart }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(port).bigEndian
        let length = socklen_t(address.sin_len)
        let connected = withUnsafePointer(to: &address) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) == 0 }
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var noPipe: Int32 = 1
        guard connected, setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw PlaybackRelayError.failedToStart
        }
        let header = Data("GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nRange: bytes=123-456\r\n\r\n".utf8)
        let sent = header.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard sent == header.count, shutdown(fd, SHUT_WR) == 0 else { throw PlaybackRelayError.invalidRequest }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while response.count < buffer.count {
            let read = recv(fd, &buffer, buffer.count, 0)
            guard read >= 0 else { throw PlaybackRelayError.stopped }
            if read == 0 { break }
            response.append(contentsOf: buffer.prefix(read))
        }
        return response
    }

    func testPreviewCannotExhaustPlaybackSlotsAndOrdinaryHalfCloseRemainsReadable() async throws {
        let origin = try await EpisodeOrigin()
        defer { origin.stop() }
        let (relay, url) = try await makeRelay(origin)
        let initial = origin.requests.count
        origin.serve(.stall)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for index in 1...2 {
            session.dataTask(with: preview(url)).resume()
            try await waitForOrigin { origin.requests.count == initial + index }
        }
        let (discarded, rejected) = try await URLSession.shared.data(for: preview(url))
        XCTAssertEqual((rejected as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertTrue(discarded.isEmpty)
        XCTAssertEqual(origin.requests.count, initial + 2)
        origin.serve(.normal)
        let response = try await Task.detached { try Self.halfClosedGET(url) }.value
        XCTAssertTrue(response.starts(with: "HTTP/1.1 206 ".utf8))
        XCTAssertEqual(response.suffix(334), origin.media.subdata(in: 123..<457))
        session.invalidateAndCancel()
        try await waitForOrigin { origin.cancellations == 2 }
        let (chunk, accepted) = try await URLSession.shared.data(for: preview(url))
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(chunk, origin.media.prefix(262_144))
        XCTAssertEqual(origin.leakedPreviewHeaders, 0)
        await relay.stop()
    }

    func testRelayDrainsHighThroughputResponseWithoutPreload() async throws {
        let origin = try await EpisodeOrigin(media: Data(repeating: 13, count: 4 * 1_024 * 1_024 + 43))
        defer { origin.stop() }
        let item = try await origin.client.item(id: "e2")
        let plan = try await origin.client.playbackPlan(item: item, capability: .localDecoder)
        let relay = PinnedPlaybackRelay(sourceURL: plan.url, serverURL: origin.connection.baseURL)
        let local = try await relay.start()
        for _ in 0..<3 {
            let (data, response) = try await URLSession.shared.data(from: local)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(data, origin.media)
        }
        await relay.stop()
    }

    #if !SEATSIX_SYSTEM_PLAYER
    private func makeMovie() throws -> URL {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("seat-preload-\(UUID().uuidString).mp4")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24",
                             "-t", "8", "-c:v", "libx264", "-preset", "ultrafast", "-movflags", "+faststart", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return file
    }

    func testNaturalEOFHandsReadyPrefixToNextNativeControllerOnlyWhenAutoplayIsEnabled() async throws {
        let file = try makeMovie()
        defer { try? FileManager.default.removeItem(at: file) }
        let origin = try await EpisodeOrigin(media: Data(contentsOf: file))
        defer { origin.stop() }
        var settings = ApplicationPreferences()
        XCTAssertFalse(settings.preloadNextEpisode)
        settings.preloadNextEpisode = true
        let owner = NativePlaybackController(item: origin.current, connection: origin.connection, client: origin.client,
                                             applicationPreferences: settings) { _, _ in true }
        owner.episodeSequence = origin.sequence
        owner.autoPlayNextEpisode = false
        let engine = try LocalPlaybackEngine()
        engine.setVolume(0)
        try await engine.load(url: file, startSeconds: 5.5)
        await owner.restorePreferences(engine: engine, mediaSourceID: "first")
        owner.preparing = false
        engine.onChange = { [weak owner] in owner?.sample() }
        var replacement: NativePlaybackController?
        var completed = false
        owner.onNaturalCompletion = { previous in
            defer { completed = true }
            XCTAssertEqual(previous.nextEpisodePreload, .ready)
            XCTAssertEqual(origin.requests, ["GET /base/Users/u/Items/e2 - unclaimed",
                                             "GET /base/Videos/e2/stream.mp4 bytes=0-\(origin.count - 1) unclaimed"])
            do {
                let fresh = try await origin.client.item(id: origin.next.id)
                let prefix = try XCTUnwrap(previous.episodePreloader.take(for: fresh, connection: origin.connection))
                XCTAssertTrue(prefix.bytes.isEmpty, "A Jellyfin catalog-only tag cannot bind the subsequent HTTP bytes")
                let next = NativePlaybackController(item: fresh, connection: origin.connection, client: origin.client,
                                                    applicationPreferences: settings) { _, _ in true }
                replacement = next
                next.setVolume(0)
                await next.load(mode: .automatic, mediaSourceID: nil, startTicks: fresh.userData.playbackPositionTicks, preload: prefix)
                next.localEngine?.pause()
            } catch { XCTFail("A fresh episode lookup must succeed before the next controller starts.") }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        engine.play()
        while engine.snapshot.seconds < 5.9, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(origin.requests.isEmpty)
        owner.autoPlayNextEpisode = true
        while !completed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(completed)
        XCTAssertTrue(engine.snapshot.ended)
        XCTAssertEqual(owner.nextEpisodePreload, .idle)
        XCTAssertTrue(origin.requests.contains("GET /base/Videos/e2/stream.mp4 bytes=0- playing"), "\(origin.requests)")
        XCTAssertFalse(origin.requests.contains("GET /base/Videos/e2/stream.mp4 bytes=\(origin.offset)- playing"))
        XCTAssertEqual(replacement?.localEngine?.snapshot.seconds ?? -1, 1, accuracy: 0.2)
        XCTAssertGreaterThan(try XCTUnwrap(replacement?.localEngine).captureFrameEvidence().nonBlackPixelCount, 1_000)
        await replacement?.stop()
        await owner.stop()
    }

    func testPreviewReadsOnlyWhileThereIsRoomAndResumesAtTheSameKnobPosition() async throws {
        let file = try makeMovie()
        defer { try? FileManager.default.removeItem(at: file) }
        let origin = try await EpisodeOrigin(media: Data(contentsOf: file))
        defer { origin.stop() }
        let (relay, url) = try await makeRelay(origin)
        let controller = PlaybackPreviewController()
        controller.attach(to: url)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { controller.stop(); window.close() }
        let slider = NSSlider(frame: NSRect(x: 20, y: 20, width: 380, height: 20))
        slider.isVertical = false
        slider.maxValue = 8
        slider.doubleValue = 3
        let surface = PlaybackPreviewSurface()
        surface.controller = controller
        window.contentView?.addSubview(slider)
        window.contentView?.addSubview(surface)
        func resize(_ height: CGFloat) {
            surface.frame = NSRect(x: 0, y: 70, width: 420, height: height)
            surface.needsLayout = true
            surface.layoutSubtreeIfNeeded()
        }
        let initial = origin.requests.count
        origin.serve(.stall)
        resize(70)
        controller.update(3, for: slider)
        let bubble = try XCTUnwrap(surface.subviews.first as? PlaybackPreviewBubble)
        XCTAssertEqual(bubble.frame.height, 28)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(origin.requests.count, initial, "A time label needs no network read")
        resize(140)
        try await waitForOrigin { origin.requests.count > initial }
        resize(0)
        XCTAssertTrue(bubble.isHidden)
        try await waitForOrigin { origin.cancellations == 1 }
        origin.serve(.normal)
        resize(140)
        let deadline = ContinuousClock.now + .seconds(5)
        while bubble.frame.height <= 28, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(bubble.isHidden)
        XCTAssertEqual(bubble.frame.height, 113, "Expanding must resume without another mouse event")
        let count = origin.requests.count
        XCTAssertGreaterThan(count, initial + 1)
        resize(70)
        resize(140)
        XCTAssertEqual(bubble.frame.height, 113)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(origin.requests.count, count, "A cached frame must not be downloaded again")
        controller.stop()
        await relay.stop()
    }

    func testPreviewTimeoutReleasesPartialReadAndPreservesMainPlaybackPrefix() async throws {
        let file = try makeMovie()
        defer { try? FileManager.default.removeItem(at: file) }
        let origin = try await EpisodeOrigin(media: Data(contentsOf: file), kind: .emby)
        defer { origin.stop() }
        let (prefix, plan) = try await prepare(origin)
        let relay = PinnedPlaybackRelay(sourceURL: plan.url, serverURL: origin.connection.baseURL, preload: prefix)
        let url = try await relay.start()
        let session = try PlaybackPreviewSession(url: url)
        origin.serve(.partialStall)
        let start = ContinuousClock.now
        do {
            _ = try await session.frame(at: 1)
            XCTFail("A valid response header and a single byte are not a frame")
        } catch {
            XCTAssertTrue(error is LocalPlaybackError)
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(6))
        try await waitForOrigin { origin.cancellations == 1 }
        origin.serve(.normal)
        for target in [5.0, 1.25] {
            let frame = try await session.frame(at: target)
            XCTAssertEqual(frame.seconds, target, accuracy: 0.15)
        }
        session.releaseDecoder()
        var request = URLRequest(url: url)
        request.setValue("bytes=0-", forHTTPHeaderField: "Range")
        let (bytes, response) = try await URLSession.shared.data(for: request)
        await relay.stop()
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(bytes, origin.media)
        XCTAssertEqual(origin.requests.last, "GET /base/Videos/e2/stream.mp4 bytes=\(origin.offset)- playing")
        XCTAssertEqual(origin.leakedPreviewHeaders, 0)
    }

    func testRealDecoderConsumesPreloadAndRespectsFreshResumePosition() async throws {
        let file = try makeMovie()
        defer { try? FileManager.default.removeItem(at: file) }
        let origin = try await EpisodeOrigin(media: Data(contentsOf: file), kind: .emby)
        defer { origin.stop() }
        let (prefix, plan) = try await prepare(origin)
        XCTAssertLessThan(origin.count, EpisodePreload.maximumBytes, "The short-clip cap should apply")
        let relay = PinnedPlaybackRelay(sourceURL: plan.url, serverURL: origin.connection.baseURL, preload: prefix)
        let local = try await relay.start()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0)
        try await engine.load(url: local, startSeconds: Double(plan.resumeTicks) / 10_000_000)
        XCTAssertTrue(engine.snapshot.loaded)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, 1, accuracy: 0.15)
        XCTAssertGreaterThan(try engine.captureFrameEvidence().nonBlackPixelCount, 1000)
        XCTAssertTrue(origin.requests.contains("GET /base/Videos/e2/stream.mp4 bytes=\(origin.offset)- playing"), "\(origin.requests)")
        XCTAssertFalse(origin.requests.contains("GET /base/Videos/e2/stream.mp4 bytes=0- playing"), "\(origin.requests)")
        await relay.stop()
    }
    #endif
}
