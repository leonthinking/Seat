import Foundation
import XCTest
import SeatCore
@testable import SeatApp

private final class UserStateStorage: ApplicationPersisting {
    var value: SavedApplication
    var failSave = false
    var saveCount = 0
    var failAfter: Int?
    init(_ value: SavedApplication) { self.value = value }
    func load() throws -> SavedApplication { value }
    func save(_ value: SavedApplication) throws {
        saveCount += 1
        if failSave || failAfter.map({ saveCount > $0 }) == true { throw ApplicationPersistenceError.saveFailed }
        self.value = value
    }
}
private final class UserStateProtocol: URLProtocol, @unchecked Sendable {
    static var fixture: UserStateFixture!
    private let cancellationLock = NSLock()
    private var cancelled = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let (code, body, delay) = Self.fixture.respond(self) else { return }
        reply(code, body, delay: delay)
    }
    var isCancelled: Bool { cancellationLock.withLock { cancelled } }
    func reply(_ code: Int, _ body: [String: Any] = [:], delay: TimeInterval = 0) {
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            guard !isCancelled else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { cancellationLock.lock(); cancelled = true; cancellationLock.unlock() }
}
private final class UserStateFixture: @unchecked Sendable {
    let lock = NSLock()
    var favorite = false, played = false, failReads = false
    var writeStatus = 200
    var writeDelay: TimeInterval = 0
    var writes = 0
    var readsAfterWrite = 0
    var series = false
    var invalidType = false, negativePosition = false
    var favoriteReadOverride: Bool?
    var episodeReadbackSeriesID: String? = "movie"
    var movieIDs = ["movie"]
    var holdNextPath: String?
    var heldRequest: UserStateProtocol?
    func row(_ id: String = "movie", newUser: Bool = false) -> [String: Any] {
        var row: [String: Any] = ["Id": id, "Name": id, "Type": id == "ep" ? "Episode" : (series ? "Series" : "Movie"), "UserData": ["Played": newUser ? false : played, "IsFavorite": newUser ? false : (favoriteReadOverride ?? favorite), "PlaybackPositionTicks": 0]]
        if writes > 0 && invalidType { row["Type"] = "Audio" }
        if writes > 0 && negativePosition { row["UserData"] = ["Played": played, "IsFavorite": favorite, "PlaybackPositionTicks": -1] }
        if id == "ep" { row["SeriesId"] = "movie"; row["ParentIndexNumber"] = 1; row["IndexNumber"] = 1 }
        return row
    }
    func respond(_ transport: UserStateProtocol) -> (Int, [String: Any], TimeInterval)? {
        lock.lock(); defer { lock.unlock() }
        let request = transport.request
        let path = request.url!.path, method = request.httpMethod ?? "GET"
        if let holdNextPath, path.hasSuffix(holdNextPath) {
            self.holdNextPath = nil
            heldRequest = transport
            return nil
        }
        if path.contains("FavoriteItems") || path.contains("PlayedItems") {
            writes += 1
            if writeStatus == 200 {
                if path.contains("FavoriteItems") { favorite = method == "POST" }
                else { played = method == "POST" }
            }
            return (writeStatus, [:], writeDelay)
        }
        if writes > 0 { readsAfterWrite += 1 }
        if path.hasSuffix("/Views") { return (200, ["Items": [["Id":"library", "Name":"Movies"]]], 0) }
        if failReads && writes > 0 { return (500, [:], 0) }
        if path.hasSuffix("/Seasons") { return (200, ["Items":[], "TotalRecordCount":0], 0) }
        if path.hasSuffix("/Episodes") { return (200, ["Items":[row("ep")], "TotalRecordCount":1], 0) }
        if path.hasSuffix("/Resume") { return (200, ["Items":[]], 0) }
        if path.hasSuffix("/Items") {
            let rows = movieIDs.map { row($0, newUser: path.contains("new-user")) }
            return (200, ["Items": rows, "TotalRecordCount": rows.count], 0)
        }
        if path.hasSuffix("/Items/other") { return (200, row("other"), 0) }
        if path.hasSuffix("/Items/ep") {
            var episode = row("ep")
            if writes > 0 { episode["SeriesId"] = episodeReadbackSeriesID }
            return (200, episode, 0)
        }
        return (200, row(newUser:path.contains("new-user")), 0)
    }
    var writeCount: Int { lock.lock(); defer { lock.unlock() }; return writes }
    func readsFail(_ value: Bool) { lock.lock(); failReads = value; lock.unlock() }
}

@MainActor
final class UserStateModelTests: XCTestCase {
    private struct UserStateWaitTimeout: Error, CustomStringConvertible {
        let file: String
        let line: UInt
        var description: String { "Timed out waiting for user state at \(file):\(line)" }
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line, attempts: Int = 300,
                      _ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<attempts { if await condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        // A failed prerequisite must stop the test instead of falling through
        // to index or unwrap a catalog that has not loaded. The original
        // timeout and predicates remain unchanged; XCTest records the throw.
        throw UserStateWaitTimeout(file: String(describing: file), line: line)
    }

    func testUserStateWaitTimeoutStopsBeforeDependentAssertions() async throws {
        var checks = 0
        do {
            try await wait(attempts: 1) { checks += 1; return false }
            XCTFail("Unfulfilled prerequisite must throw before dependent assertions")
        } catch let error as UserStateWaitTimeout {
            XCTAssertTrue(error.file.hasSuffix("UserStateModelTests.swift"))
            XCTAssertGreaterThan(error.line, 0)
        }
        XCTAssertEqual(checks, 1)
    }
    private func setup(series: Bool = false, cache: ContinuingCache? = nil, favorite: Bool = false,
                       movieIDs: [String] = ["movie"]) async throws -> (ApplicationModel, UserStateFixture, UserStateStorage) {
        let fixture = UserStateFixture(); fixture.series = series; UserStateProtocol.fixture = fixture
        fixture.favorite = favorite; fixture.movieIDs = movieIDs
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [UserStateProtocol.self]
        let session = URLSession(configuration: configuration)
        let connection = ServerConnection(kind: .emby, name: "Test", baseURL: URL(string: "https://state.test/emby")!, serverID: "server", userID: "user", username: "Test", libraryIDs: ["library"])
        var saved = SavedApplication(); saved.connections = [connection]; saved.selectedID = connection.id
        let storage = UserStateStorage(saved)
        let model = ApplicationModel(storage: storage, credentials: .init(read: { _ in "token" }, save: { _,_ in }, remove: { _ in }),
            clientFactory: { MediaServerClient(connection:$0, token:$1, deviceID:$2, session:session) }, continuingCache: cache)
        model.refresh(); try await wait { model.catalogComplete && model.homeContentReady }
        model.showDetail(try XCTUnwrap(model.items.first, "Completed fixture catalog must contain a movie"))
        try await wait { !model.detailLoading && !model.seriesLoading }
        _ = try XCTUnwrap(model.detail, "Completed fixture detail must exist")
        return (model, fixture, storage)
    }
    private func temporaryCache() throws -> ContinuingCache {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return ContinuingCache(directory: directory)
    }
    private func hold(_ path: String, in fixture: UserStateFixture, start: () -> Void) async throws -> UserStateProtocol {
        fixture.lock.withLock { fixture.holdNextPath = path }
        start()
        try await wait { fixture.lock.withLock { fixture.heldRequest != nil } }
        return try fixture.lock.withLock {
            defer { fixture.heldRequest = nil }
            return try XCTUnwrap(fixture.heldRequest)
        }
    }
    private func holdPlaybackRead(_ model: ApplicationModel, _ fixture: UserStateFixture) async throws -> UserStateProtocol {
        let movie = try XCTUnwrap(model.detail)
        let connection = try XCTUnwrap(model.connection)
        let controller = NativePlaybackController(item: movie, connection: connection,
            client: try model.client(for: connection)) { _, _ in true }
        let read = try await hold("/Users/user/Items/movie", in: fixture) {
            model.player = controller
            controller.onPlaybackStopped?(movie)
            model.player = nil
        }
        XCTAssertEqual(read.request.httpMethod, "GET")
        return read
    }
    func testPlaybackReadbackUpdatesFavoriteMovieDuringRejectedPlayedWriteForAnotherMovie() async throws {
        let cache = try temporaryCache()
        let (model, fixture, _) = try await setup(cache: cache, favorite: true, movieIDs: ["movie", "other"])
        let connection = try XCTUnwrap(model.connection)
        let read = try await holdPlaybackRead(model, fixture)
        let other = try XCTUnwrap(model.items.first { $0.id == "other" })
        model.showDetail(other)
        try await wait { !model.detailLoading }
        let write = try await hold("/PlayedItems/other", in: fixture) { model.setPlayed(other, played: true) }
        XCTAssertEqual(write.request.httpMethod, "POST")
        var updated = fixture.row()
        updated["UserData"] = ["Played": false, "IsFavorite": false, "PlaybackPositionTicks": 90_000_000]
        read.reply(200, updated)
        try await wait { model.items.first?.userData.playbackPositionTicks == 90_000_000 }
        XCTAssertTrue(model.userStateBusy)
        XCTAssertEqual(model.items.first?.userData.isFavorite, true)
        write.reply(403)
        try await wait { !model.userStateBusy }
        XCTAssertNotNil(model.userStateError)
        XCTAssertEqual(model.detail, other)
        let disk = await cache.loadLibrary("library", for: connection)
        XCTAssertEqual(disk?.items.map(\.id), ["movie", "other"])
        XCTAssertEqual(disk?.items.first?.userData.playbackPositionTicks, 90_000_000)
        XCTAssertEqual(disk?.items.first?.userData.isFavorite, true)
        XCTAssertEqual(disk?.items.last?.userData, other.userData)
        await model.shutdown()
    }
    func testDeniedPlaybackReadbackAfterAccountSwitchPurgesOnlyOriginalAccount() async throws {
        let cache = try temporaryCache()
        let (model, fixture, _) = try await setup(cache: cache, favorite: true)
        let first = try XCTUnwrap(model.connection)
        var second = first; second.id = UUID(); second.userID = "new-user"
        model.saved.connections.append(second)
        let read = try await holdPlaybackRead(model, fixture)
        model.switchConnection(second.id)
        try await wait { model.catalogComplete && model.homeContentReady }
        let oldDisk = await cache.loadLibrary("library", for: first)
        let newDisk = await cache.loadLibrary("library", for: second)
        XCTAssertEqual(oldDisk?.items.first?.userData.isFavorite, true)
        XCTAssertEqual(newDisk?.items.first?.userData.isFavorite, false)
        read.reply(401)
        try await wait { await cache.loadLibrary("library", for: first) == nil }
        let retained = await cache.loadLibrary("library", for: second)
        XCTAssertEqual(retained?.items, newDisk?.items)
        XCTAssertEqual(model.connection, second)
        XCTAssertEqual(model.items.first?.userData.isFavorite, false)
        XCTAssertNil(model.errorMessage)
        await model.shutdown()
    }
    func testPlaybackReadbackKeepsAnAliasesFirstCatalogUsableWithoutInsertingTheMovie() async throws {
        let cache = try temporaryCache()
        let (model, fixture, _) = try await setup(cache: cache)
        let source = try XCTUnwrap(model.connection)
        var alias = source
        alias.id = UUID()
        alias.baseURL = URL(string: "https://second-address.test/emby")!
        model.saved.connections.append(alias)
        let read = try await holdPlaybackRead(model, fixture)
        fixture.lock.withLock { fixture.movieIDs = ["other"] }
        let firstPage = try await hold("/Users/user/Items", in: fixture) { model.switchConnection(alias.id) }
        var updated = fixture.row()
        updated["UserData"] = ["Played": false, "IsFavorite": false, "PlaybackPositionTicks": 30_000_000]
        read.reply(200, updated)
        try await wait { await cache.loadLibrary("library", for: source)?.items.first?.userData.playbackPositionTicks == 30_000_000 }
        firstPage.reply(200, ["Items": [fixture.row("other")], "TotalRecordCount": 1])
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertEqual(model.connection, alias)
        XCTAssertEqual(model.items.map(\.id), ["other"])
        XCTAssertTrue(model.displayedContinuing.isEmpty)
        XCTAssertNil(model.errorMessage)
        let disk = await cache.loadLibrary("library", for: alias)
        XCTAssertEqual(disk?.items.map(\.id), ["other"])
        await model.shutdown()
    }
    func testRejectedPlayedEditKeepsLastPlaybackReadForTheSameMovie() async throws {
        let cache = try temporaryCache()
        let (model, fixture, _) = try await setup(cache: cache)
        let connection = try XCTUnwrap(model.connection)
        let read = try await holdPlaybackRead(model, fixture)
        fixture.lock.withLock { fixture.writeStatus = 403 }
        model.setPlayed(try XCTUnwrap(model.detail), played: true)
        try await wait { !model.userStateBusy }
        XCTAssertFalse(read.isCancelled)
        XCTAssertNotNil(model.userStateError)
        var updated = fixture.row()
        updated["UserData"] = ["Played": false, "IsFavorite": false, "PlaybackPositionTicks": 20_000_000]
        read.reply(200, updated)
        try await wait { model.detail?.userData.playbackPositionTicks == 20_000_000 && model.homeContentReady }
        let disk = await cache.loadLibrary("library", for: connection)
        XCTAssertEqual(disk?.items.first?.userData.playbackPositionTicks, 20_000_000)
        XCTAssertEqual(disk?.items.first?.userData.played, false)
        XCTAssertEqual(fixture.writeCount, 1)
        await model.shutdown()
    }
    func testExpiredLoginOnFavoriteWritePurgesThePreviouslyAuthorizedLibrary() async throws {
        let cache = try temporaryCache()
        let (model, fixture, _) = try await setup(cache: cache, movieIDs: ["movie", "other"])
        let connection = try XCTUnwrap(model.connection)
        let before = await cache.loadLibrary("library", for: connection)
        XCTAssertEqual(before?.items.count, 2)
        fixture.lock.withLock { fixture.writeStatus = 401 }
        model.toggleFavorite(try XCTUnwrap(model.detail))
        try await wait { !model.userStateBusy }
        XCTAssertFalse(model.userStateNeedsRefresh)
        XCTAssertEqual(fixture.writeCount, 1)
        XCTAssertTrue(model.libraryGridItems.isEmpty)
        XCTAssertFalse(model.hasSearchableLibrary)
        let after = await cache.loadLibrary("library", for: connection)
        XCTAssertNil(after)
        await model.shutdown()
    }
    func testReplayAndExplicitPlayedChangeCancelOlderPlaybackReadbacksForSameMovie() async throws {
        let (model, fixture, _) = try await setup()
        let earlier = try await holdPlaybackRead(model, fixture)
        let read = try await holdPlaybackRead(model, fixture)
        try await wait { earlier.isCancelled }
        XCTAssertFalse(read.isCancelled)
        model.setPlayed(try XCTUnwrap(model.detail), played: true)
        try await wait { read.isCancelled && !model.userStateBusy && model.catalogComplete }
        XCTAssertEqual(model.detail?.userData.played, true)
        XCTAssertEqual(model.items.first?.userData.played, true)
        XCTAssertEqual(fixture.writeCount, 1)
        await model.shutdown()
    }
    func testFavoriteWaitsForReadbackSerializesAndUpdatesCompleteFilter() async throws {
        let (model, fixture, _) = try await setup(); fixture.writeDelay = 0.15
        model.favoritesOnly = true; XCTAssertTrue(model.displayedItems.isEmpty)
        model.toggleFavorite(model.detail!); model.toggleFavorite(model.detail!)
        XCTAssertTrue(model.userStateBusy); XCTAssertFalse(model.detail!.userData.isFavorite)
        try await wait { !model.userStateBusy && model.catalogComplete && !model.detailLoading }
        XCTAssertEqual(fixture.writeCount, 1); XCTAssertTrue(model.detail!.userData.isFavorite)
        XCTAssertEqual(model.displayedItems.map(\.id), ["movie"])
        model.toggleFavorite(model.detail!)
        try await wait { !model.userStateBusy && model.catalogComplete && !model.detailLoading }
        XCTAssertTrue(model.displayedItems.isEmpty); XCTAssertEqual(fixture.writeCount, 2)
    }
    func testFavoriteAndPlayedReadbacksKeepVersionChoice() async throws {
        let (model, fixture, _) = try await setup()
        // The catalog supplied both versions, but the mutation readbacks and
        // the subsequent detail refreshes all omit MediaSources.
        var catalog = fixture.row()
        catalog["MediaSources"] = [["Id": "cut-a"], ["Id": "cut-b"]]
        let movie = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: catalog))
        model.showDetail(movie)
        try await wait { !model.detailLoading }
        var selection = PlaybackVersionSelection()
        for markPlayed in [false, true] {
            let current = try XCTUnwrap(model.detail)
            XCTAssertEqual(current.mediaSources.map(\.id), ["cut-a", "cut-b"])
            if markPlayed { model.setPlayed(current, played: true) }
            else { model.toggleFavorite(current) }
            try await wait { !model.userStateBusy && model.catalogComplete && !model.detailLoading }
            let refreshed = try XCTUnwrap(model.detail)
            XCTAssertTrue(refreshed.userData.isFavorite)
            XCTAssertEqual(refreshed.userData.played, markPlayed)
            XCTAssertEqual(refreshed.mediaSources, movie.mediaSources)
            selection.update(sources: refreshed.mediaSources)
            XCTAssertTrue(selection.requiresChoice)
            XCTAssertTrue(selection.id.isEmpty)
            XCTAssertNil(model.userStateError)
        }
        XCTAssertEqual(fixture.writeCount, 2)
        await model.shutdown()
    }
    func testDelayedReadbackCannotReplaceDifferentDetailTypeWithSameID() async throws {
        let (model, fixture, _) = try await setup()
        var row = fixture.row()
        row["Type"] = "Episode"
        row["SeriesId"] = "other-show"
        let episode = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        fixture.writeDelay = 0.2
        model.toggleFavorite(try XCTUnwrap(model.detail))
        try await wait { fixture.writeCount == 1 }
        model.showDetail(episode)
        try await wait { !model.userStateBusy && model.catalogComplete && !model.detailLoading }
        XCTAssertEqual(model.detail, episode)
        XCTAssertTrue(try XCTUnwrap(model.items.first).userData.isFavorite)
        XCTAssertEqual(fixture.writeCount, 1)
        await model.shutdown()
    }
    func testPlayedChangesRemoveOnlyAffectedRecoveryAndRefreshFilters() async throws {
        let (model, fixture, storage) = try await setup(); let connection = model.connection!
        XCTAssertTrue(model.saveRecovery(item:"movie", connection:connection, ticks:90_000_000, confirmed:false))
        XCTAssertTrue(model.saveRecovery(item:"other", connection:connection, ticks:80_000_000, confirmed:false))
        model.watchFilter = .watched; model.setPlayed(model.detail!, played:true)
        try await wait { !model.userStateBusy && model.catalogComplete && !model.detailLoading }
        XCTAssertEqual(model.displayedItems.map(\.id), ["movie"])
        XCTAssertEqual(storage.value.recovery.map(\.itemID), ["other"])
        model.setPlayed(model.detail!, played:false)
        try await wait { !model.userStateBusy && model.catalogComplete && !model.detailLoading }
        XCTAssertTrue(model.displayedItems.isEmpty); XCTAssertEqual(model.detail!.userData.playbackPositionTicks, 0)
        XCTAssertEqual(fixture.writeCount, 2)
    }
    func testRejectedFavoriteDisappearsWhenOpeningAnotherMovie() async throws {
        let (model, fixture, _) = try await setup(movieIDs: ["movie", "other"])
        let movie = try XCTUnwrap(model.detail)
        let other = try XCTUnwrap(model.items.first(where: { $0.id == "other" }))
        fixture.lock.withLock { fixture.writeStatus = 403 }
        model.toggleFavorite(movie)
        try await wait { !model.userStateBusy }
        XCTAssertNotNil(model.userStateError)
        XCTAssertFalse(model.userStateNeedsRefresh)
        model.goBackFromDetail()
        model.showDetail(other)
        XCTAssertNil(model.userStateError, "The old detail's rejection cannot appear on the next frame")
        try await wait { !model.detailLoading }
        XCTAssertEqual(model.detail?.id, other.id)
        XCTAssertNil(model.userStateError)
        XCTAssertEqual(fixture.writeCount, 1)
        await model.shutdown()
    }

    func testLatePlayedRejectionDoesNotFollowNavigationOrReleaseAnActiveWrite() async throws {
        let (model, fixture, storage) = try await setup(movieIDs: ["movie", "other"])
        let movie = try XCTUnwrap(model.detail)
        let other = try XCTUnwrap(model.items.first(where: { $0.id == "other" }))
        let write = try await hold("/PlayedItems/movie", in: fixture) { model.setPlayed(movie, played: true) }
        model.goBackFromDetail()
        model.showDetail(other)
        try await wait { !model.detailLoading }
        XCTAssertTrue(model.userStateBusy)
        model.toggleFavorite(other)
        XCTAssertEqual(storage.value.pendingUserStates.map(\.itemID), [movie.id])
        write.reply(403)
        try await wait { !model.userStateBusy }
        XCTAssertEqual(model.detail?.id, other.id)
        XCTAssertNil(model.userStateError, "A late rejection belongs only to the original detail")
        XCTAssertFalse(model.userStateNeedsRefresh)
        XCTAssertTrue(storage.value.pendingUserStates.isEmpty)
        XCTAssertEqual(fixture.writeCount, 0, "The held request must be the only dispatched write")
        await model.shutdown()
    }

    func testLateRejectionCannotAttachToAnotherTypeWithTheSameID() async throws {
        let (model, fixture, _) = try await setup()
        let movie = try XCTUnwrap(model.detail)
        var row = fixture.row()
        row["Type"] = "Episode"
        row["SeriesId"] = "different-series"
        let episode = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        let write = try await hold("/FavoriteItems/movie", in: fixture) { model.toggleFavorite(movie) }
        model.detail = episode
        write.reply(403)
        try await wait { !model.userStateBusy }
        XCTAssertNil(model.userStateError)
        XCTAssertFalse(model.userStateNeedsRefresh)
        await model.shutdown()
    }

    func testOtherMovieRetainsPendingStorageWarningAndCanReconcileOnlyByReading() async throws {
        for code in [200, 403] {
            let (model, fixture, storage) = try await setup(movieIDs: ["movie", "other"])
            let movie = try XCTUnwrap(model.detail)
            let other = try XCTUnwrap(model.items.first(where: { $0.id == "other" }))
            let write = try await hold("/PlayedItems/movie", in: fixture) { model.setPlayed(movie, played: true) }
            model.goBackFromDetail()
            model.showDetail(other)
            try await wait { !model.detailLoading }
            storage.failSave = true
            // The held request did not pass through the synthetic server's mutation path.
            fixture.lock.withLock { fixture.played = code == 200 }
            write.reply(code)
            try await wait { !model.userStateBusy }
            XCTAssertTrue(model.userStateNeedsRefresh)
            XCTAssertTrue(model.userStateError?.contains("本机") == true, "Storage failures must be explained even after a rejection (HTTP \(code))")
            XCTAssertEqual(storage.value.pendingUserStates.map(\.itemID), [movie.id])
            model.toggleFavorite(other)
            model.requestPlayback(other)
            XCTAssertFalse(model.launchingPlayback)
            storage.failSave = false
            model.refresh()
            try await wait { !model.userStateNeedsRefresh && model.catalogComplete }
            XCTAssertNil(model.userStateError)
            XCTAssertTrue(storage.value.pendingUserStates.isEmpty)
            XCTAssertEqual(fixture.writeCount, 0)
            await model.shutdown()
        }
    }

    func testOldAccountsCleanupFailureDoesNotLeakToAnotherUser() async throws {
        let (model, fixture, storage) = try await setup()
        let movie = try XCTUnwrap(model.detail)
        let first = try XCTUnwrap(model.connection)
        var second = first
        second.id = UUID()
        second.userID = "new-user"
        model.saved.connections.append(second)
        let write = try await hold("/PlayedItems/movie", in: fixture) { model.setPlayed(movie, played: true) }
        model.switchConnection(second.id)
        try await wait { model.catalogComplete && model.homeContentReady }
        model.showDetail(try XCTUnwrap(model.items.first))
        try await wait { !model.detailLoading }
        storage.failSave = true
        fixture.lock.withLock { fixture.played = true }
        write.reply(200)
        try await wait { !model.userStateBusy }
        XCTAssertEqual(model.connection?.id, second.id)
        XCTAssertFalse(model.userStateNeedsRefresh)
        XCTAssertNil(model.userStateError)
        XCTAssertEqual(storage.value.pendingUserStates.map(\.userID), [first.userID])
        storage.failSave = false
        await model.shutdown()
    }

    func testRejectedWriteKeepsOriginalStateAndReportsFailure() async throws {
        let (model, fixture, _) = try await setup(); fixture.writeStatus = 403
        model.toggleFavorite(model.detail!)
        try await wait { !model.userStateBusy }
        XCTAssertFalse(model.detail!.userData.isFavorite); XCTAssertNotNil(model.userStateError)
        XCTAssertFalse(model.userStateNeedsRefresh); XCTAssertEqual(fixture.writeCount, 1)
    }
    func testUncertainWriteRequiresReadOnlyRefreshAndCannotRepeatOrPlay() async throws {
        let (model, fixture, _) = try await setup(); fixture.readsFail(true)
        model.toggleFavorite(model.detail!)
        try await wait { !model.userStateBusy }
        XCTAssertTrue(model.userStateNeedsRefresh); XCTAssertFalse(model.detail!.userData.isFavorite)
        model.toggleFavorite(model.detail!); model.requestPlayback(model.detail!)
        XCTAssertEqual(fixture.writeCount, 1); XCTAssertFalse(model.launchingPlayback)
        fixture.readsFail(false); model.refresh()
        try await wait { model.catalogComplete && !model.detailLoading && !model.userStateNeedsRefresh }
        XCTAssertTrue(model.detail!.userData.isFavorite); XCTAssertNil(model.userStateError)
        XCTAssertEqual(fixture.writeCount, 1)
    }
    func testSeriesChangeUsesRealChildIDsAndRefreshesEpisodes() async throws {
        let (model, fixture, storage) = try await setup(series:true); let connection = model.connection!
        XCTAssertTrue(model.saveRecovery(item:"ep", connection:connection, ticks:90_000_000, confirmed:false))
        XCTAssertTrue(model.saveRecovery(item:"outside", connection:connection, ticks:80_000_000, confirmed:false))
        model.setPlayed(model.detail!, played:true)
        try await wait { !model.userStateBusy && model.catalogComplete && !model.detailLoading && !model.seriesLoading }
        XCTAssertEqual(storage.value.recovery.map(\.itemID), ["outside"])
        XCTAssertTrue(model.episodes.first!.userData.played); XCTAssertEqual(fixture.writeCount, 1)
    }
    func testLaunchInProgressBlocksManualPlayedChange() async throws {
        let (model, fixture, _) = try await setup(); model.launchingPlayback = true
        model.setPlayed(model.detail!, played:true)
        XCTAssertFalse(model.userStateBusy); XCTAssertEqual(fixture.writeCount, 0)
    }
    func testConnectionSwitchDoesNotApplyOldWriteToNewAccount() async throws {
        let (model, fixture, _) = try await setup(); fixture.writeDelay = 0.2
        var second = model.connection!; second.id = UUID(); second.userID = "new-user"
        model.saved.connections.append(second)
        model.toggleFavorite(model.detail!); try await wait { fixture.writeCount == 1 }
        model.switchConnection(second.id)
        try await wait { !model.userStateBusy && model.catalogComplete }
        XCTAssertEqual(model.connection?.userID, "new-user")
        XCTAssertFalse(try XCTUnwrap(model.items.first, "Completed account catalog must contain a movie").userData.isFavorite); XCTAssertNil(model.userStateError)
    }
    func testSameAccountAliasRefreshesAfterDelayedMutationCompletes() async throws {
        let (model, fixture, _) = try await setup(); fixture.writeDelay = 0.25
        fixture.favoriteReadOverride = false
        var alias = model.connection!; alias.id = UUID(); alias.baseURL = URL(string: "https://alias.test/emby")!
        model.saved.connections.append(alias)
        model.toggleFavorite(model.detail!); try await wait { fixture.writeCount == 1 }
        model.switchConnection(alias.id); try await wait { model.catalogComplete }
        XCTAssertFalse(try XCTUnwrap(model.items.first, "Completed account catalog must contain a movie").userData.isFavorite)
        fixture.favoriteReadOverride = nil
        try await wait { !model.userStateBusy && model.catalogComplete && model.items.first?.userData.isFavorite == true }
        XCTAssertEqual(model.connection?.id, alias.id); XCTAssertFalse(model.userStateNeedsRefresh)
        XCTAssertEqual(fixture.writeCount, 1)
    }
    func testStorageFailureBeforeDispatchPreventsServerWrite() async throws {
        let (model, fixture, storage) = try await setup(); let connection = model.connection!
        XCTAssertTrue(model.saveRecovery(item:"movie", connection:connection, ticks:90_000_000, confirmed:false))
        storage.failSave = true
        model.setPlayed(model.detail!, played:true)
        try await wait { !model.userStateBusy }
        XCTAssertEqual(fixture.writeCount, 0); XCTAssertFalse(model.detail!.userData.played)
        XCTAssertNotNil(model.recovery(for:"movie", connection:connection)); XCTAssertNotNil(model.userStateError)
    }
    func testFailedCleanupRetainsDurableIntentAndWarningAcrossRefresh() async throws {
        let (model, fixture, storage) = try await setup(); let connection = model.connection!
        XCTAssertTrue(model.saveRecovery(item:"movie", connection:connection, ticks:90_000_000, confirmed:false))
        storage.failAfter = storage.saveCount + 1 // allow the durable intent, fail cleanup
        model.setPlayed(model.detail!, played:true)
        try await wait { !model.userStateBusy }
        XCTAssertEqual(fixture.writeCount, 1); XCTAssertTrue(model.userStateNeedsRefresh)
        XCTAssertEqual(storage.value.pendingUserStates.count, 1)
        XCTAssertTrue(model.userStateError?.contains("本机旧续播") == true)
        model.refresh(); try await wait { model.catalogFailed }
        XCTAssertTrue(model.userStateError?.contains("本机旧续播") == true)
        XCTAssertTrue(model.userStateNeedsRefresh); XCTAssertNotNil(model.recovery(for:"movie", connection:connection))
        storage.failAfter = nil; model.refresh()
        try await wait { model.catalogComplete && !model.userStateNeedsRefresh }
        XCTAssertNil(model.userStateError); XCTAssertNil(model.recovery(for:"movie", connection:connection))
        XCTAssertTrue(storage.value.pendingUserStates.isEmpty); XCTAssertEqual(fixture.writeCount, 1)
    }
    func testUncertainPlayedIntentSurvivesRestartAndReconcilesWithoutAnotherWrite() async throws {
        let (model, fixture, storage) = try await setup(); let connection = model.connection!
        XCTAssertTrue(model.saveRecovery(item:"movie", connection:connection, ticks:90_000_000, confirmed:false))
        fixture.readsFail(true); model.setPlayed(model.detail!, played:true)
        try await wait { !model.userStateBusy }
        // Exercise the actual persisted schema, including the enum and affected IDs.
        storage.value = try JSONDecoder().decode(SavedApplication.self, from: JSONEncoder().encode(storage.value))
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [UserStateProtocol.self]
        let session = URLSession(configuration: configuration)
        let restarted = ApplicationModel(storage: storage, credentials: .init(read: { _ in "token" }, save: { _,_ in }, remove: { _ in }), clientFactory: { MediaServerClient(connection:$0, token:$1, deviceID:$2, session:session) })
        XCTAssertTrue(restarted.userStateNeedsRefresh)
        restarted.requestPlayback(model.detail!); XCTAssertFalse(restarted.launchingPlayback)
        fixture.readsFail(false); restarted.refresh()
        try await wait { restarted.catalogComplete && !restarted.userStateNeedsRefresh }
        XCTAssertNil(restarted.recovery(for:"movie", connection:connection)); XCTAssertTrue(storage.value.pendingUserStates.isEmpty)
        XCTAssertEqual(fixture.writeCount, 1); XCTAssertTrue(try XCTUnwrap(restarted.items.first, "Completed restart catalog must contain a movie").userData.played)
    }
    func testEpisodeSeriesConflictRetainsPendingAndRecoveryUntilMatchingRefresh() async throws {
        let (model, fixture, storage) = try await setup(series: true)
        let connection = try XCTUnwrap(model.connection)
        model.showDetail(try XCTUnwrap(model.episodes.first))
        try await wait { !model.detailLoading }
        let episode = try XCTUnwrap(model.detail)
        XCTAssertEqual(episode.seriesID, "movie")
        XCTAssertTrue(model.saveRecovery(item: episode.id, connection: connection, ticks: 90_000_000, confirmed: true))
        fixture.lock.withLock { fixture.episodeReadbackSeriesID = "different-show" }
        model.setPlayed(episode, played: true)
        try await wait { !model.userStateBusy }
        XCTAssertTrue(model.userStateNeedsRefresh)
        XCTAssertEqual(model.detail, episode)
        let persisted = try JSONDecoder().decode(SavedApplication.self, from: JSONEncoder().encode(storage.value))
        let pending = try XCTUnwrap(persisted.pendingUserStates.first)
        XCTAssertEqual(pending.seriesID, episode.seriesID)
        XCTAssertEqual(persisted.recovery.first?.ticks, 90_000_000)

        model.refresh()
        try await wait { model.catalogFailed && !model.detailLoading }
        XCTAssertEqual(storage.value.pendingUserStates.first?.id, pending.id)
        XCTAssertEqual(model.recovery(for: episode.id, connection: connection)?.ticks, 90_000_000)
        XCTAssertTrue(model.userStateNeedsRefresh)

        fixture.lock.withLock { fixture.episodeReadbackSeriesID = episode.seriesID }
        model.refresh()
        try await wait { model.catalogComplete && !model.detailLoading && !model.userStateNeedsRefresh }
        XCTAssertTrue(storage.value.pendingUserStates.isEmpty)
        XCTAssertTrue(storage.value.recovery.isEmpty)
        XCTAssertEqual(model.detail?.seriesID, episode.seriesID)
        XCTAssertEqual(model.detail?.userData.played, true)
        XCTAssertEqual(fixture.writeCount, 1)
        await model.shutdown()
    }
    func testEpisodeReadbackWithoutSeriesIDCanConfirmPlayedState() async throws {
        let (model, fixture, storage) = try await setup(series: true)
        model.showDetail(try XCTUnwrap(model.episodes.first))
        try await wait { !model.detailLoading }
        let episode = try XCTUnwrap(model.detail)
        let seriesID = try XCTUnwrap(episode.seriesID)
        fixture.lock.withLock { fixture.episodeReadbackSeriesID = nil }
        model.setPlayed(episode, played: true)
        try await wait { !model.userStateBusy && model.catalogComplete && !model.detailLoading }
        let confirmed = try XCTUnwrap(model.detail)
        XCTAssertTrue(confirmed.userData.played)
        XCTAssertEqual(confirmed.seriesID, seriesID)
        XCTAssertTrue(storage.value.pendingUserStates.isEmpty)
        XCTAssertFalse(model.userStateNeedsRefresh)
        XCTAssertEqual(fixture.writeCount, 1)

        // Reopen without the sequence. The partial readback must carry enough
        // identity to reject an item reassigned to a different series.
        model.dismissDetail()
        XCTAssertNil(model.errorMessage)
        fixture.lock.withLock { fixture.episodeReadbackSeriesID = "different-show" }
        model.showDetail(confirmed)
        try await wait { !model.detailLoading }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.detail, confirmed)
        XCTAssertEqual(fixture.writeCount, 1)
        await model.shutdown()
    }
    func testLegacyPendingEpisodeWithoutSeriesIDDecodes() throws {
        let pending = PendingUserState(connectionID: UUID(), serverID: "server", userID: "user", itemID: "ep",
                                       itemType: "Episode", seriesID: "movie", action: .played(true), affectedIDs: ["ep"])
        var oldRecord = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(pending)) as? [String: Any])
        oldRecord.removeValue(forKey: "seriesID")
        let restored = try JSONDecoder().decode(PendingUserState.self, from: JSONSerialization.data(withJSONObject: oldRecord))
        XCTAssertNil(restored.seriesID)
        XCTAssertEqual(restored.id, pending.id)
        XCTAssertEqual(restored.action, pending.action)
        XCTAssertEqual(restored.affectedIDs, pending.affectedIDs)
    }
    func testMalformedReadbackCannotClearPendingIntent() async throws {
        for negative in [false, true] {
            let (model, fixture, storage) = try await setup()
            fixture.invalidType = !negative; fixture.negativePosition = negative
            model.toggleFavorite(model.detail!); try await wait { !model.userStateBusy }
            XCTAssertTrue(model.userStateNeedsRefresh)
            model.refresh(); try await wait { model.catalogFailed }
            XCTAssertTrue(model.userStateNeedsRefresh); XCTAssertEqual(storage.value.pendingUserStates.count, 1)
            fixture.invalidType = false; fixture.negativePosition = false
            model.refresh(); try await wait { model.catalogComplete && !model.userStateNeedsRefresh }
            XCTAssertEqual(fixture.writeCount, 1)
        }
    }
    func testRevokingTrustCancelsReadbackAndRetainsDurableUncertainty() async throws {
        let (model, fixture, storage) = try await setup()
        // Only model lifecycle is exercised; the URLProtocol transport does not evaluate TLS.
        let pin = try JSONDecoder().decode(CertificatePin.self, from: Data(#"{"origin":"https://state.test:443","certificateDER":"AA==","approvedAt":0}"#.utf8))
        model.saved.connections[0].certificatePin = pin; try model.persist()
        fixture.writeDelay = 0.25
        model.toggleFavorite(model.detail!); try await wait { fixture.writeCount == 1 }
        await model.revokeCertificateTrust(model.connection!.id)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(model.connection?.certificatePin); XCTAssertFalse(model.userStateBusy)
        XCTAssertTrue(model.userStateNeedsRefresh); XCTAssertEqual(storage.value.pendingUserStates.count, 1)
        XCTAssertEqual(fixture.readsAfterWrite, 0); XCTAssertEqual(fixture.writeCount, 1)
    }
    func testOlderConfigurationDefaultsToNoPendingMutations() throws {
        let saved = try JSONDecoder().decode(SavedApplication.self, from: Data("{}".utf8))
        XCTAssertTrue(saved.pendingUserStates.isEmpty)
    }
}
