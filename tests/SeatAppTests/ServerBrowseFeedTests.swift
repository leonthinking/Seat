import Combine
import Foundation
import Observation
import XCTest
import SeatCore
@testable import SeatApp

@MainActor
final class ServerBrowseFeedTests: XCTestCase {
    private func fixture(compatibility: Bool = false, restoredPage: String? = nil) -> ServerFeedFixture {
        let fixture = ServerFeedFixture(compatibility: compatibility, restoredPage: restoredPage)
        addTeardownBlock { await fixture.close() }
        return fixture
    }

    private static func item(_ id: String, type: String = "Movie", date: String? = "2026-11-01T00:00:00Z",
                             ticks: Int64 = 0, played: Bool = false, knownPlayed: Bool = true, favorite: Bool = false) -> [String: Any] {
        var state: [String: Any] = ["PlaybackPositionTicks": ticks, "IsFavorite": favorite]
        if knownPlayed { state["Played"] = played }
        var value: [String: Any] = ["Id": id, "Name": id, "Type": type, "UserData": state]
        if let date { value["DateCreated"] = date }
        return value
    }

    private static func page(_ items: [[String: Any]], offset: Int = 0, total: Int? = nil) -> [String: Any] {
        ["Items": items, "TotalRecordCount": total ?? items.count, "StartIndex": offset]
    }

    private func wait(_ label: String = "Expected feed state", _ predicate: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate(), label)
    }

    func testListSearchKeepsTheOriginalFeedAndOnlyWidensExplicitly() async throws {
        let fixture = fixture()
        let model = fixture.model
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            let path = request.url!.path
            if path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            if path.hasSuffix("/Items/movie-from-b") { return .init(body: Self.item("movie-from-b")) }
            let suffix = "-from-" + (request.serverFeedQuery["ParentId"] ?? "")
            if path.hasSuffix("/Resume") { return .init(body: Self.page([Self.item("resume" + suffix, type: "Episode")])) }
            if request.serverFeedQuery["Filters"] == "IsFavorite" {
                var favorite = Self.item("favorite" + suffix, type: "Episode", favorite: true)
                favorite["SeriesName"] = "My series"
                return .init(body: Self.page([favorite]))
            }
            return .init(body: Self.page([Self.item("movie" + suffix),
                                          Self.item("series" + suffix, type: "Series", date: "2026-12-05T10:00:00Z"),
                                          Self.item("video" + suffix, type: "Video", date: nil)]))
        }
        model.libraries = [MediaLibrary(id: "a", name: "A"), MediaLibrary(id: "b", name: "B")]
        model.selectedLibraryID = "a"
        let navigation = SeatNavigation()
        let cases: [(BrowseDestination, [String])] = [
            (.movies, ["movie-from-b"]), (.series, ["series-from-b"]), (.other, ["video-from-b"]),
            (.recent, ["series-from-b", "movie-from-b"]), (.favorites, ["favorite-from-b"]), (.continuing, ["resume-from-b"])
        ]
        for (source, expected) in cases {
            model.navigate(to: source.rawValue)
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            let original = model.browseItems(for: source)
            if source == .movies {
                model.showDetail(try XCTUnwrap(original.last))
                try await wait { !model.detailLoading }
            }
            let requests = log.requests.count
            XCTAssertTrue(navigation.requestSearch(model: model))
            XCTAssertEqual(model.searchSource, source)
            XCTAssertEqual(model.searchResults(), original)
            XCTAssertTrue(model.serverBrowseComplete)
            if source == .favorites {
                model.searchTerm = "My series"
                XCTAssertEqual(model.searchResults().count, 2, "The original favorite episodes are searchable by series title")
            }
            model.searchTerm = "from-b"
            XCTAssertEqual(model.searchResults().map(\.id), expected)
            XCTAssertEqual(log.requests.count, requests)
            model.editSearchDraft("pending")
            model.navigate(to: "searchServer")
            let sharesCatalog = source != .favorites && source != .continuing
            XCTAssertEqual(model.coveredSearchList, sharesCatalog ? source : nil)
            if sharesCatalog { XCTAssertEqual(model.browseItems(for: source), original) }
            try await wait { model.serverBrowseComplete }
            XCTAssertEqual(model.searchResults().map(\.id), ["movie-from-b", "series-from-b", "video-from-b"])
            model.searchTerm = "b MOVIE"
            XCTAssertEqual(model.searchResults().map(\.id), ["movie-from-b"])
            if sharesCatalog { XCTAssertEqual(log.requests.count, requests) }
            model.navigateBack()
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertEqual(model.searchSource, source)
            XCTAssertEqual(model.searchResults().map(\.id), expected)
            XCTAssertEqual(model.searchDraft, "pending")
            model.cancelSearch()
            XCTAssertEqual(model.page, source.rawValue)
            XCTAssertNil(model.searchSource)
            XCTAssertEqual(model.browseItems(for: source), original)
            if source == .movies {
                try await wait { !model.detailLoading }
                XCTAssertEqual(model.detail?.id, "movie-from-b")
                model.navigateBack()
                XCTAssertNil(model.detail)
            }
        }
    }

    func testSubmittedListSearchInvalidatesForSameCountRefreshAndScopeChanges() async throws {
        let model = fixture().model
        let replacement = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let library = request.serverFeedQuery["ParentId"] ?? ""
            let name = (replacement.value ? "new-" : "old-") + library
            return .init(body: Self.page([Self.item(name), Self.item("series-" + library, type: "Series")]))
        }
        model.libraries = [MediaLibrary(id: "a", name: "A"), MediaLibrary(id: "b", name: "B")]
        model.selectedLibraryID = "a"
        model.navigate(to: "movies")
        try await wait { model.serverBrowseComplete }
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.searchTerm = "old"
        let rows = model.searchPresentation()
        XCTAssertEqual(rows.items.map(\.id), ["old-a", "old-b"])
        model.editSearchDraft("新草稿")
        XCTAssertTrue(model.searchPresentation() === rows)
        model.setTypeSort(.nameDescending, for: .movies)
        XCTAssertEqual(model.searchPresentation().items.map(\.id), ["old-b", "old-a"])
        replacement.value = true
        model.refreshServerBrowse()
        XCTAssertTrue(model.searchPresentation().items.isEmpty)
        try await wait { model.serverBrowseComplete }
        XCTAssertTrue(model.searchPresentation().items.isEmpty)
        model.searchTerm = "new"
        XCTAssertEqual(model.searchPresentation().items.map(\.id), ["new-b", "new-a"])
        model.navigate(to: "searchServer")
        XCTAssertEqual(model.searchPresentation().groups.first?.items.map(\.id), ["new-a", "new-b"])
        model.editSearchDraft("")
        model.advanceSearchRecommendations()
        XCTAssertEqual(model.searchRecommendationOffset, 3)
        model.navigateBack()
        XCTAssertEqual(model.searchRecommendationOffset, 0)
        XCTAssertEqual(model.searchPresentation().items.map(\.id), ["new-b", "new-a"])
        model.navigateForward()
        XCTAssertEqual(model.searchRecommendationOffset, 3)
        XCTAssertEqual(model.searchPresentation().items.first?.id, "series-b")
    }

    func testPreparingServerSearchCannotPublishAnOldPageOrARevokedLibrary() async throws {
        let model = fixture().model
        let waitingForB = ServerFeedFlag(false)
        let gate = DispatchGroup()
        gate.enter()
        var released = false
        defer { if !released { gate.leave() } }
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let query = request.serverFeedQuery
            if query["ParentId"] == "b" {
                waitingForB.value = true
                return .init(body: Self.page([Self.item("film-b")]), gate: gate)
            }
            let start = Int(query["StartIndex"] ?? "") ?? 0
            let end = min(start + 60, 1_025)
            let rows = (start..<end).map { Self.item("film-a-\($0)") }
            return .init(body: Self.page(rows, offset: start, total: 1_025))
        }
        model.libraries = [MediaLibrary(id: "a", name: "A"), MediaLibrary(id: "b", name: "B")]
        model.selectedLibraryID = "a"
        model.navigate(to: "searchServer")
        model.searchTerm = "film"
        try await wait { waitingForB.value }
        let firstPage = try XCTUnwrap(model.searchPresentation().pendingID)
        gate.leave()
        released = true
        try await wait { model.serverBrowseComplete }
        await model.prepareSearch(firstPage)
        let complete = try XCTUnwrap(model.searchPresentation().pendingID)
        XCTAssertNotEqual(complete, firstPage)
        await model.prepareSearch(complete)
        XCTAssertEqual(model.searchPresentation().items.last?.id, "film-b")

        model.searchTerm = "film-b"
        let beforeRevocation = try XCTUnwrap(model.searchPresentation().pendingID)
        model.libraries = [MediaLibrary(id: "a", name: "A")]
        await model.prepareSearch(beforeRevocation)
        XCTAssertTrue(model.searchPresentation().items.isEmpty)
        try await wait { model.serverBrowseComplete }
        let filtered = try XCTUnwrap(model.searchPresentation().pendingID)
        XCTAssertNotEqual(filtered, beforeRevocation)
        await model.prepareSearch(filtered)
        XCTAssertFalse(model.searchPresentation().isPreparing)
        XCTAssertTrue(model.searchPresentation().items.isEmpty)
        XCTAssertEqual(model.serverBrowseLibraryIDs, ["a"])
    }

    func testFinalPageAndSortedFavoritesKeepEarlierSearchMatchesVisible() async throws {
        for destination in ["searchServer", "favorites", "continuing"] {
            let model = fixture(compatibility: destination == "continuing").model
            var finalContinuingUpdates = 0
            let changes = model.$serverContinuingItems.sink { rows in
                if rows.count == 1_026 { finalContinuingUpdates += 1 }
            }
            defer { changes.cancel() }
            let waitingForB = ServerFeedFlag(false)
            let gate = DispatchGroup()
            gate.enter()
            var released = false
            defer { if !released { gate.leave() } }
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
                let query = request.serverFeedQuery
                if query["ParentId"] == "b" {
                    waitingForB.value = true
                    let earlier = Self.item("film-a", ticks: 9, favorite: true)
                    return .init(body: Self.page([earlier]), gate: gate)
                }
                let start = Int(query["StartIndex"] ?? "") ?? 0
                let end = min(start + 60, 1_025)
                let rows = (start..<end).map { Self.item("film-z-\($0)", ticks: 8, favorite: true) }
                return .init(body: Self.page(rows, offset: start, total: 1_025))
            }
            model.libraries = [MediaLibrary(id: "a", name: "A"), MediaLibrary(id: "b", name: "B")]
            model.selectedLibraryID = "a"
            model.navigate(to: destination)
            try await wait { waitingForB.value }
            if destination != "searchServer" {
                XCTAssertTrue(SeatNavigation().requestSearch(model: model))
                XCTAssertEqual(model.page, "searchList")
            }
            model.searchTerm = "film"
            await model.prepareSearch(try XCTUnwrap(model.searchPresentation().pendingID))
            let first = model.searchPresentation()
            XCTAssertEqual(first.items.count, 1_025, destination)
            // B sorts before all A rows in favorites. Its progress snapshot
            // and the final complete callback carry the same set of rows.
            gate.leave()
            released = true
            try await wait { model.serverBrowseComplete }
            let pending = model.searchPresentation()
            XCTAssertTrue(pending.isPreparing, destination)
            XCTAssertEqual(pending.items.count, first.items.count, destination)
            XCTAssertEqual(pending.items.first?.id, first.items.first?.id, destination)
            await model.prepareSearch(pending.pendingID)
            let complete = model.searchPresentation()
            XCTAssertEqual(complete.items.count, 1_026, destination)
            XCTAssertTrue(complete.items.contains { $0.id == "film-a" }, destination)
            if destination == "favorites" { XCTAssertEqual(complete.items.first?.id, "film-a") }
            if destination == "continuing" { XCTAssertEqual(finalContinuingUpdates, 1) }
        }
    }

    func testListSearchContinuesInFlightPagesAndDropsRevokedLibraries() async throws {
        let fixture = fixture()
        let model = fixture.model
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let id = request.serverFeedQuery["ParentId"] ?? ""
            return .init(body: Self.page([Self.item("film-" + id)]), delay: id == "b" ? 0.2 : 0)
        }
        model.libraries = [MediaLibrary(id: "a", name: "A"), MediaLibrary(id: "b", name: "B")]
        model.selectedLibraryID = "a"
        model.navigate(to: "movies")
        try await wait { log.requests.contains { $0.serverFeedQuery["ParentId"] == "b" } }
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.searchTerm = "film"
        XCTAssertEqual(model.searchResults().map(\.id), ["film-a"])
        model.setTypeSort(.nameDescending, for: .movies)
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.searchResults().map(\.id), ["film-b", "film-a"])
        model.setTypeSort(.nameAscending, for: .movies)
        XCTAssertEqual(model.searchResults().map(\.id), ["film-a", "film-b"])
        XCTAssertEqual(log.requests.compactMap { $0.serverFeedQuery["ParentId"] }, ["a", "b"])
        let movie = try XCTUnwrap(model.searchResults().last)
        model.showDetail(movie)
        model.editSearchDraft("draft")
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.searchTerm, "film")
        XCTAssertEqual(model.searchDraft, "draft")
        XCTAssertEqual(model.searchSource, .movies)
        model.setTypeSort(.yearDescending, for: .movies)
        model.libraries = [MediaLibrary(id: "a", name: "A")]
        XCTAssertEqual(model.typeSort(for: .movies), .nameAscending)
        XCTAssertTrue(model.searchResults().isEmpty)
        XCTAssertFalse(model.canNavigateBack)
        XCTAssertFalse(model.canNavigateForward)
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.searchResults().map(\.id), ["film-a"])
        XCTAssertEqual(model.serverBrowseLibraryIDs, ["a"])
        model.cancelSearch()
        XCTAssertEqual(model.page, "home")
    }

    func testVerifiedListFocusSurvivesOnlyInitialHomeSelectionOnTheSameFeed() async throws {
        let fixture = fixture()
        let model = fixture.model
        let homeStarted = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") {
                let home = !homeStarted.value
                homeStarted.value = true
                return .init(body: ServerFeedFixture.views, delay: home ? 0.25 : 0)
            }
            return .init(body: Self.page([Self.item("film-" + (request.serverFeedQuery["ParentId"] ?? ""))]))
        }
        model.refresh()
        try await wait { homeStarted.value }
        model.navigate(to: "movies")
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.libraries.map(\.id), ["a", "b"])
        XCTAssertTrue(model.selectedLibraryID.isEmpty)
        let navigation = SeatNavigation()
        XCTAssertTrue(navigation.requestSearch(model: model))
        let request = try XCTUnwrap(navigation.searchRequest)
        try await wait { model.homeContentReady }
        XCTAssertEqual(model.selectedLibraryID, "a")
        navigation.invalidateIfObsolete(model: model)
        XCTAssertTrue(navigation.consumeSearchRequest(model: model, requestID: request.id))
        XCTAssertTrue(navigation.requestSearch(model: model))
        model.selectedLibraryID = "b"
        navigation.invalidateIfObsolete(model: model)
        XCTAssertNil(navigation.searchRequest, "An established library change cannot inherit focus")
        XCTAssertTrue(navigation.requestSearch(model: model))
        model.refreshServerBrowse()
        try await wait { model.serverBrowseComplete }
        XCTAssertFalse(navigation.consumeSearchRequest(model: model), "A different request generation owns the feed")
        XCTAssertTrue(navigation.requestSearch(model: model))
        model.navigate(to: "searchServer")
        XCTAssertFalse(navigation.consumeSearchRequest(model: model), "A scope change cannot inherit list focus")
    }

    func testAggregateDiscoveryPublishesDeduplicatedPickerWithoutStartingHome() async throws {
        let fixture = fixture()
        let model = fixture.model
        let log = ServerFeedRequestLog()
        let homeStarted = ServerFeedFlag(false)
        let renamed = ServerFeedFlag(false)
        let denyB = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") {
                if !homeStarted.value {
                    homeStarted.value = true
                    return .init(status: 500, body: [:], delay: 0.25)
                }
                let first = renamed.value ? ["b", "a"] : ["a", "b"]
                let rows = (first + ["a", "unselected"]).map { ["Id": $0, "Name": (renamed.value ? "new-" : "old-") + $0] }
                return .init(body: ["Items": rows])
            }
            let library = request.serverFeedQuery["ParentId"] ?? ""
            if library == "b" && denyB.value { return .init(status: 403, body: [:]) }
            return .init(body: Self.page([Self.item("film-" + library)]))
        }
        model.refresh()
        try await wait { homeStarted.value }
        model.navigate(to: "movies")
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.libraries.map(\.name), ["old-a", "old-b"])
        try await wait { model.catalogFailed }
        XCTAssertEqual(model.libraries.map(\.id), ["a", "b"])
        renamed.value = true
        model.refreshServerBrowse()
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.libraries.map(\.name), ["new-b", "new-a"])
        XCTAssertEqual(model.serverBrowseLibraryIDs, ["b", "a"])
        XCTAssertTrue(model.selectedLibraryID.isEmpty && model.items.isEmpty)
        XCTAssertEqual(log.requests.compactMap { $0.serverFeedQuery["ParentId"] }, ["a", "b", "b", "a"])
        denyB.value = true
        model.refreshServerBrowse()
        try await wait { model.serverBrowseError != nil }
        XCTAssertEqual(model.libraries.map(\.id), ["a"])
        model.refreshServerBrowse()
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.serverBrowseLibraryIDs, ["a"])
        XCTAssertEqual(model.libraries.map(\.id), ["a"])
        XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), ["film-a"])
    }

    func testServerSearchUsesOnlyAuthorizedLibrariesAndRestoresQueryFromDetail() async throws {
        let fixture = fixture()
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            if request.url!.path.hasSuffix("/Items/match-b") { return .init(body: Self.item("match-b")) }
            return .init(body: Self.page([Self.item("match-" + (request.serverFeedQuery["ParentId"] ?? ""))]))
        }
        let model = fixture.model
        model.libraries = [MediaLibrary(id: "a", name: "Current")]
        model.selectedLibraryID = "a"
        model.navigate(to: "searchLibrary")
        model.searchTerm = "match"
        model.navigate(to: "searchServer")
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.serverBrowseLibraryIDs, ["a", "b"])
        XCTAssertEqual(log.requests.compactMap { $0.serverFeedQuery["ParentId"] }, ["a", "b"])
        let result = SearchPresentation.results(model.serverBrowseCatalogItems, query: "match-b", offset: 0)
        XCTAssertEqual(result.map(\.id), ["match-b"])
        model.showDetail(try XCTUnwrap(result.first))
        try await wait { !model.detailLoading }
        model.navigateBack()
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.page, "searchServer")
        XCTAssertEqual(model.searchTerm, "match")
        model.cancelSearch()
        XCTAssertEqual(model.page, "home")
    }

    func testServerSearchExhaustsPagesForSameNamedLibrariesKeepsDistinctIDsAndCancelsLateRequests() async throws {
        let fixture = fixture()
        let log = ServerFeedRequestLog()
        let delayed = ServerFeedFlag(false)
        let all: [String: [[String: Any]]] = Dictionary(uniqueKeysWithValues: ["a", "b"].map { library in
            let rows = (0..<63).map { n -> [String: Any] in
                var row = Self.item(n == 0 ? "shared" : "\(library)-\(n)")
                row["Name"] = n == 62 ? "共同片名" : "其他影片"
                return row
            }
            return (library, rows)
        })
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") {
                return .init(body: ["Items": ["a", "b", "private"].map { ["Id": $0, "Name": "同一库名", "CollectionType": "movies"] }])
            }
            let query = request.serverFeedQuery
            let rows = all[query["ParentId"] ?? ""] ?? []
            let start = Int(query["StartIndex"] ?? "0") ?? 0
            return .init(body: Self.page(Array(rows.dropFirst(start).prefix(60)), offset: start, total: rows.count),
                         delay: delayed.value ? 0.2 : 0)
        }
        let model = fixture.model
        model.searchTerm = "共同片名"
        model.page = "searchServer"
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(log.requests.compactMap { request -> String? in
            let q = request.serverFeedQuery
            return q["ParentId"].map { $0 + "/" + (q["StartIndex"] ?? "?") }
        }, ["a/0", "a/60", "b/0", "b/60"])
        XCTAssertEqual(model.serverBrowseCatalogItems.count, 125)
        XCTAssertEqual(SearchPresentation.results(model.serverBrowseCatalogItems, query: model.searchTerm, offset: 0).map(\.id), ["a-62", "b-62"])
        delayed.value = true
        model.refreshServerBrowse()
        try await wait { log.requests.filter { $0.serverFeedQuery["ParentId"] == "a" }.count == 3 }
        model.navigate(to: "searchLibrary")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty)
        XCTAssertFalse(model.serverBrowseComplete)
        XCTAssertEqual(model.searchTerm, "共同片名")
    }

    func testFavoritesNotifyListReadersWithoutRebuildingTheWindowAfterNavigation() async throws {
        let model = fixture().model
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "cold") }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        for cached in [false, true] {
            model.navigate(to: "favorites")
            XCTAssertTrue(model.serverBrowseLoading)
            XCTAssertEqual(model.serverBrowseComplete, cached)
            let rowsChanged = ServerFeedFlag(false)
            let pendingChanged = ServerFeedFlag(false)
            let loadChanged = ServerFeedFlag(false)
            withObservationTracking {
                _ = model.serverBrowseCatalogItems
            } onChange: { rowsChanged.value = true }
            withObservationTracking {
                XCTAssertEqual(model.serverBrowseContentPending, !cached)
            } onChange: { pendingChanged.value = true }
            withObservationTracking {
                _ = model.serverBrowseLoading
            } onChange: { loadChanged.value = true }
            var broadcasts = 0
            let subscription = model.objectWillChange.sink { broadcasts += 1 }
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            subscription.cancel()
            XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), ["cold-favorite-a", "cold-favorite-b"])
            XCTAssertFalse(model.serverBrowseContentPending)
            XCTAssertTrue(loadChanged.value)
            XCTAssertEqual(rowsChanged.value, !cached)
            XCTAssertEqual(pendingChanged.value, !cached)
            XCTAssertEqual(broadcasts, 0, "The foreground list owns its read, not the whole window")
            model.navigate(to: "home")
        }
    }

    func testFavoritesReadSelectedLibrariesAndConfirmFavoriteFlagsAndSupportedTypes() async throws {
        for compatibility in [false, true] {
            let fixture = fixture(compatibility: compatibility)
            let log = ServerFeedRequestLog()
            ServerFeedProtocol.handler = { request in
                log.append(request)
                if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
                let library = request.serverFeedQuery["ParentId"] ?? ""
                let rows = [Self.item("movie-" + library, favorite: true), Self.item("series", type: "Series", favorite: true),
                            Self.item("ignored-filter"), Self.item("episode", type: "Episode", favorite: true),
                            Self.item("video", type: "Video", favorite: true), Self.item("folder", type: "Folder", favorite: true)]
                return .init(body: Self.page(rows))
            }
            let model = fixture.model
            model.query = "only my existing library"; model.favoritesOnly = false
            model.page = "favorites"
            try await wait { model.serverBrowseComplete }
            let requests = log.requests.map(\.serverFeedQuery).filter { $0["ParentId"] != nil }
            XCTAssertEqual(requests.compactMap { $0["ParentId"] }, ["a", "b"])
            XCTAssertTrue(requests.allSatisfy { $0["Filters"] == "IsFavorite" })
            let expectedTypes = compatibility ? "Movie,Series" : "Movie,Series,Video,Episode"
            XCTAssertTrue(requests.allSatisfy { $0["IncludeItemTypes"] == expectedTypes })
            XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), compatibility
                           ? ["movie-a", "movie-b", "series"] : ["episode", "movie-a", "movie-b", "series", "video"])
            XCTAssertNil(model.selectedLibrary, "A confirmed favorites feed is searchable before the home catalog is selected")
            let navigation = SeatNavigation()
            XCTAssertTrue(navigation.requestSearch(model: model))
            XCTAssertTrue(navigation.consumeSearchRequest(model: model))
            model.searchTerm = "episode"
            XCTAssertEqual(model.searchResults().map(\.id), compatibility ? [] : ["episode"])
            model.cancelSearch()
            XCTAssertEqual(model.page, "favorites")
            XCTAssertFalse(model.favoritesOnly)
            XCTAssertEqual(model.query, "only my existing library")
            await fixture.close()
        }
    }

    func testDetailReadbackUpdatesOnlyInterestedObserversAndRestoresFavoriteAction() async throws {
        let model = fixture().model
        let favorite = ServerFeedFlag(true), reads = ServerFeedRequestLog()
        var movie = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(
            withJSONObject: Self.item("v1-film-a", favorite: true)))
        ServerFeedProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/FavoriteItems/v1-film-a"), request.httpMethod == "DELETE" {
                favorite.value = false
                return .init(body: [:])
            }
            if path.hasSuffix("/Items/v1-film-a") {
                reads.append(request)
                var reply = Self.item("v1-film-a", favorite: favorite.value)
                reply["BackdropImageTags"] = ["v2"]
                return .init(body: reply)
            }
            return Self.browseReply(request, version: "v1")
        }
        // The first response changes only the artwork. Reopening the result returns identical metadata.
        for changed in [true, false] {
            model.showDetail(movie, fromHero: true)
            let content = ServerFeedFlag(false), loading = ServerFeedFlag(false)
            withObservationTracking {
                XCTAssertEqual(model.detail, movie)
            } onChange: { content.value = true }
            withObservationTracking {
                XCTAssertTrue(model.detailLoading)
            } onChange: { loading.value = true }
            var broadcasts = 0
            let subscription = model.objectWillChange.sink { broadcasts += 1 }
            model.toggleFavorite(movie)
            XCTAssertFalse(model.userStateBusy)
            try await wait { !model.detailLoading }
            subscription.cancel()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(reads.requests.count, changed ? 1 : 2)
            XCTAssertEqual(broadcasts, 0)
            XCTAssertEqual(content.value, changed)
            XCTAssertTrue(loading.value)
            movie = try XCTUnwrap(model.detail)
            XCTAssertEqual(movie.backdropImageTags, ["v2"])
        }
        model.toggleFavorite(movie)
        XCTAssertTrue(model.detailUserStateBusy)
        try await wait { !model.userStateBusy }
        XCTAssertFalse(favorite.value)
        XCTAssertNil(model.userStateError)
    }

    func testResolvingParentSeriesEndsMetadataObservationWhileDetailRemainsBusy() async throws {
        let model = fixture().model
        var row = Self.item("episode", type: "Episode")
        row["SeriesId"] = "show"
        let episode = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        let sent = ServerFeedFlag(false), gate = DispatchGroup()
        gate.enter()
        defer { gate.leave() }
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Items/episode") {
                sent.value = true
                return .init(body: row, gate: gate)
            }
            return .init(body: Self.item("show", type: "Series"))
        }
        model.showDetail(episode)
        try await wait { sent.value }
        let changed = ServerFeedFlag(false)
        withObservationTracking {
            XCTAssertTrue(model.isLoadingPresentedDetailMetadata)
        } onChange: { changed.value = true }
        var resolved: String?
        model.showSeries(for: episode) { resolved = $0.id }
        XCTAssertTrue(model.detailLoading)
        XCTAssertFalse(model.isLoadingPresentedDetailMetadata)
        XCTAssertTrue(changed.value)
        try await wait { !model.detailLoading }
        XCTAssertEqual(resolved, "show")
        XCTAssertEqual(model.detail, episode)
    }

    func testRemovingFavoriteInDetailClearsItsCardBeforeAndAfterTheRefreshedFeedReturns() async throws {
        let fixture = fixture()
        let favorite = ServerFeedFlag(true)
        let requests = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            requests.append(request)
            let path = request.url!.path
            if path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            if path.hasSuffix("/FavoriteItems/film"), request.httpMethod == "DELETE" {
                favorite.value = false
                return .init(body: [:])
            }
            let movie = Self.item("film", favorite: favorite.value)
            if path.hasSuffix("/Items/film") { return .init(body: movie) }
            if path.hasSuffix("/Resume") { return .init(body: Self.page([])) }
            let rows = request.serverFeedQuery["ParentId"] == "a" ? [movie] : []
            let refreshingFavorites = request.serverFeedQuery["Filters"] == "IsFavorite" && !favorite.value
            return .init(body: Self.page(rows), delay: refreshingFavorites ? 0.25 : 0)
        }
        let model = fixture.model
        model.refresh()
        try await wait { model.catalogComplete && !model.loading }
        model.navigate(to: "favorites")
        try await wait { model.serverBrowseComplete }
        let movie = try XCTUnwrap(model.serverBrowseCatalogItems.first)
        model.showDetail(movie)
        try await wait { model.detail?.id == movie.id && !model.detailLoading }
        model.toggleFavorite(movie)
        try await wait { !model.userStateBusy && !favorite.value }
        XCTAssertNil(model.userStateError)
        XCTAssertEqual(model.detail?.userData.isFavorite, false)
        model.navigateBack()
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.page, "favorites")
        XCTAssertTrue(model.serverBrowseLoading)
        XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty, "The removed card must disappear while the refreshed page loads")
        try await wait { model.serverBrowseComplete }
        XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty)
        XCTAssertEqual(requests.requests.filter { $0.httpMethod == "DELETE" }.count, 1)
    }

    func testRecentReadsAllSelectedAvailableLibrariesDeduplicatesAndDoesNotChangeCurrentLibraryFilters() async throws {
        let fixture = fixture()
        let log = ServerFeedRequestLog()
        let first = (0..<65).map { Self.item("a-\($0)", date: "2026-10-01T00:00:00Z") }
        let second = [Self.item("a-0"), Self.item("latest", date: "2026-11-17T00:00:00Z"), Self.item("undated", date: nil)]
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let query = request.serverFeedQuery
            let all = query["ParentId"] == "a" ? first : second
            let offset = Int(query["StartIndex"] ?? "0")!
            return .init(body: Self.page(Array(all.dropFirst(offset).prefix(60)), offset: offset, total: all.count))
        }
        let model = fixture.model
        model.libraries = [MediaLibrary(id: "a", name: "Current")]; model.selectedLibraryID = "a"
        model.query = "preserved"; model.filterYear = 1999; model.watchFilter = .watched; model.sortOrder = .yearAscending
        let original = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: Self.item("current-only")))
        model.items = [original]
        model.page = "recent"
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.serverRecentItems.count, 66, "The full page must not truncate to the home's 12 cards")
        XCTAssertEqual(model.serverRecentItems.first?.id, "latest")
        XCTAssertEqual(model.serverBrowseMissingDateCount, 1)
        XCTAssertEqual(model.serverBrowseCatalogItems.count, 67)
        XCTAssertEqual(model.serverBrowseLibraryIDs, ["a", "b"])
        XCTAssertEqual(model.items, [original]); XCTAssertEqual(model.selectedLibraryID, "a")
        XCTAssertEqual(model.query, "preserved"); XCTAssertEqual(model.filterYear, 1999)
        XCTAssertEqual(model.watchFilter, .watched); XCTAssertEqual(model.sortOrder, .yearAscending)
        let parents = log.requests.compactMap { $0.serverFeedQuery["ParentId"] }
        XCTAssertEqual(parents, ["a", "a", "b"], "Never fetch a removed selection or an unselected server view")
    }

    private func assertRevalidating(_ model: ApplicationModel, ids: [String], libraries: [String] = ["a", "b"],
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(model.serverBrowseComplete, file: file, line: line)
        XCTAssertTrue(model.serverBrowseLoading, file: file, line: line)
        XCTAssertFalse(model.serverBrowseContentPending, file: file, line: line)
        XCTAssertNil(model.serverBrowseError, file: file, line: line)
        XCTAssertEqual(model.serverBrowseLibraryIDs, libraries, file: file, line: line)
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ids, file: file, line: line)
        XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), ids, file: file, line: line)
    }

    func testReopeningContinuingRechecksViewsButReusesOnlyTheCompletedFeedInBothModes() async throws {
        for compatibility in [true, false] {
            let fixture = fixture(compatibility: compatibility)
            let model = fixture.model
            let log = ServerFeedRequestLog()
            let changed = ServerFeedFlag(false)
            let views = DispatchGroup(); views.enter()
            let lastLibrary = DispatchGroup(); lastLibrary.enter()
            ServerFeedProtocol.handler = { request in
                log.append(request)
                if request.url!.path.hasSuffix("/Views") {
                    return .init(body: ServerFeedFixture.views, gate: changed.value ? views : nil)
                }
                let library = request.serverFeedQuery["ParentId"]!
                let id = (changed.value ? "new-" : "old-") + library
                var rows = [Self.item(id, ticks: 8)]
                if compatibility { rows.append(Self.item("not-started")) }
                return .init(body: Self.page(rows), gate: changed.value && library == "b" ? lastLibrary : nil)
            }

            model.navigate(to: "continuing")
            try await wait { model.serverBrowseComplete }
            XCTAssertEqual(model.serverContinuingItems.map(\.id), ["old-a", "old-b"])
            XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty, "Only the filtered continuation list belongs to this page")
            XCTAssertEqual(log.requests.count, 3)
            model.navigate(to: "home")
            XCTAssertTrue(model.serverContinuingItems.isEmpty)
            changed.value = true
            model.navigate(to: "continuing")
            // No suspension between the navigation event and the first visible frame.
            assertRevalidating(model, ids: ["old-a", "old-b"])
            try await wait { log.requests.count > 3 }
            XCTAssertEqual(log.requests.dropFirst(3).map { $0.url!.lastPathComponent }, ["Views"])
            assertRevalidating(model, ids: ["old-a", "old-b"])
            views.leave()

            try await wait { log.requests.count >= 6 || !model.serverBrowseLoading }
            let endpoint = compatibility ? "Items" : "Resume"
            XCTAssertEqual(log.requests.dropFirst(3).map { $0.url!.lastPathComponent }, ["Views", endpoint, endpoint])
            XCTAssertEqual(log.requests.dropFirst(3).compactMap { $0.serverFeedQuery["ParentId"] }, ["a", "b"])
            assertRevalidating(model, ids: ["old-a", "old-b"])
            lastLibrary.leave()
            try await wait { !model.serverBrowseLoading }
            XCTAssertTrue(model.serverBrowseComplete)
            XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), ["new-a", "new-b"])
            XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty, "A cached hit must not retain the raw NAS catalog")
            XCTAssertNil(model.serverBrowseError)

            model.navigate(to: "home")
            model.navigate(to: "continuing")
            assertRevalidating(model, ids: ["new-a", "new-b"])
            changed.value = false
            model.refreshServerBrowse()
            XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertEqual(model.serverContinuingItems.map(\.id), ["old-a", "old-b"])
            model.navigate(to: "home")
            changed.value = true
            model.refreshFromToolbar()
            try await wait { model.homeContentReady && !model.isToolbarRefreshing }
            model.navigate(to: "continuing")
            XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending,
                          "Refreshing the home page must also invalidate a cached full list")
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertEqual(model.serverContinuingItems.map(\.id), ["new-a", "new-b"])
            await fixture.close()
        }
    }

    func testCachedContinuingSearchWidensOnlyAfterCheckingCurrentAccessAndFetchingUnstartedFilms() async throws {
        for compatibility in [true, false] {
            let fixture = fixture(compatibility: compatibility)
            let model = fixture.model
            let log = ServerFeedRequestLog()
            let restricted = ServerFeedFlag(false)
            let advanced = ServerFeedFlag(false)
            ServerFeedProtocol.handler = { request in
                log.append(request)
                if request.url!.path.hasSuffix("/Views") {
                    if restricted.value { return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]]) }
                    return .init(body: ServerFeedFixture.views)
                }
                let libraryID = request.serverFeedQuery["ParentId"]!
                var rows = [Self.item("resume-" + libraryID, ticks: advanced.value ? 42 : 10)]
                if !request.url!.path.hasSuffix("/Resume") { rows.append(Self.item("unstarted-" + libraryID)) }
                return .init(body: Self.page(rows))
            }
            model.navigate(to: "continuing")
            try await wait { model.serverBrowseComplete }
            model.navigate(to: "home")
            let coldCount = log.requests.count
            advanced.value = true
            model.navigate(to: "continuing")
            assertRevalidating(model, ids: ["resume-a", "resume-b"])
            XCTAssertTrue(SeatNavigation().requestSearch(model: model))
            XCTAssertEqual(model.searchSource, .continuing)
            XCTAssertEqual(model.searchResults().map(\.id), ["resume-a", "resume-b"])
            XCTAssertEqual(model.searchResults().map(\.userData.playbackPositionTicks), [10, 10])
            try await wait { !model.serverBrowseLoading }
            XCTAssertEqual(model.searchResults().map(\.id), ["resume-a", "resume-b"])
            XCTAssertEqual(model.searchResults().map(\.userData.playbackPositionTicks), [42, 42])
            model.searchTerm = "unstarted"
            XCTAssertTrue(model.searchResults().isEmpty)
            let endpoint = compatibility ? "Items" : "Resume"
            XCTAssertEqual(log.requests.dropFirst(coldCount).map { $0.url!.lastPathComponent }, ["Views", endpoint, endpoint])

            let beforeWidening = log.requests.count
            restricted.value = true
            model.navigate(to: "searchServer")
            try await wait { model.serverBrowseComplete }
            let widened = log.requests.dropFirst(beforeWidening)
            XCTAssertEqual(widened.map { $0.url!.lastPathComponent }, ["Views", "Items"])
            XCTAssertEqual(widened.compactMap { $0.serverFeedQuery["ParentId"] }, ["a"])
            XCTAssertEqual(model.searchResults().map(\.id), ["unstarted-a"])
            XCTAssertFalse(model.serverBrowseCatalogItems.contains { $0.id.hasSuffix("-b") })
            await fixture.close()
        }
    }

    func testContinuingCacheRejectsNarrowerViewsAndDenialsEvenAfterAccessReturns() async throws {
        let fixture = fixture(compatibility: true)
        let model = fixture.model
        let restricted = ServerFeedFlag(false)
        let denied = ServerFeedFlag(false)
        let remainingLibrary = DispatchGroup(); remainingLibrary.enter()
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") {
                if denied.value { return .init(status: 403, body: [:]) }
                if restricted.value { return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]]) }
                return .init(body: ServerFeedFixture.views)
            }
            return .init(body: Self.page([Self.item(request.serverFeedQuery["ParentId"]!, ticks: 9)]),
                         gate: restricted.value ? remainingLibrary : nil)
        }
        model.page = "continuing"
        try await wait { model.serverBrowseComplete }
        model.page = "home"
        restricted.value = true
        model.page = "continuing"
        assertRevalidating(model, ids: ["a", "b"])
        try await wait { log.requests.count >= 5 }
        XCTAssertEqual(model.serverBrowseLibraryIDs, ["a"])
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.browseItems(for: .continuing).isEmpty)
        XCTAssertFalse(model.serverBrowseComplete)
        XCTAssertTrue(model.serverBrowseContentPending)
        remainingLibrary.leave()
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ["a"])
        model.page = "home"
        denied.value = true
        model.page = "continuing"
        assertRevalidating(model, ids: ["a"], libraries: ["a"])
        try await wait { model.serverBrowseError != nil }
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseLibraryIDs.isEmpty)
        XCTAssertFalse(model.hasSearchableServerFeed)
        denied.value = false
        model.page = "home"
        model.page = "continuing"
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertEqual(log.requests.compactMap { $0.serverFeedQuery["ParentId"] }, ["a", "b", "a", "a"])
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ["a"])
    }

    func testContinuingNeverCachesPartialFailedOrCancelledScansButReusesConfirmedEmptyResults() async throws {
        let fixture = fixture(compatibility: true)
        let model = fixture.model
        let failed = ServerFeedFlag(true)
        let delayed = ServerFeedFlag(false)
        let cancelled = DispatchGroup(); cancelled.enter()
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            if request.serverFeedQuery["ParentId"] == "b" {
                if failed.value { return .init(status: 500, body: [:]) }
                return .init(body: Self.page([]), gate: delayed.value ? cancelled : nil)
            }
            return .init(body: Self.page(failed.value || delayed.value ? [Self.item("partial", ticks: 10)] : []))
        }
        model.page = "continuing"
        try await wait { model.serverBrowseError != nil }
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ["partial"])
        model.page = "home"
        failed.value = false
        delayed.value = true
        model.page = "continuing"
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
        try await wait { log.requests.count == 6 }
        XCTAssertTrue(model.serverBrowseLoading)
        model.page = "home"
        delayed.value = false
        model.page = "continuing"
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
        cancelled.leave()
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertTrue(model.serverContinuingItems.isEmpty)
        XCTAssertEqual(log.requests.count, 9)
        model.page = "home"
        model.page = "continuing"
        assertRevalidating(model, ids: [])
        try await wait { !model.serverBrowseLoading }
        XCTAssertTrue(model.serverBrowseComplete && model.serverContinuingItems.isEmpty)
        XCTAssertEqual(log.requests.count, 12, "An empty snapshot must also refresh both libraries")
    }

    func testContinuingRevalidationKeepsCompleteSnapshotOnTransientViewsAndPageFailures() async throws {
        for compatibility in [true, false] {
            let fixture = fixture(compatibility: compatibility)
            let model = fixture.model
            let log = ServerFeedRequestLog()
            let failViews = ServerFeedFlag(false)
            let failPage = ServerFeedFlag(false)
            let cleared = ServerFeedFlag(false)
            ServerFeedProtocol.handler = { request in
                log.append(request)
                if request.url!.path.hasSuffix("/Views") {
                    return failViews.value ? .init(status: 503, body: [:]) : .init(body: ServerFeedFixture.views)
                }
                let library = request.serverFeedQuery["ParentId"]!
                if failPage.value && library == "b" { return .init(status: 500, body: [:]) }
                let id = failPage.value ? "partial" : library
                return .init(body: Self.page(cleared.value ? [] : [Self.item(id, ticks: 10)]))
            }
            model.page = "continuing"
            try await wait { model.serverBrowseComplete }
            for failingViews in [true, false] {
                model.page = "home"
                failViews.value = failingViews
                failPage.value = !failingViews
                let before = log.requests.count
                model.page = "continuing"
                assertRevalidating(model, ids: ["a", "b"])
                try await wait { !model.serverBrowseLoading }
                XCTAssertEqual(log.requests.count - before, failingViews ? 1 : 3)
                XCTAssertTrue(model.serverBrowseComplete)
                XCTAssertNil(model.serverBrowseError)
                XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), ["a", "b"])
            }

            model.page = "home"
            failPage.value = false
            cleared.value = true
            model.page = "continuing"
            assertRevalidating(model, ids: ["a", "b"])
            try await wait { !model.serverBrowseLoading }
            XCTAssertTrue(model.serverBrowseComplete && model.serverContinuingItems.isEmpty)
            model.page = "home"
            model.page = "continuing"
            assertRevalidating(model, ids: [])
            await fixture.close()
        }
    }

    func testContinuingRevalidationRevokesRecoveryFromCachedDetailWhileHomeLibraryRemainsSelected() async throws {
        enum Response { case narrowerViews, deniedViews, deniedCatalog, deniedResume }
        for response in [Response.narrowerViews, .deniedViews, .deniedCatalog, .deniedResume] {
            let fixture = fixture(compatibility: response == .deniedCatalog)
            let model = fixture.model
            let revisiting = ServerFeedFlag(false)
            let checkingViews = ServerFeedFlag(false)
            let views = DispatchGroup()
            ServerFeedProtocol.handler = { request in
                let path = request.url!.path
                if path.hasSuffix("/Views") {
                    guard revisiting.value else { return .init(body: ServerFeedFixture.views) }
                    checkingViews.value = true
                    switch response {
                    case .narrowerViews: return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]], gate: views)
                    case .deniedViews: return .init(status: 403, body: [:], gate: views)
                    case .deniedCatalog, .deniedResume: return .init(body: ServerFeedFixture.views, gate: views)
                    }
                }
                let movie = Self.item("movie-b", ticks: 10)
                if path.hasSuffix("/Items/movie-b") { return .init(body: movie) }
                guard request.serverFeedQuery["ParentId"] == "b" else { return .init(body: Self.page([])) }
                if revisiting.value && (response == .deniedCatalog || response == .deniedResume) {
                    return .init(status: 403, body: [:])
                }
                return .init(body: Self.page([movie]))
            }
            model.refresh()
            try await wait { model.homeContentReady }
            XCTAssertEqual(model.selectedLibraryID, "a")
            model.navigate(to: "continuing")
            try await wait { model.serverBrowseComplete }
            model.navigate(to: "home")
            revisiting.value = true
            views.enter()
            do {
                defer { views.leave() }
                model.navigate(to: "continuing")
                assertRevalidating(model, ids: ["movie-b"])
                try await wait { checkingViews.value }
                let movie = try XCTUnwrap(model.browseItems(for: .continuing).first)
                XCTAssertTrue(model.saveRecovery(item: movie.id, connection: fixture.connection, ticks: 800_000_000, confirmed: false))
                model.showDetail(movie)
                try await wait { !model.detailLoading }
                XCTAssertEqual(model.detail?.id, movie.id)
                model.requestPlayback(movie)
                try await wait { !model.launchingPlayback }
                XCTAssertEqual(model.recoveryPrompt?.item.id, movie.id)
                XCTAssertEqual(model.recoveryPrompt?.remoteTicks, 10)
            }
            try await wait { !model.serverBrowseLoading }
            if response == .narrowerViews {
                XCTAssertEqual(model.serverBrowseLibraryIDs, ["a"])
                XCTAssertTrue(model.serverBrowseComplete)
            } else {
                XCTAssertNotNil(model.serverBrowseError)
            }
            if response != .deniedViews { XCTAssertEqual(model.selectedLibraryID, "a") }
            XCTAssertTrue(model.serverContinuingItems.isEmpty)
            XCTAssertNil(model.detail, "\(response)")
            XCTAssertNil(model.recoveryPrompt, "\(response)")
            model.chooseRecovery(local: true)
            try await wait { !model.launchingPlayback }
            await fixture.close()
        }
    }

    func testCachedDetailPlaybackStopsWhenEitherAccessCheckFailsFirst() async throws {
        for itemDeniedFirst in [true, false] {
            let fixture = fixture()
            let model = fixture.model
            let checkingAccess = ServerFeedFlag(false)
            let preparing = ServerFeedFlag(false)
            let playbackFinished = ServerFeedFlag(false)
            let views = DispatchGroup(), metadata = DispatchGroup()
            let log = ServerFeedRequestLog()
            ServerFeedProtocol.handler = { request in
                log.append(request)
                let path = request.url!.path
                if path.hasSuffix("/Views") {
                    if checkingAccess.value && !itemDeniedFirst {
                        return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]], gate: views)
                    }
                    return .init(body: ServerFeedFixture.views, gate: checkingAccess.value ? views : nil)
                }
                let movie = Self.item("movie-b", ticks: 10)
                if path.hasSuffix("/Items/movie-b") {
                    if !preparing.value { return .init(body: movie) }
                    return itemDeniedFirst ? .init(status: 403, body: [:]) : .init(body: movie, gate: metadata)
                }
                return .init(body: Self.page(request.serverFeedQuery["ParentId"] == "b" ? [movie] : []))
            }
            model.refresh()
            try await wait { model.homeContentReady }
            model.navigate(to: "continuing")
            try await wait { model.serverBrowseComplete }
            model.navigate(to: "home")
            let initialReads = log.requests.count
            checkingAccess.value = true
            views.enter()
            do {
                defer { views.leave() }
                model.navigate(to: "continuing")
                let movie = try XCTUnwrap(model.browseItems(for: .continuing).first)
                try await wait { log.requests.count > initialReads }
                model.showDetail(movie)
                try await wait { !model.detailLoading }
                XCTAssertEqual(model.detail?.id, movie.id)
                preparing.value = true
                if !itemDeniedFirst { metadata.enter() }
                ServerFeedPlaybackLifetime.$current.withValue(ServerFeedPlaybackLifetime(playbackFinished)) {
                    model.requestPlayback(movie)
                }
                XCTAssertFalse(playbackFinished.value, "The playback task must inherit the lifetime marker")
                try await wait { log.requests.filter { $0.url!.path.hasSuffix("/Items/movie-b") }.count == 2 }
                if itemDeniedFirst {
                    try await wait { !model.launchingPlayback }
                    XCTAssertNil(model.detail)
                    XCTAssertNotNil(model.serverBrowseError)
                    XCTAssertFalse(model.serverBrowseLoading)
                    XCTAssertTrue(model.serverContinuingItems.isEmpty)
                }
            }
            try await wait { !model.serverBrowseLoading }
            // A delayed metadata response must not launch after the feed lost B.
            XCTAssertFalse(model.launchingPlayback)
            if !itemDeniedFirst {
                XCTAssertFalse(playbackFinished.value, "Metadata is still blocked despite the cleared launch flag")
                metadata.leave()
            }
            try await wait("Playback preparation did not finish") { playbackFinished.value }
            XCTAssertFalse(model.launchingPlayback)
            XCTAssertNil(model.player)
            XCTAssertNil(model.detail)
            XCTAssertNil(model.recoveryPrompt)
            XCTAssertTrue(model.serverContinuingItems.isEmpty)
            XCTAssertTrue(model.browseItems(for: .continuing).isEmpty)
            XCTAssertFalse(model.serverBrowseLibraryIDs.contains("b"))
            if itemDeniedFirst {
                model.navigate(to: "home")
                model.navigate(to: "continuing")
                XCTAssertTrue(model.serverBrowseContentPending && model.serverContinuingItems.isEmpty)
            }
            await fixture.close()
        }
    }

    func testContinuingRevalidationDenialClearsCachedListAndSearchInBothModes() async throws {
        for compatibility in [true, false] {
            let fixture = fixture(compatibility: compatibility)
            let model = fixture.model
            let denied = ServerFeedFlag(false)
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
                let library = request.serverFeedQuery["ParentId"]!
                if denied.value && library == "b" { return .init(status: compatibility ? 403 : 401, body: [:]) }
                return .init(body: Self.page([Self.item(library, ticks: 12)]))
            }
            model.page = "continuing"
            try await wait { model.serverBrowseComplete }
            model.page = "home"
            denied.value = true
            model.page = "continuing"
            XCTAssertTrue(SeatNavigation().requestSearch(model: model))
            XCTAssertEqual(model.searchResults().map(\.id), ["a", "b"])
            try await wait { !model.serverBrowseLoading }
            XCTAssertNotNil(model.serverBrowseError)
            XCTAssertFalse(model.serverBrowseComplete || model.hasSearchableServerFeed)
            XCTAssertTrue(model.serverContinuingItems.isEmpty && model.searchResults().isEmpty)
            XCTAssertTrue(model.serverBrowseLibraryIDs.isEmpty)
            denied.value = false
            model.page = "home"
            model.page = "continuing"
            XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
            await fixture.close()
        }
    }

    func testLeavingDuringContinuingRevalidationKeepsOnlyThePreviousCompleteSnapshot() async throws {
        let fixture = fixture()
        let model = fixture.model
        let changed = ServerFeedFlag(false)
        let pause = ServerFeedFlag(false)
        let paused = ServerFeedFlag(false)
        let lastLibrary = DispatchGroup(); lastLibrary.enter()
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let library = request.serverFeedQuery["ParentId"]!
            let hold = pause.value && library == "b"
            let id = (pause.value ? "cancelled-" : (changed.value ? "new-" : "old-")) + library
            if hold { paused.value = true }
            return .init(body: Self.page([Self.item(id, ticks: 10)]), gate: hold ? lastLibrary : nil)
        }
        model.page = "continuing"
        try await wait { model.serverBrowseComplete }
        model.page = "home"
        pause.value = true
        model.page = "continuing"
        try await wait { paused.value || !model.serverBrowseLoading }
        XCTAssertTrue(paused.value)
        assertRevalidating(model, ids: ["old-a", "old-b"])
        model.page = "home"
        XCTAssertTrue(model.serverContinuingItems.isEmpty && !model.serverBrowseLoading)
        pause.value = false
        changed.value = true
        model.page = "continuing"
        assertRevalidating(model, ids: ["old-a", "old-b"])
        lastLibrary.leave()
        try await wait { !model.serverBrowseLoading }
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ["new-a", "new-b"])
        XCTAssertNil(model.serverBrowseError)
    }

    func testContinuingSnapshotOnlySurvivesTransientReadFailures() {
        let transient: [Error] = [
            MediaServerError.network, MediaServerError.httpStatus(408), MediaServerError.httpStatus(429),
            MediaServerError.httpStatus(503), LibraryCatalogError.changedDuringLoading
        ]
        let invalidating: [Error] = [
            CredentialStoreError.notFound, MediaServerError.certificate(.certificateChanged),
            MediaServerError.invalidScope, MediaServerError.httpStatus(401), MediaServerError.httpStatus(403),
            MediaServerError.invalidResponse, LibraryCatalogError.invalidPage, LibraryCatalogError.tooLarge
        ]
        for error in transient { XCTAssertTrue(ServerBrowseFeed.canRetainSnapshot(after: error), String(describing: error)) }
        for error in invalidating { XCTAssertFalse(ServerBrowseFeed.canRetainSnapshot(after: error), String(describing: error)) }
    }

    func testContinuingSnapshotHasNoAgeLimitAndRequiresExactIdentityAndOrderedScope() {
        let connection = fixture().connection
        let snapshot = ServerBrowseFeed.ContinuingSnapshot(connection: connection, libraryIDs: ["a", "b"], items: [])
        XCTAssertNotNil(snapshot.rows(for: connection, libraryIDs: ["a", "b"]))
        XCTAssertNil(snapshot.rows(for: connection, libraryIDs: ["b", "a"]))
        XCTAssertNil(snapshot.rows(for: connection, libraryIDs: ["a"]))
        var changed = connection
        changed.userID = "different"
        XCTAssertNil(snapshot.rows(for: changed, libraryIDs: ["a", "b"]))
        changed = connection
        changed.libraryIDs = ["a", "b"]
        XCTAssertNil(snapshot.rows(for: changed, libraryIDs: ["a", "b"]))
    }

    private func reopenFeed(in directory: URL, missingCredentials: Bool = false) throws -> ServerFeedFixture {
        let storage = try ApplicationStorage(directory: directory)
        let session = ServerFeedFixture(storage: storage, connection: try XCTUnwrap(storage.load().connections.first),
                                        missingCredentials: missingCredentials)
        addTeardownBlock { await session.close() }
        return session
    }

    private static func browseReply(_ request: URLRequest, version: String, empty: Bool = false) -> ServerFeedProtocol.Reply {
        if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
        if empty || request.url!.path.hasSuffix("/Resume") { return .init(body: page([])) }
        let library = request.serverFeedQuery["ParentId"] ?? "missing"
        if request.serverFeedQuery["Filters"] == "IsFavorite" {
            // Episodes cannot be reconstructed by filtering the ordinary catalog.
            return .init(body: page([item("\(version)-favorite-\(library)", type: "Episode", favorite: true)]))
        }
        func season(_ title: String, _ number: Int) -> [String: Any] {
            var row = item("\(version)-\(title)-\(number)", type: "Series", date: nil)
            row["Name"] = "\(title) 第 \(number) 季"
            return row
        }
        let rows: [[String: Any]] = library == "a"
            ? [item("\(version)-film-a"), season("single", 1), season("single", 2), season("split", 1),
               season("shared", 1), season("shared", 2)]
            : [item("\(version)-film-b", date: "2026-11-02T00:00:00Z"), season("split", 2),
               item("\(version)-shared-1", type: "Movie")]
        return .init(body: page(rows))
    }

    private func primeBrowseProfile(empty: Bool = false) async throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatBrowse-\(UUID().uuidString)")
        let storage = try ApplicationStorage(directory: directory)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let connection = ServerFeedFixture.makeConnection(compatibility: false)
        var saved = SavedApplication()
        saved.connections = [connection]; saved.selectedID = connection.id
        saved.applicationPreferences.startupPage = .lastBrowsed
        try storage.save(saved)
        let first = try reopenFeed(in: directory)
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "old", empty: empty) }
        first.model.refresh()
        try await wait { first.model.homeContentReady && first.model.catalogComplete }
        for destination in [BrowseDestination.favorites, .recent] {
            first.model.navigate(to: destination.rawValue)
            try await wait { first.model.serverBrowseComplete && !first.model.serverBrowseLoading }
            XCTAssertEqual(first.model.browseItems(for: destination).count, empty ? 0 : 2)
        }
        await first.close()
        return directory
    }

    private func singleBrowseProfile(_ scope: ContinuingCache.BrowseScope, restoring page: BrowseDestination = .home) async throws -> URL {
        let directory = try await primeBrowseProfile()
        let storage = try ApplicationStorage(directory: directory)
        var saved = try storage.load()
        let connection = try XCTUnwrap(saved.connections.first)
        saved.browsingLocations = [.init(connection: connection, page: page.rawValue, libraryID: "a")]
        try storage.save(saved)
        let cache = ContinuingCache(directory: directory)
        for other in ContinuingCache.BrowseScope.allCases where other != scope {
            cache.removeBrowse(other, connectionID: connection.id)
        }
        cache.remove(.home, connectionID: connection.id)
        cache.remove(.all, connectionID: connection.id)
        await cache.flush()
        let retained = await cache.loadBrowse(scope, for: connection)
        XCTAssertEqual(retained?.libraryIDs, ["a", "b"])
        return directory
    }

    func testLibraryHistoryRestoresPendingSelectionWithoutGrantingAccess() async throws {
        let directory = try await singleBrowseProfile(.home, restoring: .library)
        let warm = try reopenFeed(in: directory)
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "old") }
        warm.model.refresh()
        try await wait { warm.model.homeContentReady }
        warm.model.navigate(to: "library", libraryID: "b")
        try await wait { warm.model.homeContentReady && warm.model.selectedLibraryID == "b" }
        await warm.close()

        let current = try reopenFeed(in: directory)
        let model = current.model
        let gate = DispatchGroup()
        gate.enter()
        do {
            defer { gate.leave() }
            ServerFeedProtocol.handler = { request in
                var response = Self.browseReply(request, version: "new")
                if request.url!.path.hasSuffix("/Views") { response.gate = gate }
                return response
            }
            model.refresh()
            try await wait { model.showsLibraryPreview && model.libraryDisplayID == "b" }
            model.navigate(to: "library", libraryID: "a")
            try await wait { model.libraryGridItems.contains { $0.id == "old-film-a" } }
            model.navigate(to: "library", libraryID: "a")
            XCTAssertTrue(model.canNavigateBack)
            model.navigateBack()
            XCTAssertEqual(model.libraryDisplayID, "b")
            XCTAssertTrue(model.libraryGridItems.contains { $0.id == "old-film-b" })
            XCTAssertFalse(model.hasSearchableLibrary)
            XCTAssertFalse(model.canNavigateBack)
            model.navigateForward()
            XCTAssertEqual(model.libraryDisplayID, "a")
            XCTAssertFalse(model.hasSearchableLibrary)
            XCTAssertTrue(model.selectedLibraryID.isEmpty && model.libraries.isEmpty)
            let item = try XCTUnwrap(model.libraryGridItems.first { $0.id == "old-film-a" })
            model.showDetail(item)
            XCTAssertEqual(model.detail?.id, item.id)
            model.navigate(to: "library", libraryID: "b")
            model.navigateBack()
            XCTAssertNil(model.detail)
            XCTAssertEqual(model.libraryDisplayID, "a", "An unverified detail must not block return to its preview grid")
        }
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertEqual(model.selectedLibraryID, "a")
        XCTAssertTrue(model.libraryGridItems.contains { $0.id == "new-film-a" })
    }

    func testRapidTabChangesKeepTheLiveCatalogAndRevalidateOnlyTheSettledHome() async throws {
        let model = fixture().model
        let log = ServerFeedRequestLog()
        let changed = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            log.append(request)
            return Self.browseReply(request, version: changed.value ? "new" : "old")
        }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        let previous = model.items
        XCTAssertTrue(previous.contains { $0.id == "old-film-a" })
        model.navigate(to: "favorites")
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        let requests = log.requests.count
        changed.value = true
        for _ in 0..<3 {
            model.navigate(to: "home")
            XCTAssertTrue(model.homeContentReady && model.catalogComplete)
            XCTAssertTrue(model.items == previous, "Do not tear down or re-sort a live catalog while switching tabs")
            model.navigate(to: "favorites")
            XCTAssertFalse(model.favoriteGroups.isEmpty)
        }
        model.navigate(to: "home")
        XCTAssertTrue(model.items == previous)
        try await wait("A settled Home still refreshes from the server") {
            model.homeContentReady && model.items.contains { $0.id == "new-film-a" }
        }
        let latest = log.requests.dropFirst(requests)
        XCTAssertEqual(latest.filter { $0.url?.lastPathComponent == "Views" }.count, 1)
        model.navigate(to: "favorites")
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        let afterFavorites = log.requests.count
        model.navigate(to: "home")
        model.refreshFromToolbar()
        XCTAssertTrue(model.catalogLoading, "An explicit refresh takes precedence")
        try await wait { model.homeContentReady && model.catalogComplete }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(log.requests.dropFirst(afterFavorites).filter { $0.url?.lastPathComponent == "Views" }.count, 1)
    }

    func testReturningFromFavoritesKeepsIdenticalHomeRowsWithoutBroadcastingDuringRecheck() async throws {
        try await checkHomeRevalidationAfterFavorites(.unchanged)
    }

    func testReturningFromFavoritesPublishesChangedCatalogBeforeLateResumeProgress() async throws {
        try await checkHomeRevalidationAfterFavorites(.changed)
    }

    func testReturningFromFavoritesRetiresVerifiedHomeRowsWhenViewsDeniesAccess() async throws {
        try await checkHomeRevalidationAfterFavorites(.denied)
    }

    func testReturningFromFavoritesDropsRevokedRowsBeforeReplacementLibraryReplies() async throws {
        try await checkHomeRevalidationAfterFavorites(.replacement)
    }

    func testReturningFromFavoritesClearsHomeForSuccessfulEmptyViews() async throws {
        try await checkHomeRevalidationAfterFavorites(.empty)
    }

    func testReturningFromFavoritesAcceptsResumeFirstWithoutCompletingHome() async throws {
        try await checkHomeRevalidationAfterFavorites(.changed, resumeFirst: true)
    }

    func testToolbarRefreshSupersedesAnInFlightHomeRecheck() async throws {
        try await checkHomeRevalidationAfterFavorites(.interrupted)
    }

    private enum HomeRecheckReply { case unchanged, changed, denied, replacement, empty, interrupted }

    private func checkHomeRevalidationAfterFavorites(_ result: HomeRecheckReply, resumeFirst: Bool = false) async throws {
        let model = fixture().model
        let checking = ServerFeedFlag(false)
        let manual = ServerFeedFlag(false)
        let requests = ServerFeedRequestLog()
        let views = DispatchGroup(), catalog = DispatchGroup(), resume = DispatchGroup()
        ServerFeedProtocol.handler = { request in
            let explicit = manual.value
            let recheck = checking.value && !explicit
            if recheck || explicit { requests.append(request) }
            let changed = recheck && (result == .changed || result == .interrupted)
            switch request.url!.lastPathComponent {
            case "Views":
                if recheck && result == .denied { return .init(status: 403, body: [:], gate: views) }
                if recheck && result == .empty { return .init(body: Self.page([]), gate: views) }
                if recheck && result == .replacement {
                    return .init(body: Self.page([["Id": "b", "Name": "Mixed content", "CollectionType": "mixed"]]), gate: views)
                }
                return .init(body: ServerFeedFixture.views, gate: recheck || explicit ? views : nil)
            case "Resume":
                let ticks: Int64 = explicit ? 60_000_000 : (changed ? 40_000_000 : 20_000_000)
                let rows: [[String: Any]] = request.serverFeedQuery["ParentId"] == "a"
                    ? [Self.item("resume-a", ticks: ticks)] : []
                return .init(body: Self.page(rows), gate: recheck ? resume : nil)
            default:
                if request.serverFeedQuery["Filters"] == "IsFavorite" {
                    return Self.browseReply(request, version: "live")
                }
                var film = Self.item(request.serverFeedQuery["ParentId"] == "b" ? "film-b" : "same-film")
                film["Name"] = explicit ? "手动刷新" : (changed ? "更新后的片名" : "原片名")
                film["BackdropImageTags"] = ["cover"]
                return .init(body: Self.page([film]), gate: recheck ? catalog : nil)
            }
        }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertEqual(model.homeRecommendations.first?.name, "原片名")
        XCTAssertEqual(model.continuing.map(\.id), ["resume-a"])
        XCTAssertNotNil(model.homeSnapshot)
        model.navigate(to: "favorites")
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        let original = model.items
        let rail = model.continuing
        XCTAssertEqual(original.map(\.id), ["same-film"])
        XCTAssertEqual(rail.first?.userData.playbackPositionTicks, 20_000_000)
        var held = [views, catalog, resume]
        held.forEach { $0.enter() }
        defer { held.forEach { $0.leave() } }
        checking.value = true
        model.navigate(to: "home")

        // Exclude the synchronous tab change, but include the entire deferred recheck.
        let revision = model.libraryGridRevision
        var broadcasts = 0
        var updates = [String]()
        var subscriptions = Set<AnyCancellable>()
        model.objectWillChange.sink { broadcasts += 1 }.store(in: &subscriptions)
        model.$items.dropFirst().sink { _ in updates.append("items") }.store(in: &subscriptions)
        model.$displayedItems.dropFirst().sink { _ in updates.append("sorted") }.store(in: &subscriptions)
        model.$continuing.dropFirst().sink { _ in updates.append("resume") }.store(in: &subscriptions)
        defer { subscriptions.removeAll() }
        try await wait { model.libraryListPending && !requests.requests.isEmpty }
        XCTAssertEqual(requests.requests.map { $0.url!.lastPathComponent }, ["Views"])
        XCTAssertTrue(model.loading && model.catalogLoading && model.continuingLoading)
        XCTAssertFalse(model.homeContentReady)
        XCTAssertEqual(model.items, original)
        XCTAssertEqual(model.libraryGridItems, original)
        XCTAssertEqual(model.continuing, rail)
        XCTAssertEqual(broadcasts, 0)
        XCTAssertEqual(updates, [])

        held.removeFirst().leave() // Views
        if result == .denied || result == .empty || result == .replacement {
            let replacing = result == .replacement
            try await wait { !model.libraryListPending && (replacing ? requests.requests.count >= 3 : model.homeContentReady) }
            XCTAssertTrue(model.items.isEmpty && model.libraryGridItems.isEmpty && model.continuing.isEmpty)
            XCTAssertTrue(model.homeRecommendations.isEmpty && model.displayedContinuing.isEmpty)
            XCTAssertEqual(model.total, 0)
            XCTAssertNil(model.homeSnapshot)
            XCTAssertGreaterThan(broadcasts, 0)
            if !replacing {
                XCTAssertFalse(model.loading || model.hasSearchableLibrary)
                XCTAssertEqual(model.catalogFailed, result == .denied)
                XCTAssertEqual(model.catalogComplete, result == .empty)
                XCTAssertEqual(requests.requests.count, 1, "No media reads without an authorized library")
                return
            }
            XCTAssertEqual(model.libraries.map(\.id), ["b"])
            XCTAssertEqual(model.selectedLibraryID, "b")
            XCTAssertEqual(requests.requests.dropFirst().compactMap { $0.serverFeedQuery["ParentId"] }, ["b", "b"])
            held.removeFirst().leave()
            held.removeFirst().leave()
            try await wait { model.homeContentReady && model.catalogComplete }
            XCTAssertEqual(model.items.map(\.id), ["film-b"])
            XCTAssertEqual(model.homeRecommendations.map(\.id), ["film-b"])
            XCTAssertEqual(model.homeSnapshot?.homeLibraryID, "b")
            XCTAssertTrue(model.displayedContinuing.isEmpty)
            return
        }
        try await wait { !model.libraryListPending && requests.requests.count >= 3 }
        XCTAssertTrue(model.catalogLoading && model.continuingLoading)
        XCTAssertEqual(model.items, original)
        XCTAssertEqual(model.continuing, rail)
        XCTAssertEqual(broadcasts, 0)
        XCTAssertEqual(updates, [])

        if result == .interrupted {
            // Hold the second Views reply while both superseded reads finish or cancel.
            views.enter()
            held.append(views)
            manual.value = true
            model.refreshFromToolbar()
            held.removeFirst().leave()
            held.removeFirst().leave()
            try await wait { requests.requests.filter { $0.url!.lastPathComponent == "Views" }.count == 2 }
            XCTAssertTrue(model.isToolbarRefreshing && model.libraryListPending)
            XCTAssertTrue(model.catalogLoading && model.continuingLoading)
            XCTAssertFalse(model.homeContentReady)
            XCTAssertTrue(model.items.isEmpty)
            held.removeFirst().leave()
            try await wait { model.homeContentReady && model.catalogComplete && !model.isToolbarRefreshing }
            XCTAssertEqual(model.items.first?.name, "手动刷新")
            XCTAssertEqual(model.homeSnapshot?.recommendations.first?.name, "手动刷新")
            XCTAssertEqual(model.continuing.first?.userData.playbackPositionTicks, 60_000_000)
            return
        }
        if resumeFirst {
            held.removeLast().leave()
            try await wait { !model.continuingLoading }
            XCTAssertTrue(model.loading && model.catalogLoading)
            XCTAssertFalse(model.homeContentReady)
            XCTAssertEqual(model.items, original)
            XCTAssertEqual(model.continuing.first?.userData.playbackPositionTicks, 40_000_000)
            XCTAssertEqual(updates, ["resume"])
        }
        held.removeFirst().leave() // Catalog
        try await wait { !model.catalogLoading && model.catalogComplete }
        XCTAssertFalse(model.loading)
        XCTAssertEqual(model.homeContentReady, resumeFirst)
        XCTAssertEqual(model.continuingLoading, !resumeFirst)
        XCTAssertEqual(model.items.map(\.id), original.map(\.id))
        XCTAssertEqual(model.items.first?.name, result == .changed ? "更新后的片名" : "原片名")
        XCTAssertEqual(model.libraryGridItems, model.items)
        XCTAssertEqual(model.homeSnapshot?.recommendations.first, model.items.first)
        if !resumeFirst {
            XCTAssertEqual(model.continuing, rail)
            XCTAssertEqual(updates.sorted(), result == .changed ? ["items", "sorted"] : [])
            if result == .unchanged { XCTAssertEqual(broadcasts, 0) }
            held.removeFirst().leave() // Resume
        }
        try await wait { model.homeContentReady && !model.continuingLoading }
        let reads = requests.requests
        XCTAssertEqual(reads.filter { $0.url!.lastPathComponent == "Views" }.count, 1)
        XCTAssertEqual(reads.filter { $0.url!.lastPathComponent == "Items" }.compactMap { $0.serverFeedQuery["ParentId"] }, ["a"])
        XCTAssertEqual(reads.filter { $0.url!.lastPathComponent == "Resume" }.compactMap { $0.serverFeedQuery["ParentId"] }, ["a", "b"])
        if result == .unchanged {
            XCTAssertEqual(model.continuing, rail)
            XCTAssertEqual(model.libraryGridRevision, revision)
            XCTAssertEqual(updates, [])
            XCTAssertEqual(broadcasts, 0)
        } else {
            XCTAssertEqual(model.continuing.first?.userData.playbackPositionTicks, 40_000_000)
            XCTAssertEqual(updates.sorted(), ["items", "resume", "sorted"])
            XCTAssertGreaterThan(broadcasts, 0)
        }
    }

    func testWarmLibraryReplyReleasesPickerWithoutInvalidatingTheLoadingCatalog() async throws {
        let model = fixture().model
        let requests = ServerFeedRequestLog()
        let checking = ServerFeedFlag(false)
        let views = DispatchGroup(), media = DispatchGroup()
        ServerFeedProtocol.handler = { request in
            requests.append(request)
            var reply = Self.browseReply(request, version: "v1")
            if checking.value { reply.gate = request.url!.path.hasSuffix("/Views") ? views : media }
            return reply
        }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertNotNil(model.homeSnapshot)
        let before = requests.requests.count
        views.enter()
        media.enter()
        checking.value = true
        model.refresh(preservingHomeRecommendations: true, automatic: true)
        try await wait { requests.requests.count > before && model.libraryListPending }
        let pickerChanged = ServerFeedFlag(false), shelfChanged = ServerFeedFlag(false)
        withObservationTracking {
            XCTAssertTrue(model.libraryListPending)
        } onChange: { pickerChanged.value = true }
        withObservationTracking {
            XCTAssertTrue(model.showsCachedHome)
            XCTAssertTrue(model.catalogContentPending)
        } onChange: { shelfChanged.value = true }
        var broadcasts = 0
        let subscription = model.objectWillChange.sink { broadcasts += 1 }
        views.leave()
        try await wait { !model.libraryListPending && requests.requests.count >= before + 3 }
        subscription.cancel()
        XCTAssertTrue(pickerChanged.value)
        XCTAssertFalse(shelfChanged.value)
        XCTAssertEqual(broadcasts, 0)
        XCTAssertTrue(model.catalogContentPending && model.continuingLoading && model.showsCachedHome)
        media.leave()
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertFalse(model.showsCachedHome)
    }

    func testWarmHomeVerifiesAccessAndSkipsIdenticalPresentationUpdates() async throws {
        let model = fixture().model
        let requests = ServerFeedRequestLog()
        let renamed = ServerFeedFlag(false)
        let changedArt = ServerFeedFlag(false)
        let progressed = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            requests.append(request)
            if !request.url!.path.hasSuffix("/Views"), !request.url!.path.hasSuffix("/Resume"),
               request.serverFeedQuery["Filters"] != "IsFavorite" {
                var film = Self.item("same-id", ticks: progressed.value ? 30_000_000 : 0)
                film["Name"] = renamed.value ? "新标题" : "原标题"
                film["BackdropImageTags"] = [changedArt.value ? "new" : "old"]
                return .init(body: Self.page([film]))
            }
            return Self.browseReply(request, version: "v1")
        }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertEqual(model.homeRecommendations.first?.name, "原标题")
        XCTAssertNotNil(model.homeSnapshot)
        var updates = [String]()
        var subscriptions = Set<AnyCancellable>()
        model.$homeRecommendations.dropFirst().sink { _ in updates.append("recommendations") }.store(in: &subscriptions)
        model.$homeSnapshot.dropFirst().sink { _ in updates.append("home") }.store(in: &subscriptions)
        model.$libraries.dropFirst().sink { _ in updates.append("libraries") }.store(in: &subscriptions)
        defer { subscriptions.removeAll() }
        for change in 0...3 {
            model.navigate(to: "favorites")
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            updates.removeAll()
            let before = requests.requests.count
            renamed.value = change >= 1
            changedArt.value = change >= 2
            progressed.value = change >= 3
            model.navigate(to: "home")
            try await wait {
                let reads = requests.requests.dropFirst(before)
                return reads.contains { $0.url!.path.hasSuffix("/Views") }
                    && reads.contains { $0.serverFeedQuery["ParentId"] == "a" && !$0.url!.path.hasSuffix("/Resume") }
                    && model.homeContentReady && model.catalogComplete
            }
            let reads = requests.requests.dropFirst(before)
            XCTAssertEqual(reads.filter { $0.url!.path.hasSuffix("/Views") }.count, 1)
            XCTAssertEqual(reads.filter { $0.url!.path.hasSuffix("/Resume") }.compactMap { $0.serverFeedQuery["ParentId"] }, ["a", "b"])
            XCTAssertEqual(updates.sorted(), change == 0 ? [] : ["home", "recommendations"])
            XCTAssertEqual(model.homeSnapshot?.recommendations.first?.name, renamed.value ? "新标题" : "原标题")
            XCTAssertEqual(model.homeRecommendations.first?.backdropImageTags, [changedArt.value ? "new" : "old"])
            XCTAssertEqual(model.homeSnapshot?.recommendations.first, model.items.first)
        }
    }

    func testInterruptedHomeTabRechecksAccessAfterSearchOrDetailAndIgnoresLateFavorites() async throws {
        enum Interruption: CaseIterable { case search, changeScope, detail }
        for interruption in Interruption.allCases {
            let model = fixture().model
            let changing = ServerFeedFlag(false)
            let waiting = ServerFeedFlag(false)
            let favoriteRead = DispatchGroup()
            favoriteRead.enter()
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Views") && changing.value {
                    if !waiting.value {
                        waiting.value = true
                        return .init(body: ServerFeedFixture.views, gate: favoriteRead)
                    }
                    return .init(body: ["Items": [["Id": "b", "Name": "B"]]])
                }
                if request.url!.path.hasSuffix("/Items/old-film-a") { return .init(body: Self.item("old-film-a")) }
                return Self.browseReply(request, version: changing.value ? "new" : "old")
            }
            model.refresh()
            try await wait { model.homeContentReady && model.catalogComplete }
            let item = try XCTUnwrap(model.items.first { $0.id == "old-film-a" })
            changing.value = true
            model.navigate(to: "favorites")
            do { try await wait { waiting.value } } catch { favoriteRead.leave(); throw error }
            model.navigate(to: "home")
            if interruption != .detail {
                XCTAssertTrue(SeatNavigation().requestSearch(model: model))
                if interruption == .changeScope {
                    model.navigate(to: "searchServer")
                    model.navigate(to: "searchLibrary")
                }
                model.cancelSearch()
            } else {
                model.showDetail(item, fromHero: true)
                try await Task.sleep(for: .milliseconds(350))
                XCTAssertEqual(model.detail?.id, item.id)
                model.navigateBack()
            }
            XCTAssertEqual(model.page, "home")
            XCTAssertNil(model.detail)
            try await wait("A tab's pending access check must survive a transient overlay") {
                model.homeContentReady && model.selectedLibraryID == "b" && model.catalogComplete
            }
            favoriteRead.leave()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(model.libraries.map(\.id), ["b"])
            XCTAssertTrue(model.items.contains { $0.id == "new-film-b" })
            XCTAssertFalse(model.items.contains { $0.id == "old-film-a" })
        }
    }

    func testSearchReturnReusesOnlyTheCompleteLiveOriginCatalog() async throws {
        let model = fixture().model
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            return Self.browseReply(request, version: "live")
        }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertNotNil(model.homeSnapshot)
        let original = model.items
        let navigation = SeatNavigation()
        let homeRequests = log.requests.count
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(model.page, "searchLibrary")
        model.cancelSearch()
        XCTAssertEqual(model.page, "home")
        XCTAssertTrue(model.catalogComplete && model.homeContentReady)
        XCTAssertEqual(model.items, original)
        try await wait { model.homeContentReady }
        XCTAssertEqual(log.requests.count, homeRequests)

        model.navigate(to: "library", level: .shelf)
        model.query = "live-film"
        let filtered = model.libraryGridItems
        XCTAssertEqual(filtered.map(\.id), ["live-film-a"])
        XCTAssertTrue(navigation.requestSearch(model: model))
        model.navigate(to: "searchServer")
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        let widenedRequests = log.requests.count
        XCTAssertGreaterThan(widenedRequests, homeRequests)
        model.cancelSearch()
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.browseLevel, .shelf)
        XCTAssertEqual(model.libraryGridItems, filtered)
        XCTAssertTrue(model.catalogComplete && model.homeContentReady && !model.showsLibraryPreview)
        try await wait { model.homeContentReady }
        XCTAssertEqual(log.requests.count, widenedRequests)

        model.navigateBack()
        XCTAssertEqual(model.page, "home")
        XCTAssertTrue(model.catalogLoading, "Leaving a regular shelf must still revalidate Home")
        try await wait { model.homeContentReady }
        XCTAssertGreaterThan(log.requests.count, widenedRequests)
    }

    func testSearchReturnRetriesFailedHomeReadsAndCannotReviveARevokedLibrary() async throws {
        let model = fixture().model
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "live") }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        for failure in ["Items", "Resume"] {
            ServerFeedProtocol.handler = { request in
                if request.url!.lastPathComponent == failure { return .init(status: 503, body: [:]) }
                return Self.browseReply(request, version: "live")
            }
            model.refresh(automatic: true)
            try await wait { model.homeContentReady }
            XCTAssertEqual(model.catalogFailed, failure == "Items")
            XCTAssertTrue(SeatNavigation().requestSearch(model: model))
            ServerFeedProtocol.handler = { Self.browseReply($0, version: "recovered") }
            model.cancelSearch()
            XCTAssertTrue(model.catalogLoading)
            try await wait { model.homeContentReady && model.catalogComplete }
            XCTAssertTrue(model.items.contains { $0.id == "recovered-film-a" })
        }
        model.navigate(to: "library")
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        ServerFeedProtocol.handler = { _ in .init(status: 503, body: [:]) }
        model.navigate(to: "searchServer")
        try await wait { !model.serverBrowseLoading && model.serverBrowseError != nil }
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "verified") }
        model.cancelSearch()
        XCTAssertEqual(model.page, "library")
        XCTAssertTrue(model.catalogLoading)
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertTrue(model.items.contains { $0.id == "verified-film-a" })

        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        ServerFeedProtocol.handler = { _ in .init(status: 403, body: [:]) }
        model.navigate(to: "searchServer")
        try await wait { !model.serverBrowseLoading && !model.canBrowseCurrentMedia }
        model.cancelSearch()
        XCTAssertFalse(model.hasSearchableLibrary)
        XCTAssertTrue(model.libraryGridItems.isEmpty)
        XCTAssertNil(model.homeSnapshot)
        XCTAssertFalse(model.canNavigateBack)
    }

    func testLibraryHistoryReattachesTheSameGridDuringHomeRefresh() async throws {
        let directory = try await singleBrowseProfile(.home, restoring: .library)
        let current = try reopenFeed(in: directory)
        let model = current.model
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "old") }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        let gate = DispatchGroup()
        gate.enter()
        do {
            defer { gate.leave() }
            ServerFeedProtocol.handler = { _ in .init(status: 503, body: [:], gate: gate) }
            model.query = "old-film"
            model.navigate(to: "home")
            XCTAssertTrue(model.catalogLoading)
            model.navigateBack()
            XCTAssertEqual(model.page, "library")
            XCTAssertEqual(model.libraryGridItems.map(\.id), ["old-film-a"])
        }
        try await wait { model.homeContentReady }
        XCTAssertEqual(model.libraryGridItems.map(\.id), ["old-film-a"])
        XCTAssertNil(model.errorMessage)
    }

    func testLibrarySearchKeepsVerifiedPreviewWhileCatalogIsPendingAndAfter503() async throws {
        let directory = try await singleBrowseProfile(.catalog, restoring: .library)
        let current = try reopenFeed(in: directory)
        let model = current.model
        let gate = DispatchGroup()
        gate.enter()
        do {
            defer { gate.leave() }
            ServerFeedProtocol.handler = { request in
                if request.serverFeedQuery["ParentId"] == "a" { return .init(status: 503, body: [:], gate: gate) }
                return Self.browseReply(request, version: "new")
            }
            model.refresh()
            try await wait { model.showsLibraryPreview && model.hasSearchableLibrary }
            XCTAssertTrue(model.items.isEmpty && model.catalogLoading)
            model.query = "old-film"
            XCTAssertEqual(model.libraryGridItems.map(\.id), ["old-film-a"])
            let preview = model.libraryGridRevision
            model.navigate(to: "searchList")
            XCTAssertEqual(model.libraryGridRevision, preview)
            model.searchTerm = model.query
            XCTAssertEqual(model.searchResults().map(\.id), ["old-film-a"])
            model.searchTerm = "single"
            XCTAssertEqual(model.searchResults().count, 2)
        }
        try await wait { model.homeContentReady }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.searchResults().count, 2)
        model.navigate(to: "searchServer")
        model.navigate(to: "searchLibrary")
        XCTAssertEqual(model.searchDirectory.count, 6, "Widening search must read the verified, unfiltered library")
        model.navigate(to: "searchList")
        XCTAssertEqual(model.searchResults().count, 2)
        model.navigate(to: "movies")
        model.navigateBack()
        XCTAssertEqual(model.page, "searchList")
        XCTAssertEqual(model.searchResults().count, 2)
        model.cancelSearch()
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.libraryGridItems.map(\.id), ["old-film-a"])
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "new", empty: true) }
        model.refreshFromToolbar()
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertTrue(model.libraryGridItems.isEmpty && !model.showsLibraryPreview)
        await current.close()
        let cache = ContinuingCache(directory: directory)
        let updated = await cache.loadLibrary("a", for: current.connection)
        XCTAssertEqual(updated?.items.count, 0)
    }

    func testLibraryRestorationPurgesDeniedAndMissingCredentialScopes() async throws {
        for condition in ["credentials", "narrower", "401", "403"] {
            let directory = try await singleBrowseProfile(.catalog, restoring: .library)
            let current = try reopenFeed(in: directory, missingCredentials: condition == "credentials")
            let model = current.model
            ServerFeedProtocol.handler = { request in
                if condition == "credentials" { XCTFail("A missing credential must stop before discovery") }
                if condition == "narrower", request.url!.path.hasSuffix("/Views") {
                    return .init(body: ["Items": [["Id": "b", "Name": "Only B"]]])
                }
                if condition == "401" { return .init(status: 401, body: [:]) }
                if condition == "403", request.serverFeedQuery["ParentId"] == "a" { return .init(status: 403, body: [:]) }
                return Self.browseReply(request, version: "new")
            }
            model.refresh()
            try await wait { model.homeContentReady }
            XCTAssertFalse(model.showsLibraryPreview)
            XCTAssertFalse(model.libraryDisplayLibraries.contains { $0.id == "a" })
            XCTAssertFalse(model.libraryGridItems.contains { $0.id == "old-film-a" })
            XCTAssertFalse(model.canNavigateBack)
            await current.close()
            let cache = ContinuingCache(directory: directory)
            let removed = await cache.loadLibrary("a", for: current.connection)
            XCTAssertNil(removed, condition)
        }
    }

    func testLibraryConfirmedEmptySelectionRestoresOfflineAndDoesNotOverrideHome() async throws {
        let directory = try await singleBrowseProfile(.home, restoring: .library)
        let warm = try reopenFeed(in: directory)
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "empty", empty: true) }
        warm.model.refresh()
        try await wait { warm.model.homeContentReady && warm.model.catalogComplete }
        warm.model.navigate(to: "library", libraryID: "b")
        try await wait { warm.model.homeContentReady && warm.model.selectedLibraryID == "b" }
        await warm.close()

        let current = try reopenFeed(in: directory)
        let model = current.model
        ServerFeedProtocol.handler = { _ in .init(status: 503, body: [:]) }
        model.refresh()
        try await wait { model.homeContentReady }
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.libraryDisplayID, "b")
        XCTAssertTrue(model.showsLibraryPreview && model.libraryGridItems.isEmpty)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.hasSearchableLibrary)
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "new") }
        model.navigate(to: "home")
        try await wait { model.homeContentReady }
        XCTAssertEqual(model.page, "home")
        XCTAssertFalse(model.showsLibraryPreview)
        XCTAssertEqual(model.selectedLibraryID, "a")
    }

    private func openCachedMovieForMutation(favorite: Bool = true) async throws -> (ServerFeedFixture, URL) {
        let (session, directory) = try await openCachedMutationFeed(favorite: favorite)
        let model = session.model
        model.navigate(to: "library", libraryID: "a")
        try await wait { model.homeContentReady && model.catalogComplete }
        model.showDetail(try XCTUnwrap(model.libraryGridItems.first { $0.id == "changed" }))
        try await wait { model.detail?.id == "changed" && !model.detailLoading }
        return (session, directory)
    }

    private static func resumeEpisode(_ number: Int, ticks: Int64, favorite: Bool = false) -> [String: Any] {
        var row = item("episode-\(number)", type: "Episode", ticks: ticks, favorite: favorite)
        row["SeriesId"] = "show"
        row["SeasonId"] = "season"
        row["ParentIndexNumber"] = 1
        row["IndexNumber"] = number
        return row
    }

    // Seed through the same client as a normal session. "sibling" shares the
    // target's library, while "other" is in another library on the account.
    private func openCachedMutationFeed(favorite: Bool = true, episodes: Bool = false) async throws -> (ServerFeedFixture, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatMutation-\(UUID().uuidString)")
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let connection = ServerFeedFixture.makeConnection(compatibility: false)
        var saved = SavedApplication()
        saved.connections = [connection]
        saved.selectedID = connection.id
        saved.applicationPreferences.startupPage = .lastBrowsed
        try ApplicationStorage(directory: directory).save(saved)
        let session = try reopenFeed(in: directory)
        let model = session.model
        ServerFeedProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let movie = Self.item("changed", ticks: 10, favorite: favorite)
            if path.hasSuffix("/Items/changed") { return .init(body: movie) }
            if episodes, path.hasSuffix("/Items/episode-21") { return .init(body: Self.resumeEpisode(21, ticks: 21)) }
            if episodes, path.hasSuffix("/Resume") {
                guard request.serverFeedQuery["ParentId"] == "b" else { return .init(body: Self.page([])) }
                // The home rail requests 20. Episode 21 only exists in the complete feed.
                let limit = request.serverFeedQuery["StartIndex"] == nil ? 20 : 21
                return .init(body: Self.page((1...limit).map { Self.resumeEpisode($0, ticks: Int64($0)) }, total: 21))
            }
            switch request.serverFeedQuery["ParentId"] {
            case "a":
                let include = favorite || request.serverFeedQuery["Filters"] != "IsFavorite"
                return .init(body: Self.page((include ? [movie] : []) + [Self.item("sibling", ticks: 20, favorite: true)]))
            case "b": return .init(body: Self.page([Self.item("other", ticks: 30, favorite: true)]))
            default: return .init(status: 404, body: [:])
            }
        }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        model.navigate(to: "library", libraryID: "b")
        try await wait { model.homeContentReady && model.catalogComplete }
        for page in [BrowseDestination.movies, .favorites, .continuing] {
            model.navigate(to: page.rawValue)
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            if episodes, page == .continuing {
                XCTAssertEqual(model.browseItems(for: page).map(\.id), (1...21).map { "episode-\($0)" })
                XCTAssertEqual(model.displayedContinuing.map(\.id), (1...20).map { "episode-\($0)" })
                continue
            }
            let expected = page == .favorites && !favorite ? ["sibling", "other"] : ["changed", "sibling", "other"]
            XCTAssertEqual(Set(model.browseItems(for: page).map(\.id)), Set(expected))
        }
        return (session, directory)
    }

    func testConfirmedFavoriteAndPlayedChangesPatchOnlyTheMovieAcrossOfflineRestart() async throws {
        for action in [MediaUserStateAction.favorite(false), .favorite(true), .played(true)] {
            let markPlayed = action == .played(true)
            let favorite = action != .favorite(false)
            let (session, directory) = try await openCachedMovieForMutation(favorite: action != .favorite(true))
            let model = session.model
            let all: Set<String> = ["changed", "sibling", "other"]
            let rest = all.subtracting(["changed"])
            let checking = ServerFeedFlag(false), requests = ServerFeedRequestLog()
            let discovery = DispatchGroup()
            let resource = markPlayed ? "/PlayedItems/changed" : "/FavoriteItems/changed"
            let method = action == .favorite(false) ? "DELETE" : "POST"
            ServerFeedProtocol.handler = { request in
                requests.append(request)
                let path = request.url!.path
                if path.hasSuffix(resource), request.httpMethod == method { return .init(body: [:]) }
                if path.hasSuffix("/Items/changed") {
                    // A favorite-only readback must not overwrite playback progress.
                    return .init(body: Self.item("changed", played: true, favorite: favorite))
                }
                if path.hasSuffix("/Views") { checking.value = true }
                return .init(status: 503, body: [:], gate: discovery)
            }
            func verifyCatalog(_ rows: [MediaItem], ids: Set<String>) throws {
                XCTAssertEqual(rows.count, ids.count)
                XCTAssertEqual(Set(rows.map(\.id)), ids)
                let movie = try XCTUnwrap(rows.first { $0.id == "changed" })
                XCTAssertEqual(movie.userData.isFavorite, favorite)
                XCTAssertEqual(movie.userData.played, markPlayed)
                XCTAssertEqual(movie.userData.playbackPositionTicks, markPlayed ? 0 : 10)
                XCTAssertEqual(rows.first { $0.id == "sibling" }?.userData.playbackPositionTicks, 20)
            }
            discovery.enter()
            do {
                defer { discovery.leave() }
                let movie = try XCTUnwrap(model.detail)
                if markPlayed { model.setPlayed(movie, played: true) }
                else { model.toggleFavorite(movie) }
                try await wait { !model.userStateBusy && checking.value }
                XCTAssertNil(model.userStateError)
                XCTAssertFalse(model.isToolbarRefreshing || model.userStateNeedsRefresh)
                model.navigateBack()
                XCTAssertEqual(model.page, "library")
                try verifyCatalog(model.libraryGridItems, ids: ["changed", "sibling"])
                if markPlayed { model.watchFilter = .unwatched } else { model.favoritesOnly = true }
                let filtered = action == .favorite(true) ? ["changed", "sibling"] : ["sibling"]
                XCTAssertEqual(Set(model.libraryGridItems.map(\.id)), Set(filtered))
                model.navigate(to: "favorites")
                XCTAssertEqual(Set(model.browseItems(for: .favorites).map(\.id)), favorite ? all : rest)
                if favorite { try verifyCatalog(model.browseItems(for: .favorites), ids: all) }
                XCTAssertTrue(model.serverBrowseLoading && !model.serverBrowseContentPending)
                model.navigateBack()
            }
            try await wait { model.homeContentReady }
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(requests.requests.filter { $0.httpMethod == method }.count, 1)
            await session.close()

            let reopened = try reopenFeed(in: directory)
            let offline = reopened.model
            ServerFeedProtocol.handler = { _ in .init(body: [:], failure: .notConnectedToInternet) }
            offline.refresh()
            try await wait { offline.homeContentReady }
            XCTAssertEqual(offline.page, "library")
            try verifyCatalog(offline.libraryGridItems, ids: ["changed", "sibling"])
            try verifyCatalog(try XCTUnwrap(offline.homeSnapshot).items, ids: ["changed", "sibling"])
            XCTAssertEqual(Set(offline.displayedContinuing.map(\.id)), markPlayed ? rest : all)
            for page in [BrowseDestination.movies, .favorites, .continuing] {
                offline.navigate(to: page.rawValue)
                try await wait { !offline.serverBrowseLoading }
                let rows = offline.browseItems(for: page)
                if (page == .favorites && !favorite) || (page == .continuing && markPlayed) {
                    XCTAssertEqual(Set(rows.map(\.id)), rest)
                } else {
                    try verifyCatalog(rows, ids: all)
                }
                XCTAssertFalse(offline.hasSearchableLibrary || offline.hasSearchableServerFeed)
            }
            offline.navigate(to: "library", libraryID: "b")
            try await wait { offline.homeContentReady }
            XCTAssertEqual(offline.libraryGridItems.map(\.id), ["other"])
            XCTAssertEqual(offline.libraryGridItems.first?.userData.playbackPositionTicks, 30)
            await reopened.close()
        }
    }

    func testWarmMoviesFavoriteChecksAccessOnceWithoutRescanningLibraries() async throws {
        let (session, _) = try await openCachedMovieForMutation()
        let model = session.model
        model.navigateBack()
        model.navigate(to: "movies")
        try await wait { model.catalogComplete && model.serverBrowseComplete && !model.serverBrowseLoading }
        let movie = try XCTUnwrap(model.browseItems(for: .movies).first { $0.id == "changed" })
        model.showDetail(movie)
        try await wait { !model.detailLoading }
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            let path = request.url!.path
            if path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            if path.hasSuffix("/FavoriteItems/changed"), request.httpMethod == "DELETE" { return .init(body: [:]) }
            if path.hasSuffix("/Items/changed") { return .init(body: Self.item("changed", ticks: 10)) }
            return .init(status: 503, body: [:])
        }
        model.toggleFavorite(movie)
        try await wait { !model.userStateBusy && model.homeContentReady && !model.serverBrowseLoading }
        model.navigateBack()
        let rows = model.browseItems(for: .movies)
        XCTAssertEqual(Set(rows.map(\.id)), ["changed", "sibling", "other"])
        XCTAssertEqual(rows.first { $0.id == movie.id }?.userData.isFavorite, false)
        XCTAssertEqual(log.requests.compactMap { $0.url?.lastPathComponent }, ["changed", "changed", "Views"])
        XCTAssertEqual(log.requests.compactMap(\.httpMethod), ["DELETE", "GET", "GET"])
    }

    func testLibraryRecentRetainsSiblingWhenFavoriteRefreshStallsAndFails() async throws {
        let (session, _) = try await openCachedMovieForMutation()
        let model = session.model
        model.navigateBack()
        model.navigate(to: "home")
        try await wait { model.homeContentReady && model.hasSearchableLibrary }
        model.openLibraryRecent()
        let movie = try XCTUnwrap(model.browseItems(for: .libraryRecent).first { $0.id == "changed" })
        XCTAssertTrue(movie.userData.isFavorite)
        model.showDetail(movie)
        try await wait { !model.detailLoading && model.detail?.id == movie.id }

        let checking = ServerFeedFlag(false), discovery = DispatchGroup()
        ServerFeedProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/FavoriteItems/changed"), request.httpMethod == "DELETE" { return .init(body: [:]) }
            if path.hasSuffix("/Items/changed") { return .init(body: Self.item("changed", ticks: 10)) }
            if path.hasSuffix("/Views") { checking.value = true }
            return .init(status: 503, body: [:], gate: discovery)
        }
        func verifyRecent() {
            XCTAssertEqual(model.page, BrowseDestination.libraryRecent.rawValue)
            XCTAssertEqual(model.selectedLibraryID, "a")
            let rows = model.browseItems(for: .libraryRecent)
            XCTAssertEqual(rows.map(\.id).sorted(), ["changed", "sibling"])
            XCTAssertEqual(rows.first { $0.id == "changed" }?.userData.isFavorite, false)
            XCTAssertEqual(rows.first { $0.id == "sibling" }?.userData.isFavorite, true)
            XCTAssertNil(model.errorMessage)
        }
        discovery.enter()
        do {
            defer { discovery.leave() }
            model.toggleFavorite(movie)
            try await wait { !model.userStateBusy && checking.value }
            XCTAssertNil(model.userStateError)
            model.navigateBack()
            verifyRecent()
        }
        try await wait { model.homeContentReady }
        verifyRecent()
    }

    func testFavoriteFromCompleteResumeBeyondHomeRailSurvivesOfflineRestart() async throws {
        let (session, directory) = try await openCachedMutationFeed(episodes: true)
        let model = session.model
        let episode = try XCTUnwrap(model.browseItems(for: .continuing).first { $0.id == "episode-21" })
        XCTAssertFalse(episode.userData.isFavorite)
        model.showDetail(episode)
        try await wait { !model.detailLoading && model.detail?.id == episode.id }
        let checking = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/FavoriteItems/episode-21"), request.httpMethod == "POST" { return .init(body: [:]) }
            if path.hasSuffix("/Items/episode-21") { return .init(body: Self.resumeEpisode(21, ticks: 21, favorite: true)) }
            if path.hasSuffix("/Views") { checking.value = true }
            return .init(status: 503, body: [:])
        }
        func verifyFavorites(_ current: ApplicationModel) throws {
            let rows = current.browseItems(for: .favorites)
            XCTAssertEqual(rows.map(\.id).sorted(), ["changed", "episode-21", "other", "sibling"])
            let added = try XCTUnwrap(rows.first { $0.id == episode.id })
            XCTAssertEqual(added.type, "Episode")
            XCTAssertEqual(added.seriesID, "show")
            XCTAssertTrue(added.userData.isFavorite)
            XCTAssertEqual(added.userData.playbackPositionTicks, 21)
        }
        model.toggleFavorite(episode)
        try await wait { checking.value && !model.userStateBusy && model.homeContentReady && !model.serverBrowseLoading }
        XCTAssertNil(model.userStateError)
        model.navigateBack()
        model.navigate(to: "favorites")
        try await wait { !model.serverBrowseLoading }
        try verifyFavorites(model)
        await session.close()

        let reopened = try reopenFeed(in: directory)
        let offline = reopened.model
        ServerFeedProtocol.handler = { _ in .init(status: 503, body: [:]) }
        offline.refresh()
        try await wait { offline.homeContentReady && !offline.serverBrowseLoading }
        XCTAssertEqual(offline.page, "favorites")
        try verifyFavorites(offline)
        XCTAssertFalse(offline.hasSearchableLibrary || offline.hasSearchableServerFeed)
    }

    func testOutOfOrderEpisodeReadbacksKeepLastStopFirstInBothResumeCaches() async throws {
        let (session, directory) = try await openCachedMutationFeed(episodes: true)
        let model = session.model
        let first = try XCTUnwrap(model.displayedContinuing.first { $0.id == "episode-1" })
        let second = try XCTUnwrap(model.displayedContinuing.first { $0.id == "episode-2" })
        let gateA = DispatchGroup(), gateB = DispatchGroup()
        let readingA = ServerFeedFlag(false), readingB = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Items/episode-1") {
                readingA.value = true
                return .init(body: Self.resumeEpisode(1, ticks: 110), gate: gateA)
            }
            if request.url!.path.hasSuffix("/Items/episode-2") {
                readingB.value = true
                return .init(body: Self.resumeEpisode(2, ticks: 220), gate: gateB)
            }
            return .init(status: 503, body: [:])
        }
        func stop(_ item: MediaItem) throws {
            let controller = NativePlaybackController(item: item, connection: session.connection,
                                                      client: try model.client(for: session.connection), save: { _, _ in true })
            model.player = controller
            controller.onPlaybackStopped?(item)
        }
        func verifyOrder(_ rows: [MediaItem], count: Int) {
            XCTAssertEqual(rows.count, count)
            XCTAssertEqual(rows.prefix(2).map(\.id), [second.id, first.id])
            XCTAssertEqual(rows.prefix(2).map(\.userData.playbackPositionTicks), [220, 110])
        }
        gateA.enter()
        do {
            defer { gateA.leave() }
            try stop(first)
            try await wait { readingA.value }
            gateB.enter()
            do {
                defer { gateB.leave() }
                try stop(second)
                model.player = nil
                try await wait { readingB.value }
            }
            try await wait("Second episode should update while the first read is still suspended") {
                model.displayedContinuing.first?.id == second.id &&
                    model.displayedContinuing.first?.userData.playbackPositionTicks == 220 &&
                    model.homeContentReady && !model.serverBrowseLoading
            }
        }
        try await wait("A late first stop must still update its own progress") {
            model.displayedContinuing.first { $0.id == first.id }?.userData.playbackPositionTicks == 110 &&
                model.homeContentReady && !model.serverBrowseLoading
        }
        verifyOrder(model.displayedContinuing, count: 20)
        verifyOrder(model.browseItems(for: .continuing), count: 21)
        await session.close()
        let cache = ContinuingCache(directory: directory)
        for scope in [ContinuingCache.Scope.home, .all] {
            let entry = await cache.load(scope, for: session.connection)
            verifyOrder(try XCTUnwrap(entry).items, count: scope == .home ? 20 : 21)
        }
    }

    func testRejectedAndUncertainWritesKeepPreviousGridWithoutReplayingTheWrite() async throws {
        for timeout in [false, true] {
            let (session, directory) = try await openCachedMovieForMutation()
            let model = session.model
            let log = ServerFeedRequestLog()
            ServerFeedProtocol.handler = { request in
                log.append(request)
                return timeout ? .init(body: [:], failure: .timedOut) : .init(status: 403, body: [:])
            }
            let movie = try XCTUnwrap(model.detail)
            model.setPlayed(movie, played: true)
            try await wait { !model.userStateBusy }
            XCTAssertNotNil(model.userStateError)
            XCTAssertEqual(model.userStateNeedsRefresh, timeout)
            XCTAssertEqual(model.detail?.userData.played, false)
            XCTAssertEqual(Set(model.libraryGridItems.map(\.id)), ["changed", "sibling"])
            if timeout {
                model.setPlayed(movie, played: true)
                model.requestPlayback(movie)
                XCTAssertFalse(model.launchingPlayback)
            }
            await session.close()

            let reopened = try reopenFeed(in: directory)
            let offline = reopened.model
            let gate = DispatchGroup(), reading = ServerFeedFlag(false)
            gate.enter()
            do {
                defer { gate.leave() }
                ServerFeedProtocol.handler = { request in
                    log.append(request)
                    if request.url!.path.hasSuffix(timeout ? "/Items/changed" : "/Views") { reading.value = true }
                    return .init(status: 503, body: [:], gate: gate)
                }
                offline.refresh()
                try await wait { reading.value && offline.showsLibraryPreview }
                XCTAssertEqual(Set(offline.libraryGridItems.map(\.id)), ["changed", "sibling"])
                let previous = try XCTUnwrap(offline.libraryGridItems.first { $0.id == "changed" })
                XCTAssertFalse(previous.userData.played)
                XCTAssertEqual(previous.userData.playbackPositionTicks, 10)
                XCTAssertFalse(offline.hasSearchableLibrary || offline.hasSearchableServerFeed)
            }
            try await wait { offline.homeContentReady }
            XCTAssertEqual(offline.userStateNeedsRefresh, timeout)
            XCTAssertEqual(Set(offline.libraryGridItems.map(\.id)), ["changed", "sibling"])
            if timeout {
                // A later read confirms the original write. The catalog itself
                // is still offline and cannot supply the updated progress.
                ServerFeedProtocol.handler = { request in
                    log.append(request)
                    if request.httpMethod == "GET", request.url!.path.hasSuffix("/Items/changed") {
                        return .init(body: Self.item("changed", played: true, favorite: true))
                    }
                    return .init(status: 503, body: [:])
                }
                offline.refresh()
                try await wait { offline.homeContentReady && !offline.userStateNeedsRefresh }
                XCTAssertTrue(try XCTUnwrap(offline.libraryGridItems.first { $0.id == "changed" }).userData.played)
                XCTAssertEqual(offline.libraryGridItems.first { $0.id == "sibling" }?.userData.playbackPositionTicks, 20)
                XCTAssertFalse(offline.hasSearchableLibrary || offline.hasSearchableServerFeed)
            }
            XCTAssertEqual(log.requests.filter { $0.httpMethod == "POST" }.count, 1)
            await reopened.close()
        }
    }

    func testLibraryLateCatalogCannotRestoreStaleProgressAfterPlayback() async throws {
        let directory = try await singleBrowseProfile(.home, restoring: .library)
        let current = try reopenFeed(in: directory)
        let model = current.model
        let gate = DispatchGroup(), requested = ServerFeedFlag(false)
        let previous: [MediaItem]
        gate.enter()
        do {
            defer { gate.leave() }
            ServerFeedProtocol.handler = { request in
                var reply = Self.browseReply(request, version: "in-flight")
                if request.serverFeedQuery["ParentId"] == "a" {
                    requested.value = true
                    reply.gate = gate
                }
                return reply
            }
            model.refresh()
            try await wait { requested.value && model.showsLibraryPreview }
            previous = model.libraryGridItems
            let movie = try XCTUnwrap(model.libraryGridItems.first { $0.id == "old-film-a" })
            model.player = NativePlaybackController(item: movie, connection: current.connection,
                                                   client: try model.client(for: current.connection), save: { _, _ in true })
            XCTAssertEqual(model.libraryGridItems, previous)
            model.player = nil
            XCTAssertEqual(model.libraryGridItems, previous, "No confirmed playback readback has replaced the cached rows")
        }
        try await wait { model.homeContentReady }
        XCTAssertEqual(model.libraryGridItems, previous)
        XCTAssertFalse(model.libraryGridItems.contains { $0.id == "in-flight-film-a" })
        let cache = ContinuingCache(directory: directory)
        await model.continuingCache?.flush()
        let persisted = await cache.loadLibrary("a", for: current.connection)
        XCTAssertEqual(try XCTUnwrap(persisted).items.sorted { $0.id < $1.id }, previous.sorted { $0.id < $1.id })
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "latest") }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        XCTAssertTrue(model.libraryGridItems.contains { $0.id == "latest-film-a" })
    }

    func testLibraryMissingCatalogRetiresOnlyThatPreview() async throws {
        let directory = try await singleBrowseProfile(.home, restoring: .library)
        let current = try reopenFeed(in: directory)
        let model = current.model
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "old") }
        model.refresh()
        try await wait { model.homeContentReady && model.catalogComplete }
        model.navigate(to: "library", libraryID: "b")
        try await wait { model.homeContentReady && model.selectedLibraryID == "b" }
        ServerFeedProtocol.handler = { request in
            if request.serverFeedQuery["ParentId"] == "a" { return .init(status: 404, body: [:]) }
            return Self.browseReply(request, version: "new")
        }
        model.navigate(to: "library", libraryID: "a")
        XCTAssertTrue(model.showsLibraryPreview)
        try await wait { model.homeContentReady && model.catalogFailed }
        XCTAssertFalse(model.showsLibraryPreview)
        XCTAssertTrue(model.libraryGridItems.isEmpty)
        XCTAssertNotNil(model.errorMessage)
        await current.close()
        let cache = ContinuingCache(directory: directory)
        let removed = await cache.loadLibrary("a", for: current.connection)
        let other = await cache.loadLibrary("b", for: current.connection)
        XCTAssertNil(removed)
        XCTAssertEqual(other?.items.count, 3)
    }

    func testColdExplicitRefreshRestoresMoviesOffline() async throws {
        let directory = try await singleBrowseProfile(.catalog, restoring: .movies)
        let current = try reopenFeed(in: directory)
        let model = current.model
        ServerFeedProtocol.handler = { _ in .init(status: 503, body: [:]) }
        model.refreshFromToolbar()
        XCTAssertTrue(model.isToolbarRefreshing && model.serverBrowseContentPending)
        try await wait { !model.isToolbarRefreshing && !model.serverBrowseLoading && model.homeContentReady }
        XCTAssertTrue(model.serverBrowseComplete && !model.serverBrowseContentPending)
        XCTAssertEqual(model.serverBrowseError?.isEmpty, false)
        XCTAssertEqual(Set(model.browseItems(for: .movies).map(\.id)), Set(["old-film-a", "old-film-b"]))
        await current.close()
    }

    func testRestartWithOnlyCatalogKeepsHomeErrorsOffMoviesAndRetriesHomeOnReturn() async throws {
        for restoreMovies in [false, true] {
            let directory = try await singleBrowseProfile(.catalog, restoring: restoreMovies ? .movies : .home)
            let current = try reopenFeed(in: directory)
            let model = current.model
            let online = ServerFeedFlag(false), log = ServerFeedRequestLog()
            ServerFeedProtocol.handler = { request in
                log.append(request)
                if !online.value { return .init(status: 503, body: [:]) }
                return Self.browseReply(request, version: "new")
            }
            if !restoreMovies {
                model.refresh()
                try await wait { model.homeContentReady && model.catalogFailed }
                XCTAssertNotNil(model.errorMessage, "Home has no cached content to fall back to")
                model.navigate(to: "movies")
            }
            XCTAssertEqual(model.page, "movies")
            // A brief global error before the list finishes decoding is visible too.
            let errors = model.$errorMessage.merge(with: model.$serverBrowseError).sink { XCTAssertNil($0) }
            if restoreMovies { model.refresh() }
            try await wait { model.homeContentReady && !model.serverBrowseLoading && model.serverBrowseComplete }
            errors.cancel()
            XCTAssertEqual(log.requests.map { $0.url!.lastPathComponent }, ["Views", "Views"])
            XCTAssertTrue(model.catalogFailed && !model.serverBrowseContentPending)
            XCTAssertEqual(Set(model.browseItems(for: .movies).map(\.id)), Set(["old-film-a", "old-film-b"]))
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.serverBrowseError)

            online.value = true
            model.navigate(to: "home")
            try await wait { model.homeContentReady && model.catalogComplete }
            XCTAssertEqual(log.requests.filter { $0.url!.lastPathComponent == "Views" }.count, 3)
            XCTAssertTrue(model.items.contains { $0.id == "new-film-a" })
            XCTAssertNil(model.errorMessage)
            await current.close()
        }
    }

    func testEmptyFavoritesGrantRetiresUnopenedCatalogEvenWhenPickerWasAlreadyEmpty() async throws {
        let directory = try await singleBrowseProfile(.catalog)
        let current = try reopenFeed(in: directory)
        let model = current.model
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            return .init(body: Self.page([]))
        }
        XCTAssertTrue(model.libraries.isEmpty)
        // Only the aggregate discovers access. Home never starts or mutates the picker.
        model.navigate(to: "favorites")
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertEqual(log.requests.map { $0.url!.lastPathComponent }, ["Views"])
        XCTAssertTrue(model.libraries.isEmpty && model.serverBrowseLibraryIDs.isEmpty)
        XCTAssertNil(model.serverBrowseError)
        await current.close()
        let unopened = await ContinuingCache(directory: directory).loadBrowse(.catalog, for: current.connection)
        XCTAssertNil(unopened)
    }

    func testFirstFavoritesUsesSmallLocalSnapshotSynchronouslyAndRechecksScope() async throws {
        for shrink in [false, true] {
            let directory = try await singleBrowseProfile(.favorites)
            let current = try reopenFeed(in: directory)
            let model = current.model
            let views = ServerFeedRequestLog(), queries = ServerFeedRequestLog(), gate = DispatchGroup()
            ServerFeedProtocol.handler = { request in
                if request.url!.lastPathComponent == "Views" {
                    views.append(request)
                    if views.requests.count > 1 {
                        if shrink { return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]], gate: gate) }
                        return .init(body: ServerFeedFixture.views, gate: gate)
                    }
                }
                if request.serverFeedQuery["Filters"] == "IsFavorite" { queries.append(request) }
                return Self.browseReply(request, version: "new")
            }
            model.refresh()
            try await wait { model.preparedFavorites != nil }
            XCTAssertEqual(model.page, "home")
            XCTAssertFalse(model.serverBrowseComplete)
            XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty)
            XCTAssertEqual(views.requests.count, 1)
            XCTAssertTrue(queries.requests.isEmpty)
            gate.enter()
            do {
                defer { gate.leave() }
                model.navigate(to: "favorites")
                // No yield between navigation and the first frame's state.
                XCTAssertNil(model.preparedFavorites)
                XCTAssertTrue(model.serverBrowseComplete && model.serverBrowseLoading)
                XCTAssertFalse(model.serverBrowseContentPending)
                XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), ["old-favorite-a", "old-favorite-b"])
                try await wait { views.requests.count == 2 }
                XCTAssertTrue(queries.requests.isEmpty)
            }
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertEqual(views.requests.count, 2)
            XCTAssertEqual(queries.requests.compactMap { $0.serverFeedQuery["ParentId"] }, shrink ? ["a"] : ["a", "b"])
            let expected = shrink ? ["new-favorite-a"] : ["new-favorite-a", "new-favorite-b"]
            XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), expected)
            model.navigate(to: "home")
            model.navigate(to: "favorites")
            XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), expected)
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), expected)
            await current.close()
        }
    }

    func testLateFavoritesPreviewKeepsDataWithoutMountingAGridDuringSearchReturn() async throws {
        let directory = try await singleBrowseProfile(.favorites)
        let model = try reopenFeed(in: directory).model
        let cache = try XCTUnwrap(model.continuingCache)
        let views = ServerFeedRequestLog(), gate = DispatchGroup()
        ServerFeedProtocol.handler = { request in
            if request.url?.lastPathComponent == "Views" {
                views.append(request)
                return .init(body: ServerFeedFixture.views, gate: gate)
            }
            return Self.browseReply(request, version: "new")
        }
        gate.enter()
        do {
            defer { gate.leave() }
            model.refresh()
            try await wait { !views.requests.isEmpty }
            cache.queue.suspend()
        }
        do {
            defer { cache.queue.resume() }
            try await wait { model.triedFavoritesPreview }
            XCTAssertNil(model.preparedFavorites)
            XCTAssertTrue(SeatNavigation().requestSearch(model: model))
            XCTAssertEqual(model.page, "searchLibrary")
            model.cancelSearch()
            XCTAssertEqual(model.page, "home")
        }
        try await wait { model.preparedFavorites != nil }
        let preview = try XCTUnwrap(model.preparedFavorites)
        XCTAssertTrue((1...8).contains(preview.items.count))
        XCTAssertNil(model.retainedFavorites)
        model.navigate(to: "favorites")
        XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), preview.items.map(\.id))
        XCTAssertTrue(model.serverBrowseLoading)
    }

    func testFirstFavoritesDuringHomePreviewRejectsStaleGrantAndChecksViewsOnce() async throws {
        for revokeDuringRead in [false, true] {
            let directory = try await singleBrowseProfile(.favorites)
            let current = try reopenFeed(in: directory)
            let model = current.model
            let cache = try XCTUnwrap(model.continuingCache)
            let views = ServerFeedRequestLog(), queries = ServerFeedRequestLog()
            let homeGate = DispatchGroup(), favoritesGate = DispatchGroup()
            let homeTaskFinished = ServerFeedFlag(false)
            ServerFeedProtocol.handler = { request in
                if request.url?.lastPathComponent == "Views" {
                    views.append(request)
                    if views.requests.count == 1 {
                        return .init(body: ServerFeedFixture.views, gate: homeGate)
                    }
                    return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]], gate: favoritesGate)
                }
                if request.serverFeedQuery["Filters"] == "IsFavorite" { queries.append(request) }
                return Self.browseReply(request, version: "new")
            }

            // Home must finish its required disk restores before we hold the metadata queue.
            homeGate.enter()
            do {
                defer { homeGate.leave() }
                ServerFeedPlaybackLifetime.$current.withValue(ServerFeedPlaybackLifetime(homeTaskFinished)) {
                    model.refresh()
                }
                try await wait("Home reached its first Views request") { views.requests.count == 1 }
                cache.queue.suspend()
            }
            favoritesGate.enter()
            do {
                defer { favoritesGate.leave() }
                do {
                    defer { cache.queue.resume() }
                    // homeContentReady alone can precede the await of the last Resume result.
                    try await wait("The speculative read has started") { model.triedFavoritesPreview }
                    XCTAssertTrue(model.homeContentReady && model.catalogComplete)
                    XCTAssertFalse(homeTaskFinished.value)
                    XCTAssertNil(model.preparedFavorites)
                    model.navigate(to: "favorites")
                    XCTAssertTrue(model.serverBrowseLoading && !model.serverBrowseComplete)
                    XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty)
                    if revokeDuringRead {
                        // Another discovery narrows the grant before either disk reply can publish.
                        model.libraries = model.libraries.filter { $0.id == "a" }
                    }
                }

                try await wait("The old Home task has exited and Favorites is verifying access") {
                    homeTaskFinished.value && views.requests.count >= 2
                }
                XCTAssertEqual(views.requests.count, 2)
                XCTAssertTrue(queries.requests.isEmpty)
                XCTAssertNil(model.preparedFavorites, "A retired Home callback cannot stage its result again")
                XCTAssertTrue(model.serverBrowseLoading)
                if revokeDuringRead {
                    XCTAssertFalse(model.serverBrowseComplete || model.hasSearchableServerFeed)
                    XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty)
                } else {
                    XCTAssertTrue(model.serverBrowseComplete)
                    XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), ["old-favorite-a", "old-favorite-b"])
                }
            }
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertNil(model.serverBrowseError)
            XCTAssertNil(model.preparedFavorites)
            XCTAssertEqual(views.requests.count, 2, "One Home check and one Favorites check")
            XCTAssertEqual(queries.requests.map { $0.serverFeedQuery["ParentId"] ?? "" }, ["a"])
            XCTAssertEqual(model.serverBrowseLibraryIDs, ["a"])
            XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), ["new-favorite-a"])
            let saved = await cache.loadBrowse(.favorites, for: current.connection)
            XCTAssertEqual(saved?.libraryIDs, ["a"])
            XCTAssertEqual(saved?.items.map(\.id), ["new-favorite-a"])
            await current.close()
        }
    }

    func testPreparedEmptyFavoritesIsCompleteButDoesNotHideManualRefreshFailure() async throws {
        let directory = try await singleBrowseProfile(.favorites)
        let current = try reopenFeed(in: directory)
        let cache = ContinuingCache(directory: directory)
        cache.saveBrowse(.init(libraryIDs: ["a", "b"], items: []), scope: .favorites, for: current.connection)
        await cache.flush()
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "new") }
        let model = current.model
        model.refresh()
        try await wait { model.preparedFavorites != nil }
        let requests = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            requests.append(request)
            return .init(status: 503, body: [:])
        }
        model.navigate(to: "favorites")
        XCTAssertTrue(model.serverBrowseComplete && model.serverBrowseLoading)
        XCTAssertFalse(model.serverBrowseContentPending)
        XCTAssertTrue(model.browseItems(for: .favorites).isEmpty)
        try await wait { !model.serverBrowseLoading }
        XCTAssertTrue(model.serverBrowseComplete)
        XCTAssertNil(model.serverBrowseError)
        model.refreshServerBrowse()
        try await wait { !model.serverBrowseLoading }
        XCTAssertNotNil(model.serverBrowseError)
        XCTAssertFalse(model.serverBrowseComplete)
        XCTAssertEqual(requests.requests.compactMap { $0.url?.lastPathComponent }, ["Views", "Views"])
        await current.close()
    }

    func testUnfavoritingBeforeFirstFavoritesVisitRetiresThePreparedEntry() async throws {
        let (first, directory) = try await openCachedMutationFeed()
        let read = try XCTUnwrap(ServerFeedProtocol.handler)
        await first.close()
        let storage = try ApplicationStorage(directory: directory)
        var saved = try storage.load()
        saved.browsingLocations = [.init(connection: first.connection, page: "home", libraryID: "a")]
        try storage.save(saved)
        let current = try reopenFeed(in: directory)
        let model = current.model
        ServerFeedProtocol.handler = read
        model.refresh()
        try await wait { model.preparedFavorites != nil }
        XCTAssertTrue(model.preparedFavorites?.items.contains { $0.id == "changed" } == true)
        model.showDetail(try XCTUnwrap(model.items.first { $0.id == "changed" }))
        try await wait { model.detail?.id == "changed" && !model.detailLoading }
        let gate = DispatchGroup(), checking = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/FavoriteItems/changed"), request.httpMethod == "DELETE" { return .init(body: [:]) }
            if path.hasSuffix("/Items/changed") { return .init(body: Self.item("changed", ticks: 10, favorite: false)) }
            if path.hasSuffix("/Views") { checking.value = true }
            return .init(status: 503, body: [:], gate: gate)
        }
        gate.enter()
        do {
            defer { gate.leave() }
            model.toggleFavorite(try XCTUnwrap(model.detail))
            try await wait { !model.userStateBusy && checking.value }
            XCTAssertNil(model.userStateError)
            XCTAssertNil(model.preparedFavorites)
            model.navigateBack()
            model.navigate(to: "favorites")
            XCTAssertFalse(model.browseItems(for: .favorites).contains { $0.id == "changed" })
            try await wait { model.serverBrowseComplete && model.serverBrowseLoading }
            XCTAssertEqual(Set(model.browseItems(for: .favorites).map(\.id)), ["sibling", "other"])
        }
        try await wait { !model.serverBrowseLoading }
        XCTAssertEqual(Set(model.browseItems(for: .favorites).map(\.id)), ["sibling", "other"])
        await current.close()
    }

    func testBoundedFavoritesReadDoesNotDiscardAnOversizedRecord() async throws {
        let directory = try await singleBrowseProfile(.favorites)
        let current = try reopenFeed(in: directory)
        let cache = ContinuingCache(directory: directory)
        let skipped = await cache.loadBrowse(.favorites, for: current.connection, maximumBytes: 1)
        XCTAssertNil(skipped)
        let normal = await cache.loadBrowse(.favorites, for: current.connection)
        XCTAssertEqual(normal?.items.map(\.id), ["old-favorite-a", "old-favorite-b"])
        await current.close()
    }

    func testConcurrentHomeAndUncachedFavoritesSaveNewGrantRegardlessOfDiscoveryOrder() async throws {
        for homeFirst in [true, false] {
            let directory = try await singleBrowseProfile(.home)
            let current = try reopenFeed(in: directory)
            let model = current.model
            let views = ServerFeedRequestLog(), first = DispatchGroup(), last = DispatchGroup()
            ServerFeedProtocol.handler = { request in
                if request.url!.lastPathComponent == "Views" {
                    views.append(request)
                    let home = views.requests.count == 1
                    return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]], gate: home == homeFirst ? first : last)
                }
                XCTAssertNotEqual(request.serverFeedQuery["ParentId"], "b")
                return Self.browseReply(request, version: "new")
            }
            last.enter()
            do {
                defer { last.leave() }
                first.enter()
                do {
                    defer { first.leave() }
                    model.refresh()
                    try await wait { views.requests.count == 1 }
                    XCTAssertEqual(model.homeSnapshot?.libraryIDs, ["a", "b"])
                    model.navigate(to: "favorites")
                    try await wait { views.requests.count == 2 }
                    XCTAssertTrue(model.serverBrowseLoading && !model.serverBrowseComplete)
                }
                try await wait("The first discovery and its scan finish before releasing the other") {
                    homeFirst ? model.homeContentReady : !model.serverBrowseLoading
                }
                XCTAssertEqual(model.serverBrowseLoading, homeFirst)
                XCTAssertEqual(model.libraries.map(\.id), ["a"])
            }
            try await wait { model.homeContentReady && !model.serverBrowseLoading }
            XCTAssertTrue(model.catalogComplete && model.serverBrowseComplete)
            XCTAssertEqual(model.browseItems(for: .favorites).map(\.id), ["new-favorite-a"])
            XCTAssertNil(model.serverBrowseError)
            await current.close()
            let saved = await ContinuingCache(directory: directory).loadBrowse(.favorites, for: current.connection)
            XCTAssertEqual(saved?.libraryIDs, ["a"])
            XCTAssertEqual(saved?.items.map(\.id), ["new-favorite-a"])
        }
    }

    func testExplicitMoviesRefreshAfterPartial503RestoresCompleteCatalogAndReportsFailure() async throws {
        let directory = try await singleBrowseProfile(.catalog, restoring: .movies)
        let current = try reopenFeed(in: directory)
        let model = current.model
        ServerFeedProtocol.handler = { Self.browseReply($0, version: "old") }
        model.refresh()
        try await wait { model.homeContentReady && !model.serverBrowseLoading && model.serverBrowseComplete }
        let original = model.serverBrowseCatalogItems.map(\.id)
        XCTAssertEqual(Set(model.browseItems(for: .movies).map(\.id)), Set(["old-film-a", "old-film-b"]))
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.lastPathComponent == "Items", request.serverFeedQuery["ParentId"] == "b" {
                return .init(status: 503, body: [:])
            }
            return Self.browseReply(request, version: "partial")
        }
        model.refreshFromToolbar()
        XCTAssertTrue(model.isToolbarRefreshing && model.serverBrowseContentPending && model.serverBrowseCatalogItems.isEmpty)
        try await wait { !model.isToolbarRefreshing && !model.serverBrowseLoading && model.homeContentReady }
        XCTAssertTrue(log.requests.contains { $0.url!.lastPathComponent == "Items" && $0.serverFeedQuery["ParentId"] == "b" })
        XCTAssertTrue(model.serverBrowseComplete && !model.serverBrowseContentPending)
        XCTAssertEqual(model.serverBrowseError?.isEmpty, false)
        XCTAssertEqual(model.serverBrowseCatalogItems.map(\.id), original)
        await current.close()
        let saved = await ContinuingCache(directory: directory).loadBrowse(.catalog, for: current.connection)
        XCTAssertEqual(saved?.libraryIDs, ["a", "b"])
        XCTAssertEqual(saved?.items.map(\.id), original)
    }

    func testUnchangedCatalogReusesSeasonGridAndDiskRecordButStillChecksTheServer() async throws {
        let directory = try await singleBrowseProfile(.catalog, restoring: .series)
        let current = try reopenFeed(in: directory)
        let model = current.model
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            return Self.browseReply(request, version: "old")
        }
        model.refresh()
        try await wait { model.homeContentReady && model.serverBrowseComplete && !model.serverBrowseLoading }
        await model.continuingCache?.flush()
        let file = directory.appendingPathComponent("ContinuingCache")
            .appendingPathComponent(ContinuingCache.browseFilename(.catalog, current.connection.id))
        let stamp = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        let gridID = try XCTUnwrap(model.seriesPosterGrid?.id)
        let before = log.requests.count
        for destination in ["movies", "recent", "series"] {
            model.navigate(to: destination)
            XCTAssertTrue(model.serverBrowseComplete && model.serverBrowseLoading)
            try await wait { !model.serverBrowseLoading }
            XCTAssertNil(model.serverBrowseError)
        }
        XCTAssertEqual(log.requests.dropFirst(before).filter { $0.url!.lastPathComponent == "Views" }.count, 3)
        XCTAssertEqual(model.seriesPosterGrid?.id, gridID)
        await model.continuingCache?.flush()
        XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, stamp)

        // An unchanged ID list can still carry new dates, names or user state.
        ServerFeedProtocol.handler = { request in
            var reply = Self.browseReply(request, version: "old")
            if request.url!.lastPathComponent == "Items", request.serverFeedQuery["ParentId"] == "a",
               var items = reply.body["Items"] as? [[String: Any]] {
                items[0]["Name"] = "Updated film"
                reply = .init(body: Self.page(items))
            }
            return reply
        }
        model.navigate(to: "movies")
        try await wait { !model.serverBrowseLoading }
        XCTAssertEqual(model.browseItems(for: .movies).first { $0.id == "old-film-a" }?.name, "Updated film")
        await current.close()
        let saved = await ContinuingCache(directory: directory).loadBrowse(.catalog, for: current.connection)
        XCTAssertEqual(saved?.items.first { $0.id == "old-film-a" }?.name, "Updated film")
    }

    func testRestartReusesRecentCatalogForSeriesAndReplacesEachFeedOnlyAfterLastLibrary() async throws {
        for destination in [BrowseDestination.series, .favorites, .recent] {
            let directory = try await primeBrowseProfile()
            let restarted = try reopenFeed(in: directory)
            let model = restarted.model
            let views = DispatchGroup(), last = DispatchGroup(), log = ServerFeedRequestLog()
            ServerFeedProtocol.handler = { request in
                log.append(request)
                var reply = Self.browseReply(request, version: "new")
                if request.url!.path.hasSuffix("/Views") { reply.gate = views }
                if request.url!.path.hasSuffix("/Items"), request.serverFeedQuery["ParentId"] == "b" { reply.gate = last }
                return reply
            }
            func assertComplete(_ version: String) throws {
                XCTAssertTrue(model.serverBrowseComplete && !model.serverBrowseContentPending)
                XCTAssertNil(model.serverBrowseError)
                XCTAssertEqual(model.serverBrowseLibraryIDs, ["a", "b"])
                let ids = model.browseItems(for: destination).map(\.id)
                if destination == .favorites {
                    XCTAssertEqual(ids, ["\(version)-favorite-a", "\(version)-favorite-b"])
                } else if destination == .recent {
                    XCTAssertEqual(ids, ["\(version)-film-b", "\(version)-film-a"])
                    XCTAssertEqual(model.serverBrowseMissingDateCount, 6)
                } else {
                    let grid = try XCTUnwrap(model.seriesPosterGrid)
                    XCTAssertEqual(ids.count, 6)
                    XCTAssertEqual(grid.seasonsByPosterID["\(version)-single-1"]?.choices.map(\.id),
                                   ["\(version)-single-1", "\(version)-single-2"])
                    XCTAssertEqual(Set(grid.posters.map(\.id)), Set(["single-1", "shared-1", "shared-2", "split-1", "split-2"]
                        .map { "\(version)-\($0)" }), "Split libraries and even a duplicate of another type prevent merging")
                }
            }
            last.enter()
            do {
                defer { last.leave() }
                views.enter()
                do {
                    defer { views.leave() }
                    XCTAssertEqual(model.page, "recent")
                    model.refresh()
                    if destination != .recent { model.navigate(to: destination.rawValue) }
                    try await wait("Restore without any server response") { !log.requests.isEmpty && model.serverBrowseComplete }
                    try assertComplete("old")
                    XCTAssertTrue(model.serverBrowseLoading && !model.isToolbarRefreshing)
                    XCTAssertTrue(model.libraries.isEmpty && model.items.isEmpty)
                    XCTAssertFalse(model.hasSearchableLibrary || model.hasSearchableServerFeed)
                    XCTAssertFalse(SeatNavigation().requestSearch(model: model))
                    XCTAssertTrue(log.requests.allSatisfy { $0.url!.path.hasSuffix("/Views") })
                }
                try await wait("The first library is complete but the second has not replied") {
                    log.requests.contains { $0.url!.path.hasSuffix("/Items") && $0.serverFeedQuery["ParentId"] == "b" }
                }
                XCTAssertTrue(model.serverBrowseLoading)
                try assertComplete("old")
            }
            try await wait { model.homeContentReady && !model.serverBrowseLoading }
            try assertComplete("new")
            XCTAssertTrue(model.hasSearchableServerFeed)
            let finalIDs = model.serverBrowseCatalogItems.map(\.id)
            await restarted.close()
            let scope: ContinuingCache.BrowseScope = destination == .favorites ? .favorites : .catalog
            let entry = await ContinuingCache(directory: directory).loadBrowse(scope, for: restarted.connection)
            XCTAssertEqual(entry?.items.map(\.id), finalIDs)
        }
    }

    func testRestartKeepsConfirmedEmptyAndFullBrowseSnapshotsAfterPartial503AndOfflineDiscovery() async throws {
        for empty in [false, true] {
            let directory = try await primeBrowseProfile(empty: empty)
            for offline in [false, true] {
                let restarted = try reopenFeed(in: directory)
                let model = restarted.model
                let log = ServerFeedRequestLog()
                ServerFeedProtocol.handler = { request in
                    log.append(request)
                    if offline { return .init(body: [:], failure: .notConnectedToInternet) }
                    if request.url!.path.hasSuffix("/Items"), request.serverFeedQuery["ParentId"] == "b" {
                        return .init(status: 503, body: [:])
                    }
                    return Self.browseReply(request, version: "partial")
                }
                model.refresh()
                let routes: [BrowseDestination] = offline ? [.favorites, .recent] : [.recent, .favorites]
                for destination in routes {
                    if model.page != destination.rawValue { model.navigate(to: destination.rawValue) }
                    try await wait("Both cached empty and nonempty \(destination) must remain complete") {
                        model.homeContentReady && model.serverBrowseComplete && !model.serverBrowseLoading
                    }
                    let ids = destination == .favorites ? ["old-favorite-a", "old-favorite-b"] : ["old-film-b", "old-film-a"]
                    XCTAssertEqual(model.page, destination.rawValue)
                    XCTAssertEqual(model.browseItems(for: destination).map(\.id), empty ? [] : ids)
                    XCTAssertFalse(model.serverBrowseContentPending)
                    XCTAssertNil(model.serverBrowseError)
                    XCTAssertNil(model.errorMessage)
                }
                if offline {
                    XCTAssertFalse(model.hasSearchableLibrary || model.hasSearchableServerFeed)
                    XCTAssertTrue(log.requests.allSatisfy { $0.url!.path.hasSuffix("/Views") })
                } else {
                    XCTAssertEqual(log.requests.filter { $0.url!.path.hasSuffix("/Items") && $0.serverFeedQuery["ParentId"] == "b" }.count, 2)
                }
                await restarted.close()
            }
        }
    }

    func testRestartRetiresActiveAndUnopenedBrowseSnapshotsOnNarrowerViewsOrDenial() async throws {
        for denied in [false, true] {
            let directory = try await primeBrowseProfile()
            let restarted = try reopenFeed(in: directory)
            let model = restarted.model
            let views = DispatchGroup()
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Views") {
                    if denied { return .init(status: 403, body: [:], gate: views) }
                    return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]], gate: views)
                }
                XCTAssertEqual(request.serverFeedQuery["ParentId"], "a")
                return Self.browseReply(request, version: "new")
            }
            views.enter()
            do {
                defer { views.leave() }
                model.refresh()
                try await wait { model.serverBrowseComplete }
                XCTAssertEqual(model.browseItems(for: .recent).map(\.id), ["old-film-b", "old-film-a"])
            }
            try await wait { model.homeContentReady && !model.serverBrowseLoading }
            XCTAssertEqual(model.browseItems(for: .recent).map(\.id), denied ? [] : ["new-film-a"])
            XCTAssertFalse(model.serverBrowseLibraryIDs.contains("b"))
            await restarted.close()
            let persisted = ContinuingCache(directory: directory)
            for scope in ContinuingCache.BrowseScope.allCases {
                let entry = await persisted.loadBrowse(scope, for: restarted.connection)
                if denied || scope == .favorites { XCTAssertNil(entry, "Remove even unopened snapshots in a revoked scope") }
                else { XCTAssertEqual(entry?.libraryIDs, ["a"]) }
            }
        }
    }

    private static func restartReply(_ request: URLRequest, version: String, empty: Bool = false) -> ServerFeedProtocol.Reply {
        if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
        let library = request.serverFeedQuery["ParentId"] ?? "missing"
        let source = request.url!.path.hasSuffix("/Resume")
            ? (request.serverFeedQuery["StartIndex"] == nil ? "rail" : "full") : "catalog"
        let id = "\(version)-\(source)-\(library)"
        return .init(body: page(empty ? [] : [item(id, ticks: 10)]))
    }

    // Prime both surfaces through a real model and close it. The next model gets a
    // new store, cache, URLSession and client, and only the directory is shared.
    private func primeContinuingProfile(kind: ServerKind = .emby, compatibility: Bool = false, lastPage: Bool = true,
                                        homeLibrary: String = "a", empty: Bool = false) async throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatResume-\(UUID().uuidString)")
        let storage = try ApplicationStorage(directory: directory)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let connection = ServerFeedFixture.makeConnection(kind: kind, compatibility: compatibility)
        var saved = SavedApplication()
        saved.connections = [connection]
        saved.selectedID = connection.id
        if lastPage { saved.applicationPreferences.startupPage = .lastBrowsed }
        try storage.save(saved)
        let first = try reopenFeed(in: directory)
        ServerFeedProtocol.handler = { Self.restartReply($0, version: "old", empty: empty) }
        first.model.refresh()
        try await wait { first.model.homeContentReady && first.model.catalogComplete }
        if first.model.selectedLibraryID != homeLibrary {
            first.model.changeLibrary(homeLibrary)
            try await wait { first.model.homeContentReady && first.model.catalogComplete }
        }
        first.model.navigate(to: "continuing")
        try await wait { first.model.serverBrowseComplete && !first.model.serverBrowseLoading }
        XCTAssertEqual(first.model.serverContinuingItems.count, empty ? 0 : 2)
        XCTAssertEqual(first.model.displayedContinuing.count, empty ? 0 : (connection.usesCatalogResume ? 1 : 2))
        await first.close()
        return directory
    }

    func testNASCatalogResumeKeepsHomeAndAllLibraryScopesAcrossRestart() async throws {
        for kind in [ServerKind.fnos, .zspace, .ugreen] {
            let directory = try await primeContinuingProfile(kind: kind, homeLibrary: "b")
            let restarted = try reopenFeed(in: directory)
            let model = restarted.model
            let gate = DispatchGroup()
            let log = ServerFeedRequestLog()
            ServerFeedProtocol.handler = { request in
                log.append(request)
                if request.url!.path.hasSuffix("/Views") {
                    return .init(body: ["Items": [["Id": "a", "Name": "Only remaining library"]]], gate: gate)
                }
                return Self.restartReply(request, version: "new")
            }
            gate.enter()
            do {
                defer { gate.leave() }
                model.refresh()
                try await wait("Both NAS snapshots should be available before the access check") {
                    !log.requests.isEmpty && model.serverBrowseComplete && model.hasCachedHomeContinuing
                }
                XCTAssertEqual(model.displayedContinuing.map(\.id), ["old-catalog-b"])
                XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), ["old-catalog-a", "old-catalog-b"])
                XCTAssertFalse(model.hasSearchableLibrary || model.hasSearchableServerFeed)
                XCTAssertFalse(model.continuingContentPending || model.continuingContentFailed)
            }
            try await wait { model.homeContentReady && model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertEqual(model.selectedLibraryID, "a")
            XCTAssertEqual(model.displayedContinuing.map(\.id), ["new-catalog-a"])
            XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), ["new-catalog-a"])
            XCTAssertTrue(log.requests.allSatisfy { $0.url!.path.hasSuffix("/Views") || $0.serverFeedQuery["ParentId"] == "a" })
            await restarted.close()
            let cache = ContinuingCache(directory: directory)
            let home = await cache.load(.home, for: restarted.connection)
            let all = await cache.load(.all, for: restarted.connection)
            XCTAssertEqual(home?.homeLibraryID, "a")
            XCTAssertEqual(all?.libraryIDs, ["a"])
        }
    }

    func testRestartRestoresSeparateHomeAndFullContinuingBeforeViewsThenSwapsCompleteResults() async throws {
        for compatibility in [false, true] {
            for lastPage in [false, true] {
                let homeLibrary = compatibility && lastPage ? "b" : "a"
                let directory = try await primeContinuingProfile(compatibility: compatibility, lastPage: lastPage,
                                                                 homeLibrary: homeLibrary)
                let restarted = try reopenFeed(in: directory)
                let model = restarted.model
                let views = DispatchGroup(), lastLibrary = DispatchGroup()
                let log = ServerFeedRequestLog()
                ServerFeedProtocol.handler = { request in
                    log.append(request)
                    var reply = Self.restartReply(request, version: "new")
                    if request.url!.path.hasSuffix("/Views") { reply.gate = views }
                    if request.serverFeedQuery["ParentId"] == "b", request.serverFeedQuery["StartIndex"] != nil {
                        reply.gate = lastLibrary
                    }
                    return reply
                }
                let oldHome = compatibility ? ["old-catalog-\(homeLibrary)"] : ["old-rail-a", "old-rail-b"]
                let oldList = compatibility ? ["old-catalog-a", "old-catalog-b"] : ["old-full-a", "old-full-b"]
                lastLibrary.enter()
                do {
                    defer { lastLibrary.leave() }
                    views.enter()
                    do {
                        defer { views.leave() }
                        XCTAssertEqual(model.page, lastPage ? "continuing" : "home")
                        model.refresh()
                        if !lastPage { model.navigate(to: "continuing") } // No yield before the sidebar click.
                        try await wait("Disk content should be visible with all Views responses held") {
                            !log.requests.isEmpty && model.serverBrowseComplete && !model.continuingContentPending
                        }
                        XCTAssertTrue(log.requests.allSatisfy { $0.url!.path.hasSuffix("/Views") })
                        XCTAssertEqual(model.displayedContinuing.map(\.id), oldHome)
                        XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), oldList)
                        XCTAssertFalse(model.serverBrowseContentPending || model.isToolbarRefreshing)
                        XCTAssertTrue(model.libraries.isEmpty && model.items.isEmpty && model.serverBrowseCatalogItems.isEmpty)
                        XCTAssertFalse(model.hasSearchableLibrary || model.hasSearchableServerFeed)
                    }
                    // A restored compatibility home on B also reads the B catalog independently.
                    try await wait("A full refresh must reach the second library") {
                        log.requests.filter {
                            $0.serverFeedQuery["ParentId"] == "b" && $0.serverFeedQuery["StartIndex"] != nil
                        }.count >= (homeLibrary == "b" ? 2 : 1)
                    }
                    XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), oldList)
                    XCTAssertTrue(model.serverBrowseComplete && !model.serverBrowseContentPending)
                }
                try await wait { model.homeContentReady && !model.serverBrowseLoading }
                XCTAssertEqual(model.page, "continuing")
                XCTAssertEqual(model.selectedLibraryID, homeLibrary)
                let newHome = compatibility ? ["new-catalog-\(homeLibrary)"] : ["new-rail-a", "new-rail-b"]
                let newList = compatibility ? ["new-catalog-a", "new-catalog-b"] : ["new-full-a", "new-full-b"]
                XCTAssertEqual(model.displayedContinuing.map(\.id), newHome)
                XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), newList)
                XCTAssertTrue(model.hasSearchableServerFeed)
                XCTAssertNil(model.serverBrowseError)
                await restarted.close()

                let persisted = ContinuingCache(directory: directory)
                let rail = await persisted.load(.home, for: restarted.connection)
                let list = await persisted.load(.all, for: restarted.connection)
                XCTAssertEqual(rail?.items.map(\.id), newHome)
                XCTAssertEqual(list?.items.map(\.id), newList)
            }
        }
    }

    func testRestartRestoresConfirmedEmptyContinuingAndKeepsLastPageOffline() async throws {
        for empty in [false, true] {
            let directory = try await primeContinuingProfile(empty: empty)
            // An offline launch must not overwrite the last confirmed snapshot for the next one.
            for _ in 0..<2 {
                let restarted = try reopenFeed(in: directory)
                let model = restarted.model
                let views = DispatchGroup()
                let log = ServerFeedRequestLog()
                ServerFeedProtocol.handler = { request in
                    log.append(request)
                    return .init(body: [:], gate: views, failure: .notConnectedToInternet)
                }
                views.enter()
                do {
                    defer { views.leave() }
                    model.refresh()
                    try await wait("A confirmed empty list is a completed snapshot too") {
                        !log.requests.isEmpty && model.serverBrowseComplete && !model.continuingContentPending
                    }
                    XCTAssertEqual(model.displayedContinuing.map(\.id), empty ? [] : ["old-rail-a", "old-rail-b"])
                    XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), empty ? [] : ["old-full-a", "old-full-b"])
                    XCTAssertFalse(model.serverBrowseContentPending)
                }
                try await wait { model.homeContentReady && !model.serverBrowseLoading }
                XCTAssertEqual(model.page, "continuing")
                XCTAssertTrue(model.serverBrowseComplete)
                XCTAssertFalse(model.continuingContentPending || model.continuingContentFailed)
                XCTAssertNil(model.serverBrowseError)
                XCTAssertEqual(model.displayedContinuing.map(\.id), empty ? [] : ["old-rail-a", "old-rail-b"])
                XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), empty ? [] : ["old-full-a", "old-full-b"])
                XCTAssertFalse(model.hasSearchableLibrary || model.hasSearchableServerFeed)
                await restarted.close()
            }
        }
    }

    func testRestartWithOnlyFullContinuingKeepsHomeFailuresOffTheList() async throws {
        for failResume in [true, false] {
            let directory = try await primeContinuingProfile()
            let cache = ContinuingCache(directory: directory)
            let id = try XCTUnwrap(ApplicationStorage(directory: directory).load().selectedID)
            cache.remove(.home, connectionID: id)
            await cache.flush()

            let restarted = try reopenFeed(in: directory)
            let model = restarted.model
            let views = DispatchGroup()
            ServerFeedProtocol.handler = { request in
                let endpoint = request.url!.lastPathComponent
                if endpoint == "Views" { return .init(body: ServerFeedFixture.views, gate: views) }
                let rail = endpoint == "Resume" && request.serverFeedQuery["StartIndex"] == nil
                if failResume ? rail : endpoint == "Items" { return .init(status: 503, body: [:]) }
                return Self.restartReply(request, version: "new")
            }
            let errors = model.$errorMessage.merge(with: model.$serverBrowseError).sink { XCTAssertNil($0) }
            defer { errors.cancel() }
            views.enter()
            do {
                defer { views.leave() }
                model.refresh()
                try await wait { model.serverBrowseComplete }
                XCTAssertTrue(model.displayedContinuing.isEmpty)
                XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), ["old-full-a", "old-full-b"])
            }
            try await wait { model.homeContentReady && !model.serverBrowseLoading }
            XCTAssertEqual(model.page, "continuing")
            XCTAssertTrue(model.serverBrowseComplete && model.hasSearchableServerFeed)
            XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), ["new-full-a", "new-full-b"])
            XCTAssertEqual(model.continuingContentFailed, failResume)
            XCTAssertEqual(model.catalogFailed, !failResume)
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.serverBrowseError)
            await restarted.close()
        }
    }

    func testRestartWithoutCredentialsNeverPublishesCachedContinuing() async throws {
        let directory = try await primeContinuingProfile()
        let restarted = try reopenFeed(in: directory, missingCredentials: true)
        let model = restarted.model
        ServerFeedProtocol.handler = { _ in
            XCTFail("A missing credential must stop the request before it reaches the server")
            return .init(status: 401, body: [:])
        }
        let rows = model.$continuing.merge(with: model.$serverContinuingItems).sink { XCTAssertTrue($0.isEmpty) }
        defer { rows.cancel() }
        model.refresh()
        try await wait { model.homeContentReady && !model.serverBrowseLoading }
        XCTAssertTrue(model.catalogFailed)
        XCTAssertFalse(model.serverBrowseComplete || model.hasSearchableServerFeed)
        XCTAssertTrue(model.displayedContinuing.isEmpty && model.serverContinuingItems.isEmpty)
        await restarted.close()
    }

    func testRestartNarrowerAccessRetiresDiskRowsAndLatePlayback() async throws {
        for denied in [false, true] {
            let directory = try await primeContinuingProfile()
            let restarted = try reopenFeed(in: directory)
            let model = restarted.model
            let views = DispatchGroup(), metadata = DispatchGroup()
            let preparing = ServerFeedFlag(false), metadataRequested = ServerFeedFlag(false)
            let playbackFinished = ServerFeedFlag(false)
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Views") {
                    if denied { return .init(status: 403, body: [:], gate: views) }
                    return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]], gate: views)
                }
                if request.url!.path.hasSuffix("/Items/old-full-b") {
                    let hold = preparing.value
                    if hold { metadataRequested.value = true }
                    return .init(body: Self.item("old-full-b", ticks: 10), gate: hold ? metadata : nil)
                }
                return Self.restartReply(request, version: "new")
            }
            metadata.enter()
            do {
                defer { metadata.leave() }
                views.enter()
                do {
                    defer { views.leave() }
                    model.refresh()
                    try await wait { model.serverBrowseComplete && !model.continuingContentPending }
                    let movie = try XCTUnwrap(model.browseItems(for: .continuing).first { $0.id == "old-full-b" })
                    model.showDetail(movie)
                    try await wait { !model.detailLoading }
                    XCTAssertEqual(model.detail?.id, movie.id)
                    preparing.value = true
                    ServerFeedPlaybackLifetime.$current.withValue(ServerFeedPlaybackLifetime(playbackFinished)) {
                        model.requestPlayback(movie)
                    }
                    try await wait { metadataRequested.value }
                }
                try await wait { model.homeContentReady && !model.serverBrowseLoading }
                XCTAssertFalse(model.launchingPlayback)
                XCTAssertNil(model.detail)
                XCTAssertFalse(playbackFinished.value, "The old metadata response has not arrived yet")
            }
            try await wait { playbackFinished.value }
            XCTAssertNil(model.player)
            XCTAssertNil(model.recoveryPrompt)
            XCTAssertNil(model.detail)
            XCTAssertEqual(model.displayedContinuing.map(\.id), denied ? [] : ["new-rail-a"])
            XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), denied ? [] : ["new-full-a"])
            XCTAssertFalse(model.serverBrowseLibraryIDs.contains("b"))
            await restarted.close()

            let persisted = ContinuingCache(directory: directory)
            for scope in [ContinuingCache.Scope.home, .all] {
                let entry = await persisted.load(scope, for: restarted.connection)
                XCTAssertFalse(entry?.libraryIDs.contains("b") == true, "Revoked rows must not return on another launch")
                if denied { XCTAssertNil(entry) }
            }
        }
    }

    func testManualRefreshOfflinePreservesBothSnapshotsAcrossRestart() async throws {
        for onList in [false, true] {
            let directory = try await primeContinuingProfile(lastPage: onList)
            let current = try reopenFeed(in: directory)
            let model = current.model
            ServerFeedProtocol.handler = { Self.restartReply($0, version: "old") }
            model.refresh()
            try await wait { model.homeContentReady && !model.serverBrowseLoading }
            XCTAssertEqual(model.page, onList ? "continuing" : "home")
            ServerFeedProtocol.handler = { _ in .init(body: [:], failure: .notConnectedToInternet) }
            model.refreshFromToolbar()
            XCTAssertTrue(model.isToolbarRefreshing)
            if onList { XCTAssertTrue(model.serverBrowseContentPending && model.serverContinuingItems.isEmpty) }
            try await wait { !model.isToolbarRefreshing && model.homeContentReady && !model.serverBrowseLoading }
            XCTAssertTrue(model.catalogFailed)
            if onList {
                XCTAssertNotNil(model.serverBrowseError, "An explicit failed refresh must report its error")
            } else {
                model.navigate(to: "continuing")
                assertRevalidating(model, ids: ["old-full-a", "old-full-b"])
                try await wait { !model.serverBrowseLoading }
                XCTAssertNil(model.serverBrowseError, "The automatic retry stays silent")
            }
            XCTAssertTrue(model.serverBrowseComplete && !model.serverBrowseContentPending)
            XCTAssertEqual(model.displayedContinuing.map(\.id), ["old-rail-a", "old-rail-b"])
            XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), ["old-full-a", "old-full-b"])
            await current.close()

            let restarted = try reopenFeed(in: directory)
            ServerFeedProtocol.handler = { _ in .init(body: [:], failure: .notConnectedToInternet) }
            restarted.model.refresh()
            if !onList { restarted.model.navigate(to: "continuing") }
            try await wait { restarted.model.homeContentReady && !restarted.model.serverBrowseLoading }
            XCTAssertEqual(restarted.model.displayedContinuing.map(\.id), ["old-rail-a", "old-rail-b"])
            XCTAssertEqual(restarted.model.browseItems(for: .continuing).map(\.id), ["old-full-a", "old-full-b"])
            XCTAssertNil(restarted.model.serverBrowseError)
            await restarted.close()
        }
    }

    func testManualHomeRefreshBeforeRestoreRetiresNarrowedDiskScope() async throws {
        let directory = try await primeContinuingProfile(lastPage: false)
        let current = try reopenFeed(in: directory)
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") { return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]]) }
            return Self.restartReply(request, version: "new")
        }
        // Force refresh before startup can present either snapshot. The server
        // has still revoked B, including its progress in the unopened full list.
        current.model.refreshFromToolbar()
        try await wait { !current.model.isToolbarRefreshing && current.model.homeContentReady }
        XCTAssertEqual(current.model.displayedContinuing.map(\.id), ["new-rail-a"])
        await current.close()
        let cache = ContinuingCache(directory: directory)
        let full = await cache.load(.all, for: current.connection)
        let home = await cache.load(.home, for: current.connection)
        XCTAssertNil(full)
        XCTAssertEqual(home?.libraryIDs, ["a"])
        XCTAssertEqual(home?.items.map(\.id), ["new-rail-a"])
    }

    func testDeletingCurrentConnectionOrFinishingItsPlaybackRespectsNextAccountScope() async throws {
        for deleting in [true, false] {
            let directory = try await primeContinuingProfile(lastPage: false)
            let storage = try ApplicationStorage(directory: directory)
            var saved = try storage.load()
            let next = try XCTUnwrap(saved.connections.first)
            var active = next
            active.id = UUID()
            active.userID = "another"
            saved.connections.insert(active, at: 0)
            saved.selectedID = active.id
            try storage.save(saved)

            let current = try reopenFeed(in: directory)
            let model = current.model
            ServerFeedProtocol.handler = { Self.restartReply($0, version: "another") }
            model.refresh()
            try await wait { model.homeContentReady }
            if deleting {
                ServerFeedProtocol.handler = { _ in .init(body: [:], failure: .notConnectedToInternet) }
                await model.removeConnection(active.id)
            } else {
                let movie = try XCTUnwrap(model.displayedContinuing.first)
                model.player = NativePlaybackController(item: movie, connection: active,
                    client: try model.client(for: active), save: { _, _ in true })
                ServerFeedProtocol.handler = { request in
                    if request.url!.path.hasSuffix("/Views") { return .init(body: ["Items": [["Id": "a", "Name": "Only A"]]]) }
                    return Self.restartReply(request, version: "new")
                }
                model.switchConnection(next.id)
            }
            try await wait { model.homeContentReady }
            XCTAssertEqual(model.connection?.id, next.id)
            if !deleting {
                XCTAssertEqual(model.displayedContinuing.map(\.id), ["new-rail-a"])
                model.player = nil
            }
            ServerFeedProtocol.handler = { _ in .init(body: [:], failure: .notConnectedToInternet) }
            model.navigate(to: "continuing")
            try await wait { !model.serverBrowseLoading }
            XCTAssertEqual(model.displayedContinuing.map(\.id), deleting ? ["old-rail-a", "old-rail-b"] : ["new-rail-a"])
            XCTAssertEqual(model.browseItems(for: .continuing).map(\.id), deleting ? ["old-full-a", "old-full-b"] : [])
            if !deleting { XCTAssertEqual(model.libraries.map(\.id), ["a"]) }
            await current.close()
            let persisted = await ContinuingCache(directory: directory).load(.all, for: next)
            XCTAssertEqual(persisted?.items.map(\.id), deleting ? ["old-full-a", "old-full-b"] : nil)
        }
    }

    func testRemovalAndReloginClearBothContinuingScopesOnRestart() async throws {
        for remove in [false, true] {
            let directory = try await primeContinuingProfile()
            let restarted = try reopenFeed(in: directory)
            let model = restarted.model
            let connection = restarted.connection
            let before = ContinuingCache(directory: directory)
            for scope in [ContinuingCache.Scope.home, .all] {
                let entry = await before.load(scope, for: connection)
                XCTAssertNotNil(entry)
            }
            ServerFeedProtocol.handler = { _ in .init(body: [:], failure: .notConnectedToInternet) }
            if remove {
                await model.removeConnection(connection.id)
                XCTAssertNil(model.connection)
            } else {
                let login = AuthenticatedServer(connection: connection, token: "replacement-fixture-token")
                try model.add(login, libraryIDs: connection.libraryIDs, name: connection.name)
                XCTAssertEqual(model.connection?.id, connection.id, "Even an identical account can have new permissions")
            }
            try await wait { model.homeContentReady && !model.serverBrowseLoading }
            XCTAssertTrue(model.displayedContinuing.isEmpty && model.serverContinuingItems.isEmpty)
            await restarted.close()
            await assertNoPersistedContinuing(in: directory, for: connection)
        }
    }

    private func assertNoPersistedContinuing(in directory: URL, for connection: ServerConnection,
                                              file: StaticString = #filePath, line: UInt = #line) async {
        let cache = ContinuingCache(directory: directory)
        for scope in [ContinuingCache.Scope.home, .all] {
            let entry = await cache.load(scope, for: connection)
            XCTAssertNil(entry, "\(scope) must not survive a denial", file: file, line: line)
        }
    }

    func testCompatibilityItemDenialCannotRebuildHomeProgressFromCatalog() async throws {
        for resume in [false, true] {
            let directory = try await primeContinuingProfile(compatibility: true, lastPage: false)
            let current = try reopenFeed(in: directory)
            let model = current.model
            let denied = ServerFeedFlag(false)
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Items/old-catalog-a") {
                    denied.value = true
                    return .init(status: 403, body: [:])
                }
                return Self.restartReply(request, version: "old")
            }
            model.refresh()
            try await wait { model.homeContentReady && model.catalogComplete }
            let movie = try XCTUnwrap(model.displayedContinuing.first)
            let catalog = model.items
            if resume { model.resumeWatching(movie) } else { model.showDetail(movie) }
            try await wait { denied.value && model.resumeLoadingID == nil && !model.detailLoading }
            XCTAssertNil(model.detail)
            XCTAssertTrue(model.displayedContinuing.isEmpty)
            XCTAssertEqual(model.items, catalog, "The independently authorized library still exists")
            XCTAssertTrue(model.catalogComplete)
            await current.close()
            await assertNoPersistedContinuing(in: directory, for: current.connection)
        }
    }

    func testHomeResumeDenialKeepsTheRecentShelfButRetiresResumeDetails() async throws {
        for fromRecent in [false, true] {
            let directory = try await primeContinuingProfile(lastPage: false)
            let current = try reopenFeed(in: directory)
            let model = current.model
            let homeResume = DispatchGroup()
            let pending = ServerFeedFlag(false)
            ServerFeedProtocol.handler = { request in
                let path = request.url!.path
                if path.hasSuffix("/Resume"), request.serverFeedQuery["StartIndex"] == nil {
                    pending.value = true
                    return .init(status: 403, body: [:], gate: homeResume)
                }
                if path.hasSuffix("/Items/new-catalog-a") { return .init(body: Self.item("new-catalog-a")) }
                if path.hasSuffix("/Items/old-rail-a") { return .init(body: Self.item("old-rail-a")) }
                return Self.restartReply(request, version: "new")
            }
            homeResume.enter()
            do {
                defer { homeResume.leave() }
                model.refresh()
                try await wait { model.catalogComplete && pending.value }
                let movie = try XCTUnwrap(fromRecent ? model.items.first : model.displayedContinuing.first)
                model.showDetail(movie, fromHomeRecent: fromRecent)
                try await wait { !model.detailLoading }
                XCTAssertEqual(model.detail?.id, movie.id)
                model.navigateBack()
                XCTAssertNil(model.detail)
                model.navigateForward()
                try await wait { !model.detailLoading }
                XCTAssertEqual(model.detail?.id, movie.id)
            }
            try await wait { model.homeContentReady }
            XCTAssertTrue(model.continuingContentFailed && model.displayedContinuing.isEmpty)
            XCTAssertEqual(model.detail?.id, fromRecent ? "new-catalog-a" : nil)
            if fromRecent {
                model.navigateBack()
                XCTAssertTrue(model.canNavigateForward)
            } else {
                XCTAssertFalse(model.canNavigateForward)
            }
            await current.close()
            await assertNoPersistedContinuing(in: directory, for: current.connection)
        }
    }

    func testHomeResumeDenialKeepsIndependentMovieDetailAndBackHistory() async throws {
        let directory = try await primeContinuingProfile(lastPage: false)
        let current = try reopenFeed(in: directory)
        let model = current.model
        let homeResume = DispatchGroup()
        let pending = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/Resume"), request.serverFeedQuery["StartIndex"] == nil {
                pending.value = true
                return .init(status: 403, body: [:], gate: homeResume)
            }
            if path.hasSuffix("/Items/new-catalog-a") { return .init(body: Self.item("new-catalog-a")) }
            return Self.restartReply(request, version: "new")
        }
        homeResume.enter()
        do {
            defer { homeResume.leave() }
            model.refresh()
            try await wait { model.catalogComplete && pending.value }
            XCTAssertEqual(model.displayedContinuing.map(\.id), ["old-rail-a", "old-rail-b"])
            model.navigate(to: "movies")
            try await wait { model.serverBrowseComplete }
            let movie = try XCTUnwrap(model.browseItems(for: .movies).first { $0.id == "new-catalog-a" })
            model.showDetail(movie)
            try await wait { !model.detailLoading }
            XCTAssertEqual(model.detail?.id, movie.id)
            XCTAssertTrue(model.canNavigateBack)
        }
        try await wait { model.homeContentReady }
        XCTAssertTrue(model.continuingContentFailed && model.displayedContinuing.isEmpty)
        XCTAssertEqual(model.detail?.id, "new-catalog-a")
        XCTAssertTrue(model.serverBrowseComplete && model.hasSearchableServerFeed)
        XCTAssertNil(model.serverBrowseError)
        XCTAssertTrue(model.canNavigateBack)
        model.navigateBack()
        XCTAssertEqual(model.page, "movies")
        XCTAssertNil(model.detail)
        XCTAssertTrue(model.canNavigateBack)
        model.navigateBack()
        XCTAssertEqual(model.page, "home")
        await current.close()
        await assertNoPersistedContinuing(in: directory, for: current.connection)
    }

    func testHomeResumeDenialAndAccountSwitchInvalidateContinuingEvenOffscreen() async throws {
        let fixture = fixture()
        let model = fixture.model
        let denied = ServerFeedFlag(false)
        let changed = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            if request.url!.path.hasSuffix("/Resume"), request.serverFeedQuery["StartIndex"] == nil {
                return denied.value ? .init(status: 403, body: [:]) : .init(body: Self.page([]))
            }
            let id = request.url!.path.contains("/other/") ? "other" : (changed.value ? "updated" : "original")
            return .init(body: Self.page([Self.item(id, ticks: 8)]))
        }
        model.refresh()
        try await wait { model.homeContentReady }
        model.page = "continuing"
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ["original"])

        model.page = "home"
        denied.value = true
        model.changeLibrary("b")
        try await wait { model.homeContentReady && model.continuingContentFailed }
        denied.value = false
        changed.value = true
        model.page = "continuing"
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ["updated"])

        var other = fixture.connection
        other.id = UUID()
        other.userID = "other"
        model.saved.connections.append(other)
        model.switchConnection(other.id)
        try await wait { model.homeContentReady }
        model.page = "continuing"
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ["other"])
        model.page = "home"
        changed.value = false
        model.switchConnection(fixture.connection.id)
        try await wait { model.homeContentReady }
        model.page = "continuing"
        XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
        try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertEqual(model.serverContinuingItems.map(\.id), ["original"])
    }

    func testPlaybackChangeDuringScanPreventsLateResultFromRefillingContinuingCache() async throws {
        for warm in [false, true] {
            let fixture = fixture(compatibility: true)
            let model = fixture.model
            let changed = ServerFeedFlag(false)
            let scanning = ServerFeedFlag(false)
            let startedLastPage = ServerFeedFlag(false)
            let lastPage = DispatchGroup(); lastPage.enter()
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
                let hold = scanning.value && request.serverFeedQuery["ParentId"] == "b"
                let id = scanning.value ? "in-flight" : (changed.value ? "updated" : "previous")
                if hold { startedLastPage.value = true }
                return .init(body: Self.page([Self.item(id, ticks: 10)]), gate: hold ? lastPage : nil)
            }
            if warm {
                model.page = "continuing"
                try await wait { model.serverBrowseComplete }
                model.page = "home"
            }
            scanning.value = true
            model.page = "continuing"
            try await wait { startedLastPage.value || !model.serverBrowseLoading }
            XCTAssertTrue(startedLastPage.value)
            let movie = try XCTUnwrap(model.serverContinuingItems.first)
            XCTAssertEqual(movie.id, warm ? "previous" : "in-flight")
            model.player = NativePlaybackController(item: movie, connection: fixture.connection,
                                                   client: try model.client(for: fixture.connection), save: { _, _ in true })
            model.player = nil
            lastPage.leave()
            try await wait { !model.serverBrowseLoading }
            if warm { XCTAssertFalse(model.serverContinuingItems.contains { $0.id == "in-flight" }) }
            model.page = "home"
            scanning.value = false
            changed.value = true
            model.page = "continuing"
            if warm {
                assertRevalidating(model, ids: ["previous"])
            } else {
                XCTAssertTrue(model.serverContinuingItems.isEmpty && model.serverBrowseContentPending)
            }
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertEqual(model.serverContinuingItems.map(\.id), ["updated"])
            await fixture.close()
        }
    }

    func testCompatibilityContinuingUsesCompleteMultiLibraryCatalogAndOnlyKnownPositiveUnplayedProgress() async throws {
        let fixture = fixture(compatibility: true)
        let log = ServerFeedRequestLog()
        let a = [Self.item("movie", ticks: 12), Self.item("played", ticks: 20, played: true), Self.item("unknown", ticks: 10, knownPlayed: false)]
        let b = [Self.item("show", type: "Series", ticks: 18), Self.item("zero"), Self.item("negative", ticks: -1), Self.item("folder", type: "Folder", ticks: 2)]
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            return .init(body: Self.page(request.serverFeedQuery["ParentId"] == "a" ? a : b))
        }
        fixture.model.page = "continuing"
        try await wait { fixture.model.serverBrowseComplete }
        XCTAssertEqual(fixture.model.serverContinuingItems.map(\.id), ["movie", "show"])
        XCTAssertFalse(log.requests.contains { $0.url!.path.hasSuffix("/Resume") })
        XCTAssertTrue(fixture.model.items.isEmpty, "Server feeds must not replace the selected-library catalog")
    }

    func testNormalContinuingReadsBeyondTwentyAndUsesFreshViewsIntersection() async throws {
        let fixture = fixture()
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let query = request.serverFeedQuery
            let count = query["ParentId"] == "a" ? 75 : 1
            let offset = Int(query["StartIndex"]!)!
            return .init(body: Self.page((offset..<min(offset + 60, count)).map { Self.item("\(query["ParentId"]!)-\($0)", type: "Episode") }, offset: offset, total: count))
        }
        fixture.model.page = "continuing"
        try await wait { fixture.model.serverBrowseComplete }
        XCTAssertEqual(fixture.model.serverContinuingItems.count, 76)
        XCTAssertEqual(log.requests.filter { $0.url!.path.hasSuffix("/Resume") }.map { $0.serverFeedQuery["ParentId"]! }, ["a", "a", "b"])
        XCTAssertTrue(fixture.model.continuing.isEmpty, "The full feed must not rewrite the homepage rail")
    }

    func testResumePageDenialRetiresSearchAndInFlightHomeWithoutErasingCatalog() async throws {
        for status in [401, 403, 500] {
            let fixture = fixture()
            let model = fixture.model
            let fail = ServerFeedFlag(true)
            let delayedHome = ServerFeedFlag(false)
            let homeStarted = ServerFeedFlag(false)
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
                let query = request.serverFeedQuery
                let library = query["ParentId"] ?? ""
                guard request.url!.path.hasSuffix("/Resume") else {
                    return .init(body: Self.page([Self.item("catalog-" + library)]))
                }
                guard let offset = query["StartIndex"] else {
                    if delayedHome.value { homeStarted.value = true }
                    return .init(body: Self.page([Self.item("home-" + library)]), delay: delayedHome.value ? 0.25 : 0)
                }
                if library != "a" { return .init(body: Self.page([])) }
                if offset == "0" { return .init(body: Self.page([Self.item("first")], total: 2)) }
                if fail.value { return .init(status: status, body: [:], delay: 0.1) }
                return .init(body: Self.page([Self.item("second")], offset: 1, total: 2))
            }
            model.refresh()
            try await wait { model.homeContentReady }
            XCTAssertEqual(model.displayedContinuing.map(\.id), ["home-a", "home-b"])
            model.setTypeSort(.nameDescending, for: .movies)
            delayedHome.value = true
            model.refresh()
            try await wait { homeStarted.value && model.catalogComplete }
            model.navigate(to: "continuing")
            try await wait { !model.serverContinuingItems.isEmpty }
            XCTAssertTrue(SeatNavigation().requestSearch(model: model))
            model.searchTerm = "first"
            XCTAssertEqual(model.searchResults().map(\.id), ["first"])
            try await wait { model.serverBrowseError != nil }
            XCTAssertEqual(model.typeSort(for: .movies), status == 500 ? .nameDescending : .nameAscending)
            if status == 500 {
                XCTAssertEqual(model.searchResults().map(\.id), ["first"])
                XCTAssertTrue(model.hasSearchableServerFeed)
                XCTAssertTrue(model.canNavigateBack)
            } else {
                XCTAssertTrue(model.serverContinuingItems.isEmpty && model.searchResults().isEmpty)
                XCTAssertTrue(model.serverBrowseLibraryIDs.isEmpty)
                XCTAssertFalse(model.hasSearchableServerFeed)
                XCTAssertFalse(model.canNavigateBack || model.canNavigateForward)
                XCTAssertTrue(model.continuingContentFailed && model.displayedContinuing.isEmpty)
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertTrue(model.displayedContinuing.isEmpty, "An older home Resume must not refill denied progress")
            }
            XCTAssertEqual(model.items.map(\.id), ["catalog-a"])
            XCTAssertEqual(model.libraries.map(\.id), ["a", "b"])
            XCTAssertTrue(model.hasSearchableLibrary)
            fail.value = false
            model.refreshServerBrowse()
            try await wait { model.serverBrowseComplete }
            XCTAssertNil(model.serverBrowseError)
            XCTAssertEqual(model.serverContinuingItems.map(\.id), ["first", "second"])
            XCTAssertEqual(model.searchResults().map(\.id), ["first"])
            await fixture.close()
        }
    }

    func testPartialFailureKeepsAcceptedDataAndRetryReplacesItWithCompleteResults() async throws {
        let fixture = fixture()
        let failure = ServerFeedFlag(true)
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            if request.serverFeedQuery["ParentId"] == "b", failure.value { return .init(status: 500, body: [:]) }
            return .init(body: Self.page([Self.item(request.serverFeedQuery["ParentId"]!)]))
        }
        fixture.model.page = "recent"
        try await wait { fixture.model.serverBrowseError != nil }
        XCTAssertFalse(fixture.model.serverBrowseComplete); XCTAssertFalse(fixture.model.serverBrowseLoading)
        XCTAssertEqual(fixture.model.serverRecentItems.map(\.id), ["a"])
        failure.value = false
        fixture.model.refreshServerBrowse()
        try await wait { fixture.model.serverBrowseComplete }
        XCTAssertNil(fixture.model.serverBrowseError)
        XCTAssertEqual(Set(fixture.model.serverRecentItems.map(\.id)), Set(["a", "b"]))
    }

    func testLeavingCancelsAndReenteringRetriesWithoutLatePreviousRouteResults() async throws {
        let fixture = fixture()
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            return .init(body: Self.page([Self.item("late-\(request.serverFeedQuery["ParentId"]!)")]), delay: 0.2)
        }
        let model = fixture.model
        model.page = "recent"
        try await wait { log.requests.contains { $0.serverFeedQuery["ParentId"] == "a" } }
        model.page = "home"
        XCTAssertFalse(model.serverBrowseLoading); XCTAssertTrue(model.serverRecentItems.isEmpty)
        XCTAssertTrue(model.serverBrowseLibraryIDs.isEmpty)
        try await Task.sleep(for: .milliseconds(280))
        XCTAssertFalse(model.serverBrowseComplete); XCTAssertTrue(model.serverRecentItems.isEmpty)
        model.page = "recent"
        try await wait { model.serverBrowseComplete }
        XCTAssertEqual(model.serverRecentItems.count, 2)
        XCTAssertEqual(log.requests.filter { $0.url!.path.hasSuffix("/Views") }.count, 2)
    }

    func testSwitchingConnectionsClearsFeedBeforeLateResponsesAndNewFeedUsesNewAccount() async throws {
        let fixture = fixture()
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let old = request.url!.path.contains("/user/")
            let body = Self.page([Self.item(old ? "old-account" : "new-account")])
            return .init(body: body, delay: old ? 0.25 : 0)
        }
        let model = fixture.model
        model.page = "recent"
        try await wait { log.requests.contains { $0.serverFeedQuery["ParentId"] == "a" } }
        var other = fixture.connection; other.id = UUID(); other.userID = "other-user"
        model.saved.connections.append(other)
        model.setTypeSort(.yearAscending, for: .other)
        model.switchConnection(other.id)
        XCTAssertEqual(model.typeSort(for: .other), .nameAscending)
        XCTAssertTrue(model.serverRecentItems.isEmpty); XCTAssertFalse(model.serverBrowseComplete)
        model.page = "recent"
        try await wait { model.serverBrowseComplete }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.serverRecentItems.map(\.id), ["new-account"])
    }

    func testEachServerRouteRestoresAtStartupAndDetailReturnsToItsNamedOrigin() async throws {
        for (route, title) in [("continuing", "返回继续观看"), ("recent", "返回最近添加"), ("favorites", "返回我的收藏"), ("movies", "返回全部电影"), ("series", "返回全部剧集"), ("other", "返回其他视频")] {
            let fixture = fixture(restoredPage: route)
            ServerFeedProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
                if request.url!.lastPathComponent == "detail-item" { return .init(body: Self.item("detail-item")) }
                return .init(body: Self.page([Self.item("fixture")]))
            }
            fixture.model.refresh()
            try await wait { fixture.model.page == route && fixture.model.serverBrowseComplete && !fixture.model.catalogLoading }
            let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: Self.item("detail-item")))
            fixture.model.showDetail(item)
            try await wait("The real detail request must complete before returning") { !fixture.model.detailLoading }
            XCTAssertEqual(fixture.model.detail?.id, "detail-item")
            XCTAssertEqual(fixture.model.detailBackTitle, title)
            fixture.model.goBackFromDetail()
            XCTAssertEqual(fixture.model.page, route)
            XCTAssertTrue(fixture.model.serverBrowseComplete)
            XCTAssertEqual(try fixture.storage.load().browsingLocations.first?.page, route)
            await fixture.close()
        }
    }

    func testTypeSortsAreLocalIndependentAndSharedWithListSearchAndDetailReturn() async throws {
        let fixture = fixture()
        let model = fixture.model
        let log = ServerFeedRequestLog()
        ServerFeedProtocol.handler = { request in
            log.append(request)
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            if request.url!.path.hasSuffix("/Items/Movie-C") { return .init(body: Self.item("Movie-C")) }
            let first = request.serverFeedQuery["ParentId"] == "a"
            let years: [(String, Int?)] = first ? [("B", nil), ("C", 2024)] : [("A", 2004), ("D", 2014)]
            let rows = ["Movie", "Series", "Video"].flatMap { type in
                years.map { letter, year in
                    var item = Self.item(type + "-" + letter, type: type)
                    item["ProductionYear"] = year
                    return item
                }
            }
            return .init(body: Self.page(rows))
        }
        model.libraries = [MediaLibrary(id: "a", name: "A"), MediaLibrary(id: "b", name: "B")]
        model.selectedLibraryID = "a"
        model.sortOrder = .yearAscending
        let librarySorts = try fixture.storage.load().librarySortPreferences
        let cases: [(BrowseDestination, LibrarySortOrder, String, [String])] = [
            (.movies, .yearDescending, "Movie", ["C", "D", "A", "B"]),
            (.series, .nameDescending, "Series", ["D", "C", "B", "A"]),
            (.other, .yearAscending, "Video", ["A", "D", "C", "B"])
        ]
        XCTAssertEqual(BrowseDestination.allCases.filter(\.supportsTypeSort), cases.map { $0.0 })
        for destination in BrowseDestination.allCases where !destination.supportsTypeSort {
            model.setTypeSort(.yearDescending, for: destination)
            XCTAssertEqual(model.typeSort(for: destination), .nameAscending)
        }
        for (destination, order, type, letters) in cases {
            model.navigate(to: destination.rawValue)
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            let feedID = model.searchFeedID
            let raw = model.serverBrowseCatalogItems
            let requests = log.requests.count
            XCTAssertEqual(model.typeSort(for: destination), .nameAscending)
            XCTAssertEqual(model.browseItems(for: destination).map(\.id), ["A", "B", "C", "D"].map { type + "-" + $0 })
            model.setTypeSort(order, for: destination)
            let expected = letters.map { type + "-" + $0 }
            XCTAssertEqual(model.browseItems(for: destination).map(\.id), expected, "The warmed cache must respect a new sort")
            XCTAssertEqual(model.serverBrowseCatalogItems, raw)
            XCTAssertTrue(SeatNavigation().requestSearch(model: model))
            model.searchTerm = type
            XCTAssertEqual(model.searchResults().map(\.id), expected)
            XCTAssertEqual(log.requests.count, requests)
            if destination == .movies {
                model.showDetail(try XCTUnwrap(model.searchResults().first))
                try await wait { !model.detailLoading }
                XCTAssertEqual(model.detail?.id, "Movie-C")
                model.navigateBack()
                XCTAssertNil(model.detail)
                XCTAssertEqual(model.page, "searchList")
                XCTAssertEqual(model.searchResults().map(\.id), expected)
            }
            model.cancelSearch()
            XCTAssertEqual(model.page, destination.rawValue)
            XCTAssertEqual(model.searchFeedID, feedID)
            XCTAssertEqual(model.browseItems(for: destination).map(\.id), expected)
        }
        for (destination, order, type, letters) in cases {
            model.navigate(to: destination.rawValue)
            try await wait { model.serverBrowseComplete && !model.serverBrowseLoading }
            XCTAssertEqual(model.typeSort(for: destination), order)
            XCTAssertEqual(model.browseItems(for: destination).map(\.id), letters.map { type + "-" + $0 })
        }
        XCTAssertEqual(model.sortOrder, .yearAscending)
        XCTAssertEqual(try fixture.storage.load().librarySortPreferences, librarySorts)
    }

    func testTypeRoutesReadRealTypesAcrossLibrariesAndRefreshInvalidatesPreviousResults() async throws {
        let fixture = fixture()
        let updated = ServerFeedFlag(false)
        ServerFeedProtocol.handler = { request in
            if request.url!.path.hasSuffix("/Views") { return .init(body: ServerFeedFixture.views) }
            let suffix = updated.value ? "new" : "old"
            return .init(body: Self.page([Self.item("movie-\(suffix)"), Self.item("series-\(suffix)", type: "Series"),
                                          Self.item("video-\(suffix)", type: "Video"), Self.item("folder", type: "Folder")]))
        }
        for route in ["movies", "series", "other"] {
            fixture.model.page = route
            try await wait { fixture.model.serverBrowseComplete && !fixture.model.serverBrowseLoading }
            XCTAssertEqual(Set(fixture.model.serverBrowseCatalogItems.map(\.type)), Set(["Movie", "Series", "Video", "Folder"]))
        }
        updated.value = true
        fixture.model.refresh()
        XCTAssertFalse(fixture.model.serverBrowseComplete)
        XCTAssertTrue(fixture.model.serverBrowseCatalogItems.isEmpty)
        try await wait { fixture.model.serverBrowseComplete }
        XCTAssertTrue(fixture.model.serverBrowseCatalogItems.contains { $0.id == "movie-new" })
        XCTAssertFalse(fixture.model.serverBrowseCatalogItems.contains { $0.id == "movie-old" })
    }
}

@MainActor
private final class ServerFeedFixture {
    let model: ApplicationModel
    let connection: ServerConnection
    let storage: any ApplicationPersisting
    let session: URLSession
    static let views: [String: Any] = ["Items": [
        ["Id": "a", "Name": "Arbitrary library", "CollectionType": "movies"],
        ["Id": "b", "Name": "Mixed content", "CollectionType": "mixed"],
        ["Id": "unselected", "Name": "Not selected", "CollectionType": "tvshows"]
    ]]

    static func makeConnection(kind: ServerKind = .emby, compatibility: Bool) -> ServerConnection {
        ServerConnection(kind: kind, name: "Fixture", baseURL: URL(string: "https://feed.test")!, serverID: "server", userID: "user",
                         username: "fixture", libraryIDs: ["a", "b", "removed"], compatibilityMode: compatibility)
    }

    convenience init(compatibility: Bool, restoredPage: String?) {
        let connection = Self.makeConnection(compatibility: compatibility)
        var saved = SavedApplication(); saved.connections = [connection]; saved.selectedID = connection.id
        if let restoredPage {
            saved.applicationPreferences.startupPage = .lastBrowsed
            saved.browsingLocations = [.init(connection: connection, page: restoredPage, libraryID: "a")]
        }
        self.init(storage: ServerFeedStorage(saved), connection: connection)
    }

    init(storage: any ApplicationPersisting, connection: ServerConnection, missingCredentials: Bool = false) {
        self.storage = storage
        self.connection = connection
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [ServerFeedProtocol.self]
        let session = URLSession(configuration: configuration); self.session = session
        let credentials = CredentialAccess(read: { _ in
            if missingCredentials { throw CredentialStoreError.notFound }
            return "fixture-token"
        }, save: { _, _ in }, remove: { _ in })
        model = ApplicationModel(storage: storage, credentials: credentials,
                                 clientFactory: { MediaServerClient(connection: $0, token: $1, deviceID: $2, session: session) },
                                 playbackLauncher: { item, _, _, _, _ in XCTFail("Unexpected playback of \(item.id)") },
                                 invalidatePosters: { _ in })
    }
    private var closed = false
    func close() async {
        guard !closed else { return }
        closed = true
        // A feed can finish before the independent Home catalog/resume request.
        // Do not invalidate its session while one of those tasks can still issue
        // its next request, including a just-scheduled detail load.
        let deadline = Date().addingTimeInterval(4)
        while isLoading, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        let settled = !isLoading
        XCTAssertTrue(settled, "Fixture requests must settle before its URLSession is invalidated")
        await model.shutdown()
        if settled { session.invalidateAndCancel() }
        ServerFeedProtocol.handler = nil
    }
    private var isLoading: Bool {
        model.loading || model.catalogLoading || model.continuingLoading || model.serverBrowseLoading
            || model.detailLoading || model.userStateBusy
    }
}

private final class ServerFeedStorage: ApplicationPersisting {
    var value: SavedApplication
    init(_ value: SavedApplication) { self.value = value }
    func load() throws -> SavedApplication { value }
    func save(_ data: SavedApplication) throws { value = data }
}

private final class ServerFeedProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status = 200
        var body: [String: Any]
        var delay: TimeInterval = 0
        var gate: DispatchGroup?
        var failure: URLError.Code?
    }
    static var handler: ((URLRequest) -> Reply)?
    private let lock = NSLock()
    private var cancelled = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let reply = Self.handler?(request) else { return }
        let deliver = DispatchWorkItem { [self] in
            lock.lock(); let cancelled = cancelled; lock.unlock()
            guard !cancelled else { return }
            if let failure = reply.failure {
                client?.urlProtocol(self, didFailWithError: URLError(failure))
                return
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply.body))
            client?.urlProtocolDidFinishLoading(self)
        }
        // Hold the response without blocking URLSession's protocol queue or cancellation.
        if let gate = reply.gate { gate.notify(queue: .global()) { deliver.perform() } }
        else { DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay, execute: deliver) }
    }
    override func stopLoading() { lock.lock(); cancelled = true; lock.unlock() }
}

private final class ServerFeedRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URLRequest] = []
    func append(_ request: URLRequest) { lock.lock(); values.append(request); lock.unlock() }
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return values }
}

// requestPlayback starts an unstructured Task. Revocation clears launchingPlayback
// synchronously, but the inherited marker survives until that task actually exits.
private final class ServerFeedPlaybackLifetime: Sendable {
    @TaskLocal static var current: ServerFeedPlaybackLifetime?
    private let finished: ServerFeedFlag
    init(_ finished: ServerFeedFlag) { self.finished = finished }
    deinit { finished.value = true }
}

private final class ServerFeedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

private extension URLRequest {
    var serverFeedQuery: [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url!, resolvingAgainstBaseURL: false)!.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
}
