import Foundation
import XCTest
import SeatCore
@testable import SeatApp

private final class BrowseStorage: ApplicationPersisting {
    var value: SavedApplication
    init(_ value: SavedApplication) { self.value = value }
    func load() throws -> SavedApplication { value }
    func save(_ data: SavedApplication) throws { value = data }
}

private final class BrowseProtocol: URLProtocol, @unchecked Sendable {
    struct Reply { var status = 200; var body: [String: Any]; var delay: TimeInterval = 0 }
    static var handler: ((URLRequest) -> Reply)?
    private let lock = NSLock()
    private var cancelled = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let reply = Self.handler?(request) else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in
            lock.lock(); let stopped = cancelled; lock.unlock()
            guard !stopped else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply.body))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { lock.lock(); cancelled = true; lock.unlock() }
}

@MainActor
final class BrowseNavigationTests: XCTestCase {
    private func item(_ id: String, type: String = "Movie", season: Int = 1, episode: Int = 1,
                      ticks: Int64 = 0, played: Bool = false, seriesID: String = "show") -> [String: Any] {
        ["Id": id, "Name": id, "Type": type, "SeriesId": seriesID, "SeasonId": "season-\(season)",
         "IndexNumber": type == "Season" ? season : episode, "ParentIndexNumber": season,
         "UserData": ["PlaybackPositionTicks": ticks, "Played": played, "IsFavorite": false]]
    }
    private func decode(_ object: [String: Any]) throws -> MediaItem {
        try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: object))
    }
    private func makeModel(compatibility: Bool = false, focus: (() -> Void)? = nil,
                           launch: @escaping (MediaItem, ServerConnection, PlaybackMode, String?, Int64) async -> Void = { _, _, _, _, _ in }) -> (ApplicationModel, ServerConnection) {
        let connection = ServerConnection(kind: .emby, name: "Test", baseURL: URL(string: "https://browse.test")!, serverID: "server", userID: "user", username: "tester", libraryIDs: ["library", "other"], compatibilityMode: compatibility)
        var saved = SavedApplication(); saved.connections = [connection]; saved.selectedID = connection.id
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [BrowseProtocol.self]
        let session = URLSession(configuration: configuration)
        let credentials = CredentialAccess(read: { _ in "token" }, save: { _, _ in }, remove: { _ in })
        let model = ApplicationModel(storage: BrowseStorage(saved), credentials: credentials,
                                     clientFactory: { MediaServerClient(connection: $0, token: $1, deviceID: $2, session: session) }, focusPlayback: focus, playbackLauncher: launch)
        return (model, connection)
    }
    private func wait(_ label: String = "Expected state", _ predicate: @escaping () -> Bool) async throws {
        let until = Date().addingTimeInterval(3)
        while !predicate(), Date() < until { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate(), label)
    }
    private func installSeries(episodes: [[String: Any]], delay: TimeInterval = 0,
                               seriesID: String = "show", episodesStatus: Int = 200) {
        let show = item(seriesID, type: "Series", ticks: 999_000_000, seriesID: seriesID)
        let seasons = [item("season-1", type: "Season", seriesID: seriesID),
                       item("season-2", type: "Season", season: 2, seriesID: seriesID)]
        BrowseProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/Seasons") { return .init(body: ["Items": seasons, "TotalRecordCount": seasons.count], delay: delay) }
            if path.hasSuffix("/Episodes") {
                return .init(status: episodesStatus, body: ["Items": episodes, "TotalRecordCount": episodes.count], delay: delay)
            }
            if let episode = episodes.first(where: { $0["Id"] as? String == request.url!.lastPathComponent }) { return .init(body: episode) }
            return .init(body: show)
        }
    }

    func testMovieContinueBypassesDetailAndUsesFreshServerProgress() async throws {
        var launched: [(String, Int64)] = []
        let (model, _) = makeModel(launch: { item, _, _, _, ticks in launched.append((item.id, ticks)) })
        var fresh = item("movie", ticks: 120_000_000)
        fresh["MediaSources"] = [["Id": "single-version", "Container": "mkv"]]
        BrowseProtocol.handler = { _ in .init(body: fresh) }
        model.resumeWatching(try decode(item("movie", ticks: 10_000_000)))
        XCTAssertEqual(model.resumeLoadingID, "movie")
        try await wait { launched.count == 1 }
        XCTAssertEqual(launched.first?.0, "movie"); XCTAssertEqual(launched.first?.1, 120_000_000)
        XCTAssertNil(model.detail); XCTAssertNil(model.resumeLoadingID)
    }

    func testFreshMultipleMovieVersionsRequireChoiceEvenWhenResumeSummaryOmitsSources() async throws {
        var launched = false
        let (model, connection) = makeModel(launch: { _, _, _, _, _ in launched = true })
        // A previous session may have watched version B, but item-level recovery
        // alone cannot prove that its timeline belongs to current version A.
        XCTAssertTrue(model.saveRecovery(item: "movie", connection: connection, ticks: 900_000_000, confirmed: true))
        let summary = item("movie", ticks: 900_000_000)
        var full = summary
        full["MediaSources"] = [["Id": "version-a", "Name": "Theatrical"], ["Id": "version-b", "Name": "Extended"]]
        BrowseProtocol.handler = { _ in .init(body: full) }
        model.resumeWatching(try decode(summary))
        try await wait { model.detail?.id == "movie" && !model.detailLoading }
        XCTAssertFalse(launched); XCTAssertNil(model.recoveryPrompt)
        XCTAssertNil(model.resumeLoadingID); XCTAssertFalse(model.launchingPlayback)
        XCTAssertEqual(model.detail?.mediaSources.map(\.id), ["version-a", "version-b"])
    }

    func testAmbiguousVersionChoiceDoesNotStopAnotherActiveMovie() async throws {
        let (model, connection) = makeModel()
        let previous = NativePlaybackController(item: try decode(item("previous")), connection: connection,
                                                client: try model.client(for: connection)) { _, _ in true }
        model.player = previous
        var full = item("movie", ticks: 900_000_000)
        full["MediaSources"] = [["Id": "version-a"], ["Id": "version-b"]]
        BrowseProtocol.handler = { _ in .init(body: full) }
        model.resumeWatching(try decode(item("movie", ticks: 900_000_000)))
        try await wait { model.detail?.id == "movie" && !model.detailLoading }
        XCTAssertTrue(model.player === previous); XCTAssertTrue(previous.isActive)
        XCTAssertFalse(previous.stopping)
        await previous.stop()
    }

    func testVersionChoiceFallbackPreservesActiveEpisodeCompletionGeneration() async throws {
        try await assertEpisodeContinuationSurvivesResumePreflight(cancel: false)
    }

    func testCancelledResumePreflightPreservesActiveEpisodeCompletionGeneration() async throws {
        try await assertEpisodeContinuationSurvivesResumePreflight(cancel: true)
    }

    private func assertEpisodeContinuationSurvivesResumePreflight(cancel: Bool) async throws {
        var launches: [String] = []
        let (model, connection) = makeModel(launch: { item, _, _, _, _ in launches.append(item.id) })
        let seed = item("seed")
        BrowseProtocol.handler = { _ in .init(body: seed) }
        XCTAssertTrue(model.saveRecovery(item: "seed", connection: connection, ticks: 100_000_000, confirmed: false))
        model.requestPlayback(try decode(seed))
        try await wait { model.recoveryPrompt != nil }
        // This token is what an actual player's onNaturalCompletion closure
        // captures. A browser preflight must leave it valid until that EOF fires.
        let playbackID = try XCTUnwrap(model.recoveryPrompt).generation
        model.recoveryPrompt = nil
        let first = try decode(item("e1", type: "Episode"))
        let nextJSON = item("e2", type: "Episode", episode: 2)
        let sequence = EpisodeSequence(seriesID: "show", episodes: [first, try decode(nextJSON)])
        var completion = PlaybackCompletionGate()
        XCTAssertTrue(completion.beginNaturalEnd(started: true, stopped: false, failed: false))
        let controller = NativePlaybackController(item: first, connection: connection, client: try model.client(for: connection), completionGate: completion) { _, _ in true }
        controller.episodeSequence = sequence
        controller.onNaturalCompletion = { completed in
            await model.advanceEpisode(after: completed, sequence: sequence, requestID: playbackID)
        }
        model.player = controller
        var multiVersionMovie = item("movie", ticks: 900_000_000)
        multiVersionMovie["MediaSources"] = [["Id": "version-a"], ["Id": "version-b"]]
        BrowseProtocol.handler = { request in
            if request.url!.lastPathComponent == "e2" { return .init(body: nextJSON) }
            return .init(body: multiVersionMovie, delay: cancel ? 0.2 : 0)
        }
        model.resumeWatching(try decode(item("movie", ticks: 900_000_000)))
        if cancel {
            try await Task.sleep(for: .milliseconds(30))
            model.page = "library"
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(model.detail)
        } else {
            try await wait { model.detail?.id == "movie" && !model.detailLoading }
        }
        XCTAssertTrue(controller.isActive)
        XCTAssertTrue(controller.canAutomaticallyContinue, "Preflight must not cancel the existing episode's natural-end gate")
        XCTAssertNil(model.resumeLoadingID)
        await controller.stop(naturalEnd: true)
        await controller.onNaturalCompletion?(controller)
        XCTAssertEqual(launches, ["e2"], "The actual completion closure must still accept its original playback generation")
    }

    func testResolvedSeriesEpisodeWithMultipleFreshVersionsOpensEpisodeChoice() async throws {
        var launched = false
        let (model, _) = makeModel(launch: { _, _, _, _, _ in launched = true })
        let episode = item("e2", type: "Episode", episode: 2, ticks: 170_000_000)
        var full = episode
        full["MediaSources"] = [["Id": "episode-version-a"], ["Id": "episode-version-b"]]
        let seasons = [item("season-1", type: "Season")]
        BrowseProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Seasons") { return .init(body: ["Items": seasons, "TotalRecordCount": 1]) }
            if request.url!.path.hasSuffix("/Episodes") { return .init(body: ["Items": [episode], "TotalRecordCount": 1]) }
            return .init(body: full)
        }
        model.resumeWatching(try decode(item("show", type: "Series", ticks: 999_000_000)))
        try await wait { model.detail?.id == "e2" && !model.detailLoading }
        XCTAssertFalse(launched); XCTAssertNil(model.resumeLoadingID)
        XCTAssertEqual(model.detail?.mediaSources.count, 2)
        XCTAssertEqual(model.detailBackTitle, "返回首页")
    }

    func testEpisodeRestartChecksFreshCutAndStartsAtZeroEvenWhenActive() async throws {
        var focused = 0
        var launches: [(String, String?, Int64)] = []
        let (model, connection) = makeModel(focus: { focused += 1 }, launch: { episode, _, _, source, ticks in
            launches.append((episode.id, source, ticks))
        })
        let summary = item("e2", type: "Episode", episode: 2, ticks: 900_000_000)
        var fresh = summary
        fresh["MediaSources"] = [["Id": "fresh-cut"]]
        installSeries(episodes: [fresh])
        let episode = try decode(summary)
        let active = NativePlaybackController(item: episode, connection: connection,
                                              client: try model.client(for: connection)) { _, _ in true }
        model.player = active
        XCTAssertTrue(model.saveRecovery(item: episode.id, connection: connection, ticks: 500_000_000, confirmed: false))
        model.requestEpisodePlayback(episode, fromBeginning: true)
        XCTAssertEqual(model.resumeLoadingID, episode.id)
        try await wait { launches.count == 1 && !model.launchingPlayback }
        XCTAssertEqual(focused, 0)
        XCTAssertEqual(launches.first?.0, "e2")
        XCTAssertEqual(launches.first?.1, "fresh-cut")
        XCTAssertEqual(launches.first?.2, 0)
        XCTAssertNil(model.recoveryPrompt)
        XCTAssertNil(model.resumeLoadingID)
        XCTAssertNil(model.detail)
        await model.shutdown()
    }

    func testEpisodeRestartProtectsActivePlayerAndKeepsVersionChoiceInItsVisit() async throws {
        for ids in [["a", "b"], ["duplicate", "duplicate"], [""], ["   "], ["bad cut"], ["影片"],
                    [String(repeating: "a", count: 257)], ["needs-open"], ["bad cut", "needs-open", "available"]] {
            var launches = 0
            let (model, connection) = makeModel(launch: { _, _, _, _, _ in launches += 1 })
            let active = NativePlaybackController(item: try decode(item("previous")), connection: connection,
                                                  client: try model.client(for: connection)) { _, _ in true }
            model.player = active
            let summary = item("e1", type: "Episode", ticks: 100_000_000)
            var fresh = summary
            fresh["MediaSources"] = ids.map { ["Id": $0, "RequiresOpening": $0 == "needs-open"] as [String: Any] }
            let lock = NSLock()
            var reads = 0
            BrowseProtocol.handler = { _ in
                lock.withLock {
                    reads += 1
                    return .init(body: reads == 1 ? fresh : summary)
                }
            }
            model.requestEpisodePlayback(try decode(summary), fromBeginning: true)
            try await wait { model.detail?.id == "e1" && !model.detailLoading }
            XCTAssertEqual(model.detail?.mediaSources.map(\.id), ids)
            XCTAssertEqual(lock.withLock { reads }, 1, "Opening the choice cannot reload and discard its fresh versions")
            XCTAssertTrue(model.detailStartsFromBeginning)
            XCTAssertEqual(launches, 0)
            XCTAssertNil(model.recoveryPrompt)
            XCTAssertNil(model.resumeLoadingID)
            XCTAssertTrue(model.player === active && active.isActive && !active.stopping)
            if ids.contains("available") {
                let sources = try XCTUnwrap(model.detail?.mediaSources)
                XCTAssertEqual(MediaDetailInformation.versionIndex(id: "available", sources: sources), 2)
                XCTAssertNil(MediaDetailInformation.versionIndex(id: "needs-open", sources: sources))
                XCTAssertNil(MediaDetailInformation.versionIndex(id: "bad cut", sources: sources))
            }
            model.goBackFromDetail()
            XCTAssertFalse(model.detailStartsFromBeginning)
            await model.shutdown()
        }
    }

    func testKnownVersionChoicesSurviveMissingFreshSourcesWhileUndeclaredVersionsNegotiate() async throws {
        var launches: [(String?, Int64)] = []
        let (model, connection) = makeModel(launch: { _, _, _, source, ticks in launches.append((source, ticks)) })
        let active = NativePlaybackController(item: try decode(item("previous")), connection: connection,
                                              client: try model.client(for: connection)) { _, _ in true }
        model.player = active
        var summary = item("movie", ticks: 900_000_000)
        summary["MediaSources"] = [["Id": "cut-a"], ["Id": "cut-b"]]
        let fresh = item("movie", ticks: 200_000_000)
        BrowseProtocol.handler = { _ in .init(body: fresh) }
        model.resumeWatching(try decode(summary))
        try await wait { model.resumeLoadingID == nil }
        XCTAssertTrue(launches.isEmpty)
        XCTAssertTrue(active.isActive && !active.stopping)
        XCTAssertEqual(model.detail?.mediaSources.map(\.id), ["cut-a", "cut-b"])
        XCTAssertEqual(model.detail?.userData.playbackPositionTicks, 200_000_000)
        model.requestPlayback(try XCTUnwrap(model.detail), mediaSourceID: "cut-b")
        try await wait { launches.count == 1 }
        XCTAssertEqual(launches.first?.0, "cut-b")
        XCTAssertEqual(launches.first?.1, 200_000_000)
        model.dismissDetail()
        model.resumeWatching(try decode(fresh))
        try await wait { launches.count == 2 }
        XCTAssertNil(launches.last?.0)
        XCTAssertNil(model.detail)
        await model.shutdown()
    }

    func testRestartedContinuingCannotPickADefaultWhenKnownVersionsAreMissingOnline() async throws {
        var launches: [(String?, Int64)] = []
        let (model, connection) = makeModel(launch: { _, _, _, source, ticks in launches.append((source, ticks)) })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory); BrowseProtocol.handler = nil }
        var summary = item("movie", ticks: 900_000_000)
        summary["MediaSources"] = [["Id": "cut-a"], ["Id": "cut-b"]]
        let store = ContinuingCache(directory: directory)
        store.save(.init(libraryIDs: ["library"], homeLibraryID: nil, items: [try decode(summary)]), scope: .all, for: connection)
        await store.flush()
        let reopened = await ContinuingCache(directory: directory).load(.all, for: connection)
        let cached = try XCTUnwrap(reopened?.items.first)
        XCTAssertTrue(cached.mediaSources.isEmpty && cached.requiresVersionReadback)
        let incomplete = item("movie", ticks: 200_000_000)
        BrowseProtocol.handler = { _ in .init(body: incomplete) }
        model.resumeWatching(cached)
        try await wait { model.resumeLoadingID == nil }
        let pending = try XCTUnwrap(model.detail)
        XCTAssertTrue(pending.requiresVersionReadback)
        XCTAssertEqual(pending.userData.playbackPositionTicks, 200_000_000)
        model.requestPlayback(pending)
        XCTAssertFalse(model.launchingPlayback)
        XCTAssertTrue(launches.isEmpty)

        var fresh = item("movie", ticks: 300_000_000)
        fresh["MediaSources"] = [["Id": "current"]]
        BrowseProtocol.handler = { _ in .init(body: fresh) }
        model.showDetail(pending)
        try await wait { !model.detailLoading }
        let confirmed = try XCTUnwrap(model.detail)
        XCTAssertFalse(confirmed.requiresVersionReadback)
        XCTAssertEqual(confirmed.mediaSources.map(\.id), ["current"])
        model.requestPlayback(confirmed, mediaSourceID: "current")
        try await wait { launches.count == 1 }
        XCTAssertEqual(launches.first?.0, "current")
        XCTAssertEqual(launches.first?.1, 300_000_000)
        await model.shutdown()
    }

    func testDirectDetailPreservesVersionChoiceUntilFreshSourcesReplaceIt() async throws {
        let (model, _) = makeModel()
        var summary = item("movie", ticks: 900_000_000)
        summary["MediaSources"] = [["Id": "cut-a"], ["Id": "cut-b"]]
        let omitted = item("movie", ticks: 200_000_000)
        BrowseProtocol.handler = { _ in .init(body: omitted) }
        model.showDetail(try decode(summary))
        try await wait { !model.detailLoading }
        let detail = try XCTUnwrap(model.detail)
        XCTAssertEqual(detail.userData.playbackPositionTicks, 200_000_000)
        XCTAssertEqual(detail.mediaSources.map(\.id), ["cut-a", "cut-b"])
        var selection = PlaybackVersionSelection()
        selection.update(sources: detail.mediaSources)
        XCTAssertTrue(selection.requiresChoice)
        selection.select("cut-b")

        var replacement = item("movie", ticks: 300_000_000)
        replacement["MediaSources"] = [["Id": "cut-a"]]
        BrowseProtocol.handler = { _ in .init(body: replacement) }
        model.showDetail(detail)
        try await wait { !model.detailLoading }
        let updated = try XCTUnwrap(model.detail)
        XCTAssertEqual(updated.userData.playbackPositionTicks, 300_000_000)
        XCTAssertEqual(updated.mediaSources.map(\.id), ["cut-a"])
        selection.update(sources: updated.mediaSources)
        XCTAssertTrue(selection.requiresChoice, "Losing the selected cut must require confirmation of its replacement")
        XCTAssertTrue(selection.id.isEmpty)
        await model.shutdown()
    }

    func testResumeVersionChoiceSurvivesRepeatedToolbarRefresh() async throws {
        var launches = 0
        let (model, _) = makeModel(launch: { _, _, _, _, _ in launches += 1 })
        model.selectedLibraryID = "library"
        var summary = item("movie", ticks: 900_000_000)
        summary["MediaSources"] = [["Id": "cut-a"], ["Id": "cut-b"]]
        let preflight = item("movie", ticks: 200_000_000)
        BrowseProtocol.handler = { _ in .init(body: preflight) }
        model.resumeWatching(try decode(summary))
        try await wait { model.resumeLoadingID == nil && !model.detailLoading }
        XCTAssertEqual(model.detail?.mediaSources.map(\.id), ["cut-a", "cut-b"])
        var selection = PlaybackVersionSelection()
        for ticks in [Int64(300_000_000), 400_000_000] {
            let fresh = item("movie", ticks: ticks)
            BrowseProtocol.handler = { request in
                let path = request.url!.path
                if path.hasSuffix("/Items/movie") { return .init(body: fresh) }
                if path.hasSuffix("/Views") { return .init(body: ["Items": [["Id": "library", "Name": "Movies"]]]) }
                return .init(body: ["Items": [], "TotalRecordCount": 0])
            }
            model.refreshFromToolbar()
            XCTAssertTrue(model.isToolbarRefreshing)
            try await wait { !model.isToolbarRefreshing && !model.detailLoading }
            let detail = try XCTUnwrap(model.detail)
            XCTAssertEqual(detail.userData.playbackPositionTicks, ticks)
            XCTAssertEqual(detail.mediaSources.map(\.id), ["cut-a", "cut-b"])
            selection.update(sources: detail.mediaSources)
            XCTAssertTrue(selection.requiresChoice)
            XCTAssertTrue(selection.id.isEmpty)
            XCTAssertEqual(launches, 0)
        }
        await model.shutdown()
    }

    func testMissingFreshSourcesDoNotBypassKnownUnplayableVersion() async throws {
        for id in ["bad cut", "needs-open"] {
            var launches = 0
            let (model, connection) = makeModel(launch: { _, _, _, _, _ in launches += 1 })
            let active = NativePlaybackController(item: try decode(item("previous")), connection: connection,
                                                  client: try model.client(for: connection)) { _, _ in true }
            model.player = active
            var summary = item("episode", type: "Episode")
            summary["MediaSources"] = [["Id": id, "RequiresOpening": id == "needs-open"] as [String: Any]]
            let target = try decode(summary)
            let fresh = item("episode", type: "Episode", ticks: 200_000_000)
            BrowseProtocol.handler = { _ in .init(body: fresh) }
            model.showDetail(target)
            try await wait { !model.detailLoading }
            XCTAssertEqual(model.detail?.mediaSources, target.mediaSources)
            model.dismissDetail()
            model.requestEpisodePlayback(target, fromBeginning: true)
            try await wait { model.resumeLoadingID == nil }
            let detail = try XCTUnwrap(model.detail)
            XCTAssertEqual(detail.mediaSources, target.mediaSources)
            XCTAssertEqual(detail.userData.playbackPositionTicks, 200_000_000)
            var selection = PlaybackVersionSelection()
            selection.update(sources: detail.mediaSources)
            XCTAssertTrue(selection.requiresChoice)
            XCTAssertEqual(launches, 0)
            XCTAssertTrue(model.player === active && active.isActive && !active.stopping)
            await model.shutdown()
        }
    }

    func testDeniedPreflightClearsHistoryWithoutReopeningTheUnauthorizedSummary() async throws {
        for code in [401, 403] {
            var launches = 0
            let (model, _) = makeModel(launch: { _, _, _, _, _ in launches += 1 })
            let summary = item("e1", type: "Episode", ticks: 70_000_000)
            BrowseProtocol.handler = { _ in .init(body: summary) }
            model.showDetail(try decode(summary))
            try await wait { !model.detailLoading }
            model.navigateBack()
            XCTAssertTrue(model.canNavigateForward)
            let lock = NSLock()
            var reads = 0
            BrowseProtocol.handler = { _ in
                lock.withLock {
                    reads += 1
                    return reads == 1 ? .init(status: code, body: [:]) : .init(body: summary)
                }
            }
            model.requestEpisodePlayback(try decode(summary), fromBeginning: true)
            try await wait { model.resumeLoadingID == nil && !model.detailLoading }
            XCTAssertNotNil(model.errorMessage)
            XCTAssertNil(model.detail)
            XCTAssertFalse(model.canNavigateBack)
            XCTAssertFalse(model.canNavigateForward)
            XCTAssertEqual(launches, 0)
            XCTAssertEqual(lock.withLock { reads }, 1)
            await model.shutdown()
        }
    }

    func testDetailAndPreflightRejectDifferentTypeOrSeriesForSameItemID() async throws {
        var launches = 0
        let (model, _) = makeModel(launch: { _, _, _, _, _ in launches += 1 })
        var episode = item("e1", type: "Episode")
        episode["ParentId"] = "season-1"
        let original = try decode(episode)
        installSeries(episodes: [episode])
        model.showDetail(try decode(item("show", type: "Series")))
        try await wait { !model.seriesLoading && !model.detailLoading }
        var unknownParent = try XCTUnwrap(model.episodes.first)
        unknownParent.seriesID = nil
        var otherSeries = episode
        otherSeries["SeriesId"] = "foreign"
        var mismatches = [(unknownParent, otherSeries), (original, otherSeries),
                          (original, item("e1")), (try decode(item("e1")), episode)]
        // A server may reuse an ID within the same series. Each conflicting
        // season or episode field is sufficient even when all others agree.
        let reassigned: [(String, Any)] = [
            ("SeasonId", "season-2"), ("ParentId", "season-2"),
            ("ParentIndexNumber", 2), ("IndexNumber", 3)
        ]
        for (key, value) in reassigned {
            var wrong = episode
            wrong[key] = value
            mismatches.append((original, wrong))
        }
        for (summary, wrong) in mismatches {
            model.errorMessage = nil
            BrowseProtocol.handler = { _ in .init(body: wrong) }
            model.resumeWatching(summary)
            try await wait { model.resumeLoadingID == nil }
            XCTAssertNotNil(model.errorMessage)
            XCTAssertEqual(launches, 0)
            model.errorMessage = nil
            model.showDetail(summary)
            try await wait { !model.detailLoading }
            XCTAssertNotNil(model.errorMessage)
            XCTAssertEqual(model.detail, summary)
        }

        // Omitted fields are common on detail endpoints and are not a conflict.
        var partial = episode
        for (key, _) in reassigned { partial[key] = nil }
        partial["Name"] = "Fresh title"
        model.errorMessage = nil
        BrowseProtocol.handler = { _ in .init(body: partial) }
        model.showDetail(original)
        try await wait { !model.detailLoading }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.detail?.name, "Fresh title")
        // A partial read must not erase the identity needed by the next refresh.
        let refreshed = try XCTUnwrap(model.detail)
        let renumbered = item("e1", type: "Episode", episode: 3)
        BrowseProtocol.handler = { _ in .init(body: renumbered) }
        model.showDetail(refreshed)
        try await wait { !model.detailLoading }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.detail?.name, "Fresh title")
        model.errorMessage = nil
        BrowseProtocol.handler = { _ in .init(body: partial) }
        model.requestEpisodePlayback(original, fromBeginning: true)
        try await wait { model.resumeLoadingID == nil && !model.launchingPlayback }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(launches, 1)
        await model.shutdown()
    }

    func testCombinedEpisodeKeepsKnownEndAcrossPartialDetailAndRejectsChangedRange() async throws {
        let (model, _) = makeModel()
        var combined = item("e2", type: "Episode", episode: 2)
        combined["IndexNumberEnd"] = 3
        var sparse = combined
        sparse.removeValue(forKey: "IndexNumberEnd")
        sparse["Name"] = "Episodes 2–3"
        BrowseProtocol.handler = { _ in .init(body: sparse) }
        model.showDetail(try decode(combined))
        try await wait { !model.detailLoading }
        let refreshed = try XCTUnwrap(model.detail)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(refreshed.name, "Episodes 2–3")
        XCTAssertEqual(refreshed.indexNumberEnd, 3)

        var changed = combined
        changed["IndexNumberEnd"] = 4
        BrowseProtocol.handler = { _ in .init(body: changed) }
        model.showDetail(refreshed)
        try await wait { !model.detailLoading }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.detail, refreshed)
        await model.shutdown()
    }

    func testChangingEpisodeGroupClearsOnlyAnOutOfGroupPreview() async throws {
        let (model, _) = makeModel()
        let episodes = (1...21).map { item("e\($0)", type: "Episode", episode: $0) }
        installSeries(episodes: episodes)
        model.showDetail(try decode(item("show", type: "Series")))
        try await wait { !model.seriesLoading && !model.detailLoading }
        let episode = try XCTUnwrap(model.episodes.last)
        model.preview(episode)
        model.selectEpisodeBatch(2)
        XCTAssertEqual(model.previewEpisode?.id, "e21")
        model.showDetail(episode)
        try await wait { !model.detailLoading }
        model.goBackFromDetail()
        try await wait { !model.seriesLoading && !model.detailLoading }
        XCTAssertEqual(model.previewEpisode?.id, "e21")
        XCTAssertEqual(model.seriesPresentation.batch, 2)
        model.selectEpisodeBatch(1)
        XCTAssertNil(model.previewEpisode)
        XCTAssertNil(model.seriesPresentation.selectedEpisodeID)
        XCTAssertEqual(model.seriesPlaybackCandidate?.id, "e1")
        await model.shutdown()
    }

    func testMinimumServerTicksClampToZeroBeforeRecoveryComparison() async throws {
        var launches: [Int64] = []
        let (model, connection) = makeModel(launch: { _, _, _, _, ticks in launches.append(ticks) })
        let fresh = item("movie", ticks: Int64.min)
        BrowseProtocol.handler = { _ in .init(body: fresh) }
        XCTAssertTrue(model.saveRecovery(item: "movie", connection: connection, ticks: 80_000_000, confirmed: false))
        model.requestPlayback(try decode(item("movie")))
        try await wait { model.recoveryPrompt != nil }
        XCTAssertEqual(model.recoveryPrompt?.remoteTicks, 0)
        XCTAssertEqual(model.recoveryPrompt?.localTicks, 80_000_000)
        model.chooseRecovery(local: false)
        try await wait { launches == [0] }
        await model.shutdown()
    }

    func testEpisodeRestartChoiceRetainsSequenceAndAllowsExplicitResumeRecovery() async throws {
        var launches: [Int64] = []
        let (model, connection) = makeModel(launch: { _, _, _, _, ticks in launches.append(ticks) })
        var second = item("e2", type: "Episode", season: 2, episode: 1, ticks: 140_000_000)
        second["MediaSources"] = [["Id": "a"], ["Id": "b"]]
        installSeries(episodes: [item("e1", type: "Episode"), second])
        model.showDetail(try decode(item("show", type: "Series")))
        try await wait { !model.seriesLoading && !model.detailLoading }
        model.selectSeason("season-2")
        let target = try XCTUnwrap(model.episodes.first)
        model.preview(target)
        XCTAssertTrue(model.saveRecovery(item: target.id, connection: connection, ticks: 900_000_000, confirmed: false))
        model.requestEpisodePlayback(target, fromBeginning: true)
        try await wait { model.detail?.id == target.id && !model.detailLoading }
        XCTAssertTrue(model.detailStartsFromBeginning)
        // Explicitly choosing the alternative resume action must still detect
        // a local/server conflict and keep both seasons for adjacent playback.
        model.requestPlayback(try XCTUnwrap(model.detail), mediaSourceID: "b", fromBeginning: false)
        try await wait { model.recoveryPrompt != nil }
        XCTAssertFalse(model.detailStartsFromBeginning)
        let prompt = try XCTUnwrap(model.recoveryPrompt)
        XCTAssertEqual(prompt.mediaSourceID, "b")
        XCTAssertEqual(prompt.sequence?.orderedEpisodes.map(\.id), ["e1", "e2"])
        XCTAssertEqual(prompt.localTicks, 900_000_000)
        XCTAssertEqual(prompt.remoteTicks, 140_000_000)
        XCTAssertTrue(launches.isEmpty)
        model.chooseRecovery(local: false)
        try await wait { launches == [140_000_000] }
        model.goBackFromDetail()
        try await wait { model.detail?.id == "show" && !model.seriesLoading }
        XCTAssertEqual(model.selectedSeasonID, "season-2")
        XCTAssertEqual(model.previewEpisode?.id, target.id)
        await model.shutdown()
    }

    func testEpisodeRestartRejectsChangedSeriesAccountAndCancelledPage() async throws {
        for scenario in ["other-series", "other-account", "left-page"] {
            var launches = 0
            let (model, _) = makeModel(launch: { _, _, _, _, _ in launches += 1 })
            let summary = item("e1", type: "Episode", ticks: 140_000_000)
            var fresh = summary
            fresh["MediaSources"] = [["Id": "cut"]]
            if scenario == "other-series" { fresh["SeriesId"] = "wrong-series" }
            BrowseProtocol.handler = { _ in .init(body: fresh, delay: 0.1) }
            model.requestEpisodePlayback(try decode(summary), fromBeginning: true)
            try await Task.sleep(for: .milliseconds(20))
            if scenario == "other-account" { model.saved.connections[0].userID = "replacement" }
            if scenario == "left-page" { model.page = "library" }
            try await wait { model.resumeLoadingID == nil }
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertEqual(launches, 0, scenario)
            XCTAssertNil(model.detail, scenario)
            XCTAssertNil(model.recoveryPrompt, scenario)
            XCTAssertFalse(model.detailStartsFromBeginning, scenario)
            if scenario == "other-series" { XCTAssertNotNil(model.errorMessage) }
            await model.shutdown()
        }
    }

    func testContinueFocusesActiveVersionRatherThanRestartingWithAutomaticSource() async throws {
        var focused = 0, launches = 0
        let (model, connection) = makeModel(focus: { focused += 1 }, launch: { _, _, _, _, _ in launches += 1 })
        let movie = try decode(item("movie", ticks: 100_000_000))
        BrowseProtocol.handler = { _ in .init(status: 500, body: [:], delay: 0.3) }
        let controller = NativePlaybackController(item: movie, connection: connection, client: try model.client(for: connection)) { _, _ in true }
        model.player = controller
        let loading = Task { await controller.load(mode: .automatic, mediaSourceID: "chosen-version", startTicks: 100_000_000) }
        try await wait { controller.requestedMediaSourceID == "chosen-version" }
        model.resumeWatching(movie)
        XCTAssertEqual(focused, 1); XCTAssertEqual(launches, 0)
        XCTAssertTrue(controller.isActive); XCTAssertNil(model.resumeLoadingID); XCTAssertFalse(model.launchingPlayback)
        loading.cancel(); await loading.value
        await controller.stop()
    }

    func testMovieContinueStillRequiresRecoveryChoice() async throws {
        var launched: [Int64] = []
        let (model, connection) = makeModel(launch: { _, _, _, _, ticks in launched.append(ticks) })
        XCTAssertTrue(model.saveRecovery(item: "movie", connection: connection, ticks: 800_000_000, confirmed: false))
        let movie = item("movie", ticks: 120_000_000)
        BrowseProtocol.handler = { _ in .init(body: movie) }
        model.resumeWatching(try decode(movie))
        try await wait { model.recoveryPrompt != nil }
        XCTAssertTrue(launched.isEmpty); XCTAssertNil(model.resumeLoadingID)
        model.chooseRecovery(local: true)
        try await wait { launched == [800_000_000] }
        XCTAssertNil(model.detail)
    }

    func testLeavingPageCancelsPendingResumeRecovery() async throws {
        var launched = false
        let (model, connection) = makeModel(launch: { _, _, _, _, _ in launched = true })
        XCTAssertTrue(model.saveRecovery(item: "movie", connection: connection, ticks: 800_000_000, confirmed: false))
        let movie = item("movie", ticks: 120_000_000)
        BrowseProtocol.handler = { _ in .init(body: movie) }
        model.resumeWatching(try decode(movie))
        try await wait { model.recoveryPrompt != nil }
        model.page = "library"
        model.chooseRecovery(local: true)
        XCTAssertNil(model.recoveryPrompt); XCTAssertFalse(launched)
    }

    func testSeriesContinueResolvesConcreteEpisodeNeverParentProgress() async throws {
        var launched: [(String, Int64)] = []
        let (model, _) = makeModel(launch: { item, _, _, _, ticks in launched.append((item.id, ticks)) })
        installSeries(episodes: [item("e1", type: "Episode", played: true), item("e2", type: "Episode", episode: 2, ticks: 170_000_000)])
        model.resumeWatching(try decode(item("show", type: "Series", ticks: 999_000_000)))
        try await wait { launched.count == 1 }
        XCTAssertEqual(launched.first?.0, "e2"); XCTAssertEqual(launched.first?.1, 170_000_000)
        XCTAssertNil(model.detail)
    }

    func testAmbiguousSeriesContinueOpensDetailsWithoutStartingAnEpisode() async throws {
        var launched = false
        let (model, _) = makeModel(launch: { _, _, _, _, _ in launched = true })
        installSeries(episodes: [item("e1", type: "Episode", ticks: 100_000_000), item("e2", type: "Episode", episode: 2, ticks: 200_000_000)])
        model.resumeWatching(try decode(item("show", type: "Series", ticks: 999_000_000)))
        try await wait { model.detail?.id == "show" && !model.seriesLoading }
        XCTAssertFalse(launched); XCTAssertNil(model.resumeLoadingID)
        XCTAssertEqual(model.detailBackTitle, "返回首页")
    }

    func testPositiveSeriesProgressWithoutPlayedStateFallsBackToDetails() async throws {
        var launched = false
        let (model, _) = makeModel(launch: { _, _, _, _, _ in launched = true })
        var episode = item("e1", type: "Episode")
        episode["UserData"] = ["PlaybackPositionTicks": 170_000_000]
        installSeries(episodes: [episode])
        model.resumeWatching(try decode(item("show", type: "Series", ticks: 999_000_000)))
        try await wait { model.detail?.id == "show" && !model.seriesLoading }
        XCTAssertFalse(launched); XCTAssertNil(model.resumeLoadingID)
    }

    func testSeriesResolutionCannotLaunchAfterChangingPage() async throws {
        var launched = false
        let (model, _) = makeModel(launch: { _, _, _, _, _ in launched = true })
        installSeries(episodes: [item("e1", type: "Episode", ticks: 100_000_000)], delay: 0.2)
        model.resumeWatching(try decode(item("show", type: "Series", ticks: 999_000_000)))
        try await Task.sleep(for: .milliseconds(30))
        model.page = "library"
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(launched); XCTAssertNil(model.detail); XCTAssertNil(model.resumeLoadingID)
    }

    func testPlayableResumeCannotLaunchAfterChangingLibrary() async throws {
        var launched = false
        let (model, _) = makeModel(launch: { _, _, _, _, _ in launched = true })
        model.libraries = [.init(id: "library", name: "Movies"), .init(id: "other", name: "Other")]
        model.selectedLibraryID = "library"
        let movie = item("movie", ticks: 100_000_000)
        BrowseProtocol.handler = { request in
            if request.url!.lastPathComponent == "movie" { return .init(body: movie, delay: 0.2) }
            return .init(body: ["Items": [], "TotalRecordCount": 0])
        }
        model.resumeWatching(try decode(movie))
        try await Task.sleep(for: .milliseconds(30))
        model.changeLibrary("other")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(launched); XCTAssertNil(model.resumeLoadingID)
        XCTAssertEqual(model.selectedLibraryID, "other")
    }

    func testWindowHistoryTraversesPagesAndRealLibrariesAndDropsAbandonedBranch() async throws {
        BrowseProtocol.handler = { _ in .init(body: ["Items": [], "TotalRecordCount": 0]) }
        let (model, _) = makeModel()
        model.libraries = [.init(id: "library", name: "甲"), .init(id: "other", name: "乙")]
        model.changeLibrary("library")
        XCTAssertFalse(model.canNavigateBack)
        model.navigate(to: "recent")
        model.navigate(to: "library", libraryID: "other")
        model.query = "library-specific"
        model.favoritesOnly = true
        model.navigate(to: "library", libraryID: "library")
        model.navigate(to: "library", libraryID: "library")

        for (page, library) in [("library", "other"), ("recent", "library"), ("home", "library")] {
            XCTAssertTrue(model.canNavigateBack)
            model.navigateBack()
            XCTAssertEqual(model.page, page)
            XCTAssertEqual(model.selectedLibraryID, library)
            if library == "other" {
                XCTAssertEqual(model.query, "library-specific")
                XCTAssertTrue(model.favoritesOnly)
            }
        }
        XCTAssertFalse(model.canNavigateBack)
        model.navigateForward()
        XCTAssertEqual(model.page, "recent")
        model.navigateForward()
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.selectedLibraryID, "other")
        model.page = "servers"
        XCTAssertFalse(model.canNavigateForward)
        model.navigateBack()
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.selectedLibraryID, "other")
        await model.shutdown()
    }

    func testWindowHistoryRestoresNestedDetailAndItsSelectedSeasonAcrossPageNavigation() async throws {
        let second = item("e2", type: "Episode", season: 2)
        installSeries(episodes: [second])
        let (model, _) = makeModel()
        model.navigate(to: "library")
        model.showDetail(try decode(item("show", type: "Series")))
        try await wait { model.seasons.count == 2 }
        model.selectSeason("season-2")
        model.showDetail(try decode(second))
        model.navigate(to: "servers")
        model.navigateBack()
        XCTAssertEqual(model.detail?.id, "e2")
        XCTAssertEqual(model.detailBackTargetID, "show")
        model.goBackFromDetail()
        try await wait { model.detail?.id == "show" && model.selectedSeasonID == "season-2" }
        model.navigateBack()
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.page, "library")
        model.navigateForward()
        try await wait { model.detail?.id == "show" && model.selectedSeasonID == "season-2" }
        model.navigateForward()
        XCTAssertEqual(model.detail?.id, "e2")
        model.navigateForward()
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.page, "servers")
        XCTAssertFalse(model.canNavigateForward)
        await model.shutdown()
    }

    func testBackAndForwardRestoreSameLibraryFiltersAndSortWithoutChangingSavedSort() async throws {
        let (model, connection) = makeModel()
        model.libraries = [.init(id: "library", name: "Movies")]
        model.selectedLibraryID = "library"
        model.navigate(to: "library")
        model.query = "first"; model.filterYear = 1999; model.filterGenre = "Drama"
        model.watchFilter = .unwatched; model.favoritesOnly = true; model.sortOrder = .yearDescending
        model.navigate(to: "home")
        model.navigate(to: "library")
        model.query = "second"; model.filterYear = 2010; model.filterGenre = nil
        model.watchFilter = .watched; model.favoritesOnly = false; model.sortOrder = .nameDescending
        model.switchConnection(connection.id)
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.query, "second")
        let savedSort = model.saved.librarySortPreferences
        XCTAssertEqual(savedSort.first?.sort, .nameDescending)
        model.navigateBack()
        XCTAssertEqual(model.page, "home")
        model.navigateBack()
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.query, "first"); XCTAssertEqual(model.filterYear, 1999)
        XCTAssertEqual(model.filterGenre, "Drama"); XCTAssertEqual(model.watchFilter, .unwatched)
        XCTAssertTrue(model.favoritesOnly); XCTAssertEqual(model.sortOrder, .yearDescending)
        XCTAssertEqual(model.saved.librarySortPreferences, savedSort)
        model.navigateForward()
        model.navigateForward()
        XCTAssertEqual(model.query, "second"); XCTAssertEqual(model.filterYear, 2010)
        XCTAssertNil(model.filterGenre); XCTAssertEqual(model.watchFilter, .watched)
        XCTAssertFalse(model.favoritesOnly); XCTAssertEqual(model.sortOrder, .nameDescending)
        XCTAssertEqual(model.saved.librarySortPreferences, savedSort)
        await model.shutdown()
    }

    func testHistoryCannotReplayDetailOrForwardAcrossLostLibraryAccessOrServerSwitch() async throws {
        let (model, connection) = makeModel()
        BrowseProtocol.handler = { _ in .init(body: ["Items": [], "TotalRecordCount": 0]) }
        model.libraries = [.init(id: "library", name: "甲"), .init(id: "other", name: "乙")]
        model.selectedLibraryID = "library"
        model.navigate(to: "library", libraryID: "other")
        model.showDetail(try decode(item("private-movie")))
        model.navigateBack()
        XCTAssertTrue(model.canNavigateForward)
        model.libraries.removeAll { $0.id == "other" }
        XCTAssertFalse(model.canNavigateForward)
        XCTAssertFalse(model.canNavigateBack)
        model.navigateForward()
        XCTAssertNil(model.detail)

        model.selectedLibraryID = "library"
        model.navigate(to: "servers")
        model.navigateBack()
        XCTAssertTrue(model.canNavigateForward)
        var other = connection
        other.id = UUID()
        other.userID = "other-account"
        model.saved.connections.append(other)
        model.switchConnection(other.id)
        XCTAssertFalse(model.canNavigateBack)
        XCTAssertFalse(model.canNavigateForward)
        model.switchConnection(connection.id)
        model.navigateForward()
        XCTAssertFalse(model.canNavigateForward)
        XCTAssertEqual(model.page, "home")
        XCTAssertNil(model.detail)
        await model.shutdown()
    }

    func testExplicitPermissionDenialOnReopenedDetailEvictsCachedNavigation() async throws {
        let (model, _) = makeModel()
        let movie = item("private-movie")
        BrowseProtocol.handler = { _ in .init(body: movie) }
        model.showDetail(try decode(movie))
        try await wait { !model.detailLoading }
        model.navigateBack()
        XCTAssertTrue(model.canNavigateForward)
        BrowseProtocol.handler = { _ in .init(status: 403, body: [:]) }
        model.navigateForward()
        try await wait { !model.detailLoading && model.errorMessage != nil }
        XCTAssertNil(model.detail)
        XCTAssertTrue(model.canBrowseCurrentMedia, "A denied individual detail does not revoke an entire catalog")
        XCTAssertFalse(model.canNavigateBack)
        XCTAssertFalse(model.canNavigateForward)
        await model.shutdown()
    }

    func testNestedBackRestoresSeasonFiltersAndCorrectOriginWithoutRefreshDuplicates() async throws {
        let first = item("e1", type: "Episode"), second = item("e2", type: "Episode", season: 2)
        installSeries(episodes: [first, second]); let (model, _) = makeModel()
        model.page = "library"; model.query = "needle"; model.filterYear = 2025; model.favoritesOnly = true
        let show = try decode(item("show", type: "Series"))
        model.showDetail(show)
        try await wait { model.seasons.count == 2 && !model.seriesLoading }
        model.selectSeason("season-2")
        model.showDetail(show)
        try await wait { model.selectedSeasonID == "season-2" && !model.seriesLoading }
        model.showDetail(try decode(second))
        try await wait { !model.detailLoading }
        XCTAssertEqual(model.detailBackTitle, "返回剧集")
        XCTAssertEqual(model.detailBackTargetID, "show")
        XCTAssertTrue(model.hasDetailHistory(itemID: "show"))
        model.goBackFromDetail()
        try await wait { model.detail?.id == "show" && model.selectedSeasonID == "season-2" && !model.seriesLoading }
        XCTAssertEqual(model.episodes.map(\.id), ["e2"])
        XCTAssertEqual(model.detailBackTitle, "返回片库")
        XCTAssertNil(model.detailBackTargetID)
        XCTAssertFalse(model.hasDetailHistory(itemID: "show"))
        model.goBackFromDetail()
        XCTAssertNil(model.detail); XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.query, "needle"); XCTAssertEqual(model.filterYear, 2025); XCTAssertTrue(model.favoritesOnly)
    }

    func testAllEpisodesHistoryReusesLiveSequenceAndRestoresEachSeasonAndPreview() async throws {
        let (model, _) = makeModel()
        let rows = (1...12).map { item("second-\($0)", type: "Episode", season: 2, episode: $0) }
        installSeries(episodes: [item("first", type: "Episode")] + rows)
        let respond = try XCTUnwrap(BrowseProtocol.handler)
        let requests = BrowseRequestRecorder()
        BrowseProtocol.handler = { request in
            requests.record(request.url!.path)
            return respond(request)
        }
        model.showDetail(try decode(item("show", type: "Series")), fromHero: true)
        try await wait { !model.seriesLoading && !model.detailLoading }
        model.selectSeason("season-2")
        model.preview(try XCTUnwrap(model.episodes.last))
        model.showAllEpisodes()
        model.selectSeason("season-1")
        let initialRequests = requests.paths
        for _ in 0..<2 {
            model.navigateBack()
            XCTAssertFalse(model.seriesLoading || model.detailLoading)
            try await wait { !model.seriesLoading && !model.detailLoading }
            XCTAssertEqual(model.selectedSeasonID, "season-2")
            XCTAssertEqual(model.seriesPresentation.batch, 1)
            XCTAssertEqual(model.previewEpisode?.id, "second-12")
            XCTAssertFalse(model.seriesPresentation.showsAll)
            XCTAssertTrue(model.detailFromHero)
            model.navigateForward()
            XCTAssertFalse(model.seriesLoading || model.detailLoading)
            try await wait { !model.seriesLoading && !model.detailLoading }
            XCTAssertTrue(model.seriesPresentation.showsAll)
            XCTAssertEqual(model.selectedSeasonID, "season-1")
            XCTAssertEqual(model.episodes.map(\.id), ["first"])
            XCTAssertNil(model.previewEpisode)
        }
        XCTAssertEqual(requests.paths, initialRequests, "Opening the same show's grid must not re-fetch the whole show")
        await model.shutdown()
    }

    func testGridHistoryCannotRestoreAnEpisodeReassignedOnRefreshOrAfterRevocation() async throws {
        let (model, _) = makeModel()
        model.libraries = [.init(id: "library", name: "Shows")]
        model.selectedLibraryID = "library"
        let series = try decode(item("show", type: "Series"))
        let first = item("first", type: "Episode")
        installSeries(episodes: [first, item("same", type: "Episode", season: 2, episode: 12)])
        model.showDetail(series)
        try await wait { !model.seriesLoading && !model.detailLoading }
        model.selectSeason("season-2")
        model.preview(try XCTUnwrap(model.episodes.first))
        model.showAllEpisodes()
        model.selectSeason("season-1")
        installSeries(episodes: [first, item("same", type: "Episode", season: 2, episode: 5)])
        model.showDetail(series)
        try await wait { !model.seriesLoading && !model.detailLoading }
        model.navigateBack()
        XCTAssertEqual(model.selectedSeasonID, "season-2")
        XCTAssertEqual(model.episodes.first?.indexNumber, 5)
        XCTAssertNil(model.previewEpisode, "An id reused for a different episode cannot inherit the old preview")
        XCTAssertTrue(model.canNavigateForward)
        model.libraries = []
        model.navigateForward()
        XCTAssertFalse(model.canNavigateForward)
        XCTAssertNil(model.detail)
        XCTAssertTrue(model.episodes.isEmpty)
        await model.shutdown()
    }

    func testViewAllFromStandaloneEpisodeUsesItsSeasonOrAllForUnresolvedMembership() async throws {
        let target = item("source", type: "Episode", season: 2)
        var orphan = target
        orphan["SeasonId"] = nil
        orphan["ParentIndexNumber"] = nil
        for (rows, expected) in [([target], "season-2"), ([orphan], ""), ([], "")] {
            let (model, _) = makeModel()
            installSeries(episodes: [item("first", type: "Episode")] + rows)
            let episode = try decode(target)
            model.detail = episode
            model.showSeries(for: episode) { series in model.showDetail(series) }
            try await wait { model.detail?.id == "show" && !model.seriesLoading && !model.detailLoading }
            XCTAssertTrue(model.seriesPresentation.showsAll)
            XCTAssertEqual(model.selectedSeasonID, expected)
            XCTAssertEqual(model.episodes.count, expected.isEmpty ? rows.count + 1 : rows.count)
            XCTAssertEqual(model.detailBackTargetID, episode.id)
            await model.shutdown()
        }
    }

    func testStandaloneEpisodeRetryResolvesItsSeasonOnlyAfterVerifyingTheNewEpisode() async throws {
        let source = item("source", type: "Episode", season: 2, episode: 5)
        for number in [5, 6] {
            let (model, _) = makeModel()
            installSeries(episodes: [], episodesStatus: 500)
            let episode = try decode(source)
            model.detail = episode
            model.showSeries(for: episode) { model.showDetail($0) }
            try await wait { model.detail?.id == "show" && !model.seriesLoading && !model.detailLoading }
            XCTAssertNotNil(model.seriesError)
            XCTAssertTrue(model.episodes.isEmpty)

            installSeries(episodes: [item("first", type: "Episode"),
                                     item("source", type: "Episode", season: 2, episode: number)])
            model.showDetail(try XCTUnwrap(model.detail)) // 重新加载分集
            try await wait { !model.seriesLoading && !model.detailLoading }
            XCTAssertNil(model.seriesError)
            XCTAssertTrue(model.seriesPresentation.showsAll)
            XCTAssertEqual(model.selectedSeasonID, number == 5 ? "season-2" : "")
            XCTAssertEqual(model.episodes.map(\.id), number == 5 ? ["source"] : ["first", "source"])
            await model.shutdown()
        }
    }

    func testStandaloneEpisodeSeasonSurvivesBackAndForwardBeforeEpisodesArrive() async throws {
        let (model, _) = makeModel()
        let source = item("source", type: "Episode", season: 2, episode: 5)
        installSeries(episodes: [item("first", type: "Episode"), source])
        let respond = try XCTUnwrap(BrowseProtocol.handler)
        let requests = BrowseRequestRecorder()
        BrowseProtocol.handler = { request in
            var reply = respond(request)
            if request.url!.path.hasSuffix("/Episodes") {
                requests.record(request.url!.path)
                if requests.paths.count == 1 { reply.delay = 5 }
            }
            return reply
        }
        let episode = try decode(source)
        model.detail = episode
        model.showSeries(for: episode) { model.showDetail($0) }
        try await wait { requests.paths.count == 1 && !model.detailLoading }
        XCTAssertTrue(model.seriesLoading)
        model.navigateBack()
        XCTAssertEqual(model.detail?.id, "source")
        model.navigateForward()
        try await wait { model.detail?.id == "show" && !model.seriesLoading && !model.detailLoading }
        XCTAssertEqual(requests.paths.count, 2)
        XCTAssertTrue(model.seriesPresentation.showsAll)
        XCTAssertEqual(model.selectedSeasonID, "season-2")
        XCTAssertEqual(model.episodes.map(\.id), ["source"])
        await model.shutdown()
    }

    func testExplicitAllSeasonsOverridesTheStandaloneEpisodeOnRetryAndForward() async throws {
        let (model, _) = makeModel()
        let source = item("source", type: "Episode", season: 2, episode: 5)
        installSeries(episodes: [item("first", type: "Episode"), source])
        let episode = try decode(source)
        model.detail = episode
        model.showSeries(for: episode) { model.showDetail($0) }
        try await wait { model.detail?.id == "show" && !model.seriesLoading && !model.detailLoading }
        XCTAssertEqual(model.selectedSeasonID, "season-2")
        model.selectSeason("")
        installSeries(episodes: [], episodesStatus: 500)
        model.showDetail(try XCTUnwrap(model.detail))
        try await wait { !model.seriesLoading && !model.detailLoading }
        XCTAssertNotNil(model.seriesError)
        installSeries(episodes: [item("first", type: "Episode"), source])
        model.showDetail(try XCTUnwrap(model.detail))
        try await wait { !model.seriesLoading && !model.detailLoading }
        XCTAssertEqual(model.selectedSeasonID, "")
        XCTAssertEqual(model.episodes.map(\.id), ["first", "source"])
        model.navigateBack()
        model.navigateForward()
        try await wait { model.detail?.id == "show" && !model.seriesLoading && !model.detailLoading }
        XCTAssertEqual(model.selectedSeasonID, "")
        XCTAssertEqual(model.episodes.map(\.id), ["first", "source"])
        await model.shutdown()
    }

    func testRetryingReturnFromEpisodeRevalidatesTheSeasonAndPreview() async throws {
        let source = item("source", type: "Episode", season: 2, episode: 5)
        for number in [5, 6] {
            let (model, _) = makeModel()
            installSeries(episodes: [item("first", type: "Episode"), source])
            model.showDetail(try decode(item("show", type: "Series")))
            try await wait { !model.seriesLoading && !model.detailLoading }
            model.selectSeason("season-2")
            let episode = try XCTUnwrap(model.episodes.first)
            model.preview(episode)
            model.showDetail(episode)
            try await wait { !model.detailLoading }
            installSeries(episodes: [], episodesStatus: 500)
            model.navigateBack()
            try await wait { !model.seriesLoading && !model.detailLoading }
            XCTAssertNotNil(model.seriesError)
            XCTAssertNil(model.previewEpisode)
            XCTAssertNil(model.seriesPlaybackCandidate)
            installSeries(episodes: [item("first", type: "Episode"),
                                     item("source", type: "Episode", season: 2, episode: number)])
            model.showDetail(try XCTUnwrap(model.detail))
            try await wait { !model.seriesLoading && !model.detailLoading }
            XCTAssertEqual(model.selectedSeasonID, "season-2")
            XCTAssertEqual(model.previewEpisode?.id, number == 5 ? "source" : nil)
            await model.shutdown()
        }
    }

    func testUnresolvedEpisodeSeasonDoesNotCarryOverToAnotherSeriesOrAccount() async throws {
        for nextSeriesID in ["other-show", "show"] {
            let (model, _) = makeModel()
            installSeries(episodes: [], episodesStatus: 500)
            let source = item("source", type: "Episode", season: 2, episode: 5)
            let episode = try decode(source)
            model.detail = episode
            model.showSeries(for: episode) { model.showDetail($0) }
            try await wait { model.detail?.id == "show" && !model.seriesLoading && !model.detailLoading }
            XCTAssertNotNil(model.seriesError)

            if nextSeriesID == "show" { model.saved.connections[0].userID = "replacement" }
            let rows = [item("first", type: "Episode", seriesID: nextSeriesID),
                        item("source", type: "Episode", season: 2, episode: 5, seriesID: nextSeriesID)]
            installSeries(episodes: rows, seriesID: nextSeriesID)
            model.showDetail(try decode(item(nextSeriesID, type: "Series", seriesID: nextSeriesID)))
            try await wait { !model.seriesLoading && !model.detailLoading }
            XCTAssertNil(model.seriesError)
            XCTAssertEqual(model.selectedSeasonID, "season-1")
            XCTAssertEqual(model.episodes.map(\.id), ["first"])
            XCTAssertFalse(model.seriesPresentation.showsAll)
            await model.shutdown()
        }
    }

    func testLateParentSeriesLookupCannotNavigateAReplacementAccountWithTheSameConnectionID() async throws {
        let (model, _) = makeModel()
        let episode = try decode(item("episode", type: "Episode", season: 2))
        let show = item("show", type: "Series")
        let requests = BrowseRequestRecorder()
        BrowseProtocol.handler = { request in
            requests.record(request.url!.path)
            return .init(body: show, delay: 0.15)
        }
        model.detail = episode
        var committed = false
        model.showSeries(for: episode) { _ in committed = true }
        try await wait { !requests.paths.isEmpty }
        model.saved.connections[0].userID = "replacement"
        try await wait { !model.detailLoading }
        XCTAssertFalse(committed)
        XCTAssertEqual(requests.paths.count, 1)
        XCTAssertFalse(model.seriesPresentation.showsAll)
        await model.shutdown()
    }

    func testParentSeriesReadbackIgnoresLateSuccessAndDenialAfterAccountReplacement() async throws {
        for status in [200, 403] {
            let (model, _) = makeModel()
            let episode = try decode(item("source", type: "Episode", season: 2))
            let show = item("show", type: "Series")
            let oldRow = item("previous-account-only", type: "Episode", season: 2)
            var stale = show
            stale["Name"] = "Previous account"
            let requests = BrowseRequestRecorder()
            BrowseProtocol.handler = { request in
                let path = request.url!.path
                if path.hasSuffix("/Episodes") {
                    return .init(body: ["Items": [oldRow], "TotalRecordCount": 1], delay: 0.2)
                }
                guard path.hasSuffix("/show") else { return .init(body: ["Items": [], "TotalRecordCount": 0]) }
                requests.record(path)
                if requests.paths.count == 1 { return .init(body: show) }
                return .init(status: status, body: stale, delay: 0.2)
            }
            model.detail = episode
            model.showSeries(for: episode) { model.showDetail($0) }
            try await wait { requests.paths.count == 2 }
            XCTAssertTrue(model.detailLoading)
            model.saved.connections[0].userID = "replacement"
            try await wait { !model.detailLoading && !model.seriesLoading }
            XCTAssertEqual(model.detail?.name, "show", "A late response cannot change or dismiss the current detail")
            XCTAssertTrue(model.episodes.isEmpty)
            XCTAssertNil(model.errorMessage)
            await model.shutdown()
        }
    }

    func testRenamingTheConnectionDoesNotDropPendingSeriesAndDetailResponses() async throws {
        let (model, _) = makeModel()
        installSeries(episodes: [item("same", type: "Episode")], delay: 0.15)
        let respond = try XCTUnwrap(BrowseProtocol.handler)
        let requests = BrowseRequestRecorder()
        BrowseProtocol.handler = { request in
            requests.record(request.url!.path)
            var reply = respond(request)
            reply.delay = 0.15
            return reply
        }
        model.showDetail(try decode(item("show", type: "Series")))
        try await wait { requests.paths.count == 3 }
        model.saved.connections[0].name = "Renamed server"
        try await wait { !model.detailLoading && !model.seriesLoading }
        XCTAssertEqual(model.detail?.userData.playbackPositionTicks, 999_000_000)
        XCTAssertEqual(model.episodes.map(\.id), ["same"])
        await model.shutdown()
    }

    func testSigningInAgainRetiresPendingSeriesRequestsAndAllowsANewVisit() async throws {
        let (model, connection) = makeModel()
        let series = try decode(item("show", type: "Series"))
        let requests = BrowseRequestRecorder()
        BrowseProtocol.handler = { request in
            requests.record(request.url!.path)
            return .init(status: 403, body: [:], delay: 0.2)
        }
        model.showDetail(series)
        try await wait { requests.paths.count == 3 }
        BrowseProtocol.handler = { _ in .init(body: ["Items": [], "TotalRecordCount": 0]) }
        try model.add(.init(connection: connection, token: "replacement"), libraryIDs: connection.libraryIDs,
                      name: connection.name)
        XCTAssertEqual(model.connection, connection)
        XCTAssertNil(model.detail)
        XCTAssertFalse(model.detailLoading || model.seriesLoading)
        try await wait { !model.loading && !model.continuingLoading }
        installSeries(episodes: [item("fresh", type: "Episode")], delay: 0.25)
        model.showDetail(series)
        try await wait { !model.detailLoading && !model.seriesLoading }
        XCTAssertEqual(model.detail?.id, "show")
        XCTAssertEqual(model.episodes.map(\.id), ["fresh"])
        XCTAssertNil(model.errorMessage)
        await model.shutdown()
    }

    func testReturningFromNestedEpisodeRechecksThePreviewAgainstTheReloadedSeason() async throws {
        for number in [12, 5] {
            let (model, _) = makeModel()
            let rows = (1...12).map { item("e\($0)", type: "Episode", season: 2, episode: $0) }
            installSeries(episodes: rows)
            model.showDetail(try decode(item("show", type: "Series")))
            try await wait { !model.detailLoading && !model.seriesLoading }
            model.selectSeason("season-2")
            model.preview(try XCTUnwrap(model.episodes.last))
            XCTAssertEqual(model.seriesPresentation.batch, 1)
            model.showDetail(try XCTUnwrap(model.episodes.first))
            try await wait { !model.detailLoading }
            installSeries(episodes: [item("e12", type: "Episode", season: 2, episode: number)])
            model.navigateBack()
            try await wait { !model.detailLoading && !model.seriesLoading }
            XCTAssertEqual(model.selectedSeasonID, "season-2")
            XCTAssertEqual(model.seriesPresentation.batch, 0)
            XCTAssertEqual(model.previewEpisode?.id, number == 12 ? "e12" : nil)
            await model.shutdown()
        }
    }

    func testViewAllEpisodesReturnsToExistingSeriesWithoutNavigationLoop() async throws {
        let episodeJSON = item("e1", type: "Episode", season: 2)
        installSeries(episodes: [episodeJSON]); let (model, _) = makeModel()
        model.showDetail(try decode(item("show", type: "Series")))
        try await wait { !model.seriesLoading }
        model.selectSeason("season-2")
        let episode = try decode(episodeJSON)
        model.showDetail(episode)
        model.showSeries(for: episode)
        try await wait { !model.seriesLoading && model.detail?.id == "show" }
        XCTAssertTrue(model.seriesPresentation.showsAll)
        XCTAssertEqual(model.selectedSeasonID, "season-2")
        XCTAssertEqual(model.detailBackTitle, "返回首页")
        model.goBackFromDetail()
        XCTAssertNil(model.detail); XCTAssertEqual(model.page, "home")
    }

    func testFailedSeriesResolutionDoesNotCommitOrReplaceEpisodeReturnSource() async throws {
        let (model, _) = makeModel()
        model.selectedLibraryID = "library"
        let episode = try decode(item("episode", type: "Episode"))
        model.detail = episode
        let presentation = DetailPresentation()
        let scope = try XCTUnwrap(HomeArtworkScope(model: model))
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let source = CGRect(x: 20, y: 20, width: 100, height: 150)
        let original = presentation.prepareOpen(itemID: episode.id, from: nil, sourceID: "home-episode",
            scope: scope, context: "home", sourceFrame: source, bounds: bounds, reduceMotion: false)
        var commits = 0
        BrowseProtocol.handler = { _ in .init(status: 500, body: [:], delay: 0.1) }
        model.showSeries(for: episode) { resolved in
            commits += 1
            presentation.prepareOpen(itemID: resolved.id, from: model.detail?.id, sourceID: "all-episodes",
                scope: scope, context: "home", sourceFrame: source, bounds: bounds, reduceMotion: false)
            model.showDetail(resolved)
        }
        XCTAssertEqual(presentation.generation, original, "A pending lookup has not navigated")
        try await wait { !model.detailLoading }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(model.detail?.id, episode.id)
        XCTAssertEqual(presentation.generation, original)
        presentation.prepareBack(from: episode.id, to: nil, scope: scope, context: "home",
            sourceFrames: ["home-episode": source], bounds: bounds, reduceMotion: false)
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "home-episode",
                       "Failure must preserve the already-committed episode's original entrance")
        await model.shutdown()
    }

    func testBackDuringSeriesResolutionCancelsCommitAndKeepsReturnSource() async throws {
        let (model, _) = makeModel()
        model.selectedLibraryID = "library"
        let episode = try decode(item("episode", type: "Episode"))
        let series = item("show", type: "Series")
        model.detail = episode
        let presentation = DetailPresentation()
        let scope = try XCTUnwrap(HomeArtworkScope(model: model))
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let source = CGRect(x: 20, y: 20, width: 100, height: 150)
        presentation.prepareOpen(itemID: episode.id, from: nil, sourceID: "home-episode",
            scope: scope, context: "home", sourceFrame: source, bounds: bounds, reduceMotion: false)
        let requests = BrowseRequestRecorder()
        BrowseProtocol.handler = { request in
            requests.record(request.url!.path)
            return .init(body: series, delay: 0.2)
        }
        var commits = 0
        model.showSeries(for: episode) { resolved in commits += 1; model.showDetail(resolved) }
        try await wait("Parent lookup must start before returning") { requests.paths.count == 1 }
        let backToken = presentation.prepareBack(from: episode.id, to: model.detailBackTargetID,
            scope: scope, context: "home", sourceFrames: ["home-episode": source],
            bounds: bounds, reduceMotion: false)
        model.goBackFromDetail()
        try await Task.sleep(for: .milliseconds(280))
        XCTAssertEqual(commits, 0, "A resolved parent cannot reopen detail after the user returned")
        XCTAssertNil(model.detail)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(presentation.generation, backToken)
        XCTAssertEqual(presentation.returnFocusRequest?.sourceID, "home-episode")
        XCTAssertEqual(requests.paths.count, 1, "Cancelled navigation must not start detail or episode loads")
        await model.shutdown()
    }

    func testSeriesResolutionCommitsExactlyOnceAfterValidationAndRetainsEpisodeHistory() async throws {
        let (model, _) = makeModel()
        let episode = try decode(item("episode", type: "Episode"))
        let series = item("show", type: "Series")
        model.detail = episode
        let requests = BrowseRequestRecorder()
        BrowseProtocol.handler = { request in
            let path = request.url!.path
            requests.record(path)
            if path.hasSuffix("/Seasons") || path.hasSuffix("/Episodes") {
                return .init(body: ["Items": [], "TotalRecordCount": 0])
            }
            return .init(body: series, delay: 0.1)
        }
        var commits = 0
        model.showSeries(for: episode) { resolved in
            commits += 1
            XCTAssertEqual(model.detail?.id, episode.id, "The callback prepares the transition before changing detail")
            XCTAssertEqual(resolved.id, "show")
            XCTAssertEqual(resolved.type, "Series")
            model.showDetail(resolved)
        }
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(model.detail?.id, episode.id)
        try await wait { model.detail?.id == "show" && !model.detailLoading && !model.seriesLoading }
        XCTAssertEqual(commits, 1, "Follow-up metadata must not replay the visual commit")
        XCTAssertEqual(model.detailBackTargetID, episode.id)
        XCTAssertEqual(requests.paths.filter { $0.hasSuffix("/show") }.count, 2,
                       "One resolution and one normal detail load are expected")
        await model.shutdown()
    }

    func testShutdownRejectsLateDetailMetadataAndErrors() async throws {
        for status in [200, 500] {
            let requests = BrowseRequestRecorder()
            let original = try decode(item("movie"))
            var response = item("movie")
            response["Name"] = "Late metadata must not be published"
            BrowseProtocol.handler = { request in
                requests.record(request.url!.path)
                return .init(status: status, body: response, delay: 0.2)
            }
            let (model, _) = makeModel()
            model.showDetail(original)
            try await wait("Detail request must start before shutdown") { requests.paths.count == 1 }
            await model.shutdown()
            XCTAssertFalse(model.detailLoading)
            try await Task.sleep(for: .milliseconds(280))
            XCTAssertEqual(model.detail, original, "Shutdown must retain the visible snapshot without publishing late success")
            XCTAssertNil(model.errorMessage, "Shutdown must not publish a late detail error")
            XCTAssertEqual(requests.paths.count, 1)
        }
    }

    func testShutdownRejectsLateShowSeriesResolutionAndFollowUpRequests() async throws {
        for status in [200, 500] {
            let requests = BrowseRequestRecorder()
            let episode = try decode(item("episode", type: "Episode"))
            let series = item("show", type: "Series")
            BrowseProtocol.handler = { request in
                let path = request.url!.path
                requests.record(path)
                if path.hasSuffix("/show") { return .init(status: status, body: series, delay: 0.2) }
                return .init(body: ["Items": [], "TotalRecordCount": 0])
            }
            let (model, _) = makeModel()
            model.detail = episode
            model.showSeries(for: episode)
            try await wait("Series resolution must start before shutdown") { requests.paths.count == 1 }
            await model.shutdown()
            try await Task.sleep(for: .milliseconds(280))
            XCTAssertEqual(model.detail, episode, "A delayed series lookup must not reopen another detail while quitting")
            XCTAssertNil(model.errorMessage)
            XCTAssertFalse(model.detailLoading)
            XCTAssertFalse(model.seriesLoading)
            XCTAssertEqual(requests.paths.count, 1, "A late lookup must not start new metadata, seasons or episodes requests")
        }
    }

    func testShutdownRejectsLateSeriesSeasonsEpisodesAndErrors() async throws {
        for episodeStatus in [200, 500] {
            let requests = BrowseRequestRecorder()
            let series = item("show", type: "Series")
            let season = item("season-1", type: "Season")
            let episode = item("episode", type: "Episode")
            BrowseProtocol.handler = { request in
                let path = request.url!.path
                requests.record(path)
                if path.hasSuffix("/Seasons") {
                    return .init(body: ["Items": [season], "TotalRecordCount": 1], delay: 0.2)
                }
                if path.hasSuffix("/Episodes") {
                    return .init(status: episodeStatus, body: ["Items": [episode], "TotalRecordCount": 1], delay: 0.2)
                }
                return .init(body: series)
            }
            let (model, _) = makeModel()
            model.showDetail(try decode(series))
            try await wait("Both series requests must start before shutdown") {
                !model.detailLoading && requests.paths.contains(where: { $0.hasSuffix("/Seasons") })
                    && requests.paths.contains(where: { $0.hasSuffix("/Episodes") })
            }
            XCTAssertTrue(model.seriesLoading)
            let visibleDetail = model.detail
            await model.shutdown()
            try await Task.sleep(for: .milliseconds(280))
            XCTAssertEqual(model.detail, visibleDetail)
            XCTAssertTrue(model.seasons.isEmpty)
            XCTAssertTrue(model.episodes.isEmpty)
            XCTAssertEqual(model.selectedSeasonID, "")
            XCTAssertNil(model.seriesPlaybackCandidate)
            XCTAssertNil(model.seriesError, "A cancelled series request must not publish an error")
            XCTAssertFalse(model.seriesLoading)
        }
    }

    func testShutdownPreventsNewDetailNavigationAndNetworkRequests() async throws {
        let requests = BrowseRequestRecorder()
        BrowseProtocol.handler = { request in
            requests.record(request.url!.path)
            return .init(body: [:])
        }
        let (model, _) = makeModel()
        let visible = try decode(item("visible"))
        model.detail = visible
        await model.shutdown()
        model.showDetail(try decode(item("new")))
        model.showSeries(for: try decode(item("episode", type: "Episode")))
        model.goBackFromDetail()
        await Task.yield()
        XCTAssertEqual(model.detail, visible)
        XCTAssertEqual(model.page, "home")
        XCTAssertFalse(model.detailLoading)
        XCTAssertFalse(model.seriesLoading)
        XCTAssertTrue(requests.paths.isEmpty, "Late UI callbacks must not start work after termination begins")
    }

    func testContinueWatchingAppearsBeforeSlowCatalogCompletes() async throws {
        let (model, _) = makeModel(), movie = item("movie", ticks: 100_000_000)
        BrowseProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") { return .init(body: ["Items": [["Id": "library", "Name": "Movies"]]]) }
            if request.url!.path.hasSuffix("/Resume") { return .init(body: ["Items": [movie], "TotalRecordCount": 1]) }
            return .init(body: ["Items": [movie], "TotalRecordCount": 1], delay: 0.4)
        }
        model.refresh()
        try await wait { model.continuing.count == 1 }
        XCTAssertTrue(model.catalogLoading); XCTAssertTrue(model.items.isEmpty)
        try await wait { model.catalogComplete && !model.catalogLoading }
    }

    func testHomeContinuingIgnoresLibrarySearchAndFiltersInBothModes() throws {
        let movie = try decode(item("movie", ticks: 100_000_000))
        for compatibility in [false, true] {
            let (model, _) = makeModel(compatibility: compatibility)
            model.items = [movie]; model.continuing = [movie]
            model.query = "no match"; model.filterYear = 1900; model.favoritesOnly = true
            XCTAssertTrue(model.displayedItems.isEmpty)
            XCTAssertEqual(model.displayedContinuing.map(\.id), ["movie"])
        }
    }

    func testSeriesTargetRejectsDuplicateAndUnknownStatesAndDoesNotRestartCompletedSeries() throws {
        let watched = try decode(item("e1", type: "Episode", played: true))
        let next = try decode(item("e2", type: "Episode", episode: 2))
        let sequence = EpisodeSequence(seriesID: "show", episodes: [watched, next])
        XCTAssertEqual(BrowseResumeSelection.target(in: sequence, rawEpisodes: [watched, next])?.id, "e2")
        XCTAssertNil(BrowseResumeSelection.target(in: sequence, rawEpisodes: [watched, next, next]))

        let completed = try decode(item("e2", type: "Episode", episode: 2, played: true))
        let completedEpisodes = [watched, completed]
        XCTAssertNil(BrowseResumeSelection.target(in: EpisodeSequence(seriesID: "show", episodes: completedEpisodes), rawEpisodes: completedEpisodes))

        var unknownJSON = item("unknown", type: "Episode")
        unknownJSON["UserData"] = [:]
        let unknown = try decode(unknownJSON)
        XCTAssertNil(BrowseResumeSelection.target(in: EpisodeSequence(seriesID: "show", episodes: [unknown]), rawEpisodes: [unknown]))

        var missingPositionJSON = item("missing-position", type: "Episode")
        missingPositionJSON["UserData"] = ["Played": false]
        let missingPosition = try decode(missingPositionJSON)
        XCTAssertNil(BrowseResumeSelection.target(in: EpisodeSequence(seriesID: "show", episodes: [missingPosition]), rawEpisodes: [missingPosition]))

        let invalidPosition = try decode(item("negative-position", type: "Episode", ticks: -1))
        XCTAssertNil(BrowseResumeSelection.target(in: EpisodeSequence(seriesID: "show", episodes: [invalidPosition]), rawEpisodes: [invalidPosition]))
    }
}

private final class BrowseRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPaths: [String] = []
    var paths: [String] {
        lock.lock(); defer { lock.unlock() }
        return recordedPaths
    }
    func record(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        recordedPaths.append(path)
    }
}
