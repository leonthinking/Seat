import Combine
import Foundation
import Observation
import XCTest
import SeatCore
@testable import SeatApp

@MainActor
final class SeatNavigationTests: XCTestCase {
    func testTabAndEmptySearchNotifyRouteReadersWithoutInvalidatingMediaRows() async throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        var pages: [String] = []
        var broadcasts = 0
        let page = model.$page.dropFirst().sink { pages.append($0) }
        let all = model.objectWillChange.sink { broadcasts += 1 }
        defer { page.cancel(); all.cancel() }

        let route = expectation(description: "The foreground route sees the tab selection")
        withObservationTracking {
            _ = model.page
        } onChange: { route.fulfill() }
        model.navigate(to: "favorites")
        model.navigate(to: "home")
        let visit = expectation(description: "The recommendation grid sees a new visit")
        withObservationTracking {
            _ = model.searchVisitID
        } onChange: { visit.fulfill() }
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(pages, ["favorites", "home", "searchLibrary"])
        XCTAssertEqual(broadcasts, 0)
        XCTAssertTrue(navigation.consumeSearchRequest(model: model))
        await fulfillment(of: [route, visit], timeout: 1)
        await model.shutdown()
    }

    func testEmptySearchReplacesAnUnsubmittedDraftButRestoresItOnBack() {
        let model = fixture().model
        let navigation = SeatNavigation()
        XCTAssertTrue(navigation.requestSearch(model: model))
        model.editSearchDraft("未提交的草稿")
        model.navigate(to: "home")
        XCTAssertTrue(model.searchTerm.isEmpty)
        XCTAssertFalse(model.searchDraft.isEmpty)
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertTrue(model.searchTerm.isEmpty)
        XCTAssertTrue(model.searchDraft.isEmpty)
        model.navigateBack()
        XCTAssertEqual(model.page, "home")
        model.navigateBack()
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertEqual(model.searchDraft, "未提交的草稿")
        XCTAssertTrue(model.recentSearches.isEmpty)
    }

    func testExplicitSearchPreservesScopeFiltersAndCatalogWithoutRefresh() async throws {
        let fixture = fixture()
        let model = fixture.model
        let navigation = SeatNavigation()
        model.items = try [item("existing", name: "Needle", year: 2025)]
        model.total = 1
        model.query = "Needle"
        model.filterYear = 2025
        model.filterGenre = "Drama"
        model.watchFilter = .unwatched
        model.favoritesOnly = true
        model.sortOrder = .yearDescending
        model.detail = model.items.first
        let scope = try XCTUnwrap(HomeArtworkScope(model: model))

        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertNil(model.detail)
        XCTAssertEqual(navigation.searchRequest?.scope, scope)
        XCTAssertEqual(model.query, "Needle")
        XCTAssertEqual(model.filterYear, 2025)
        XCTAssertEqual(model.filterGenre, "Drama")
        XCTAssertEqual(model.watchFilter, .unwatched)
        XCTAssertTrue(model.favoritesOnly)
        XCTAssertEqual(model.sortOrder, .yearDescending)
        XCTAssertEqual(model.items.map(\.id), ["existing"])
        XCTAssertEqual(model.total, 1)
        XCTAssertFalse(model.loading)
        XCTAssertFalse(model.catalogLoading)
        XCTAssertTrue(navigation.consumeSearchRequest(model: model))
        XCTAssertFalse(navigation.consumeSearchRequest(model: model), "A request only focuses once")
        await Task.yield()
        XCTAssertEqual(fixture.credentials.readCount, 0, "Searching an already loaded library must not refresh or authenticate")
        await model.shutdown()
    }

    func testLibraryGridRevisionTracksEqualCountReplacementsAndSortingAcrossSearch() throws {
        let model = fixture().model
        model.items = try [item("one", name: "A"), item("two", name: "B")]
        model.navigate(to: "library")
        let original = model.libraryGridRevision
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.editSearchDraft("A")
        XCTAssertTrue(model.submitSearchDraft())
        model.cancelSearch()
        XCTAssertEqual(model.libraryGridRevision, original)
        model.items[0] = try item("replacement", name: "A")
        let replaced = model.libraryGridRevision
        XCTAssertNotEqual(replaced, original)
        XCTAssertEqual(model.libraryGridItems.map(\.id), ["replacement", "two"])
        model.sortOrder = .nameDescending
        XCTAssertNotEqual(model.libraryGridRevision, replaced)
        XCTAssertEqual(model.libraryGridItems.map(\.id), ["two", "replacement"])
    }

    func testIdleDetailDismissalDoesNotPublishEmptyNavigationState() throws {
        let model = fixture().model
        var changes = 0
        let token = model.objectWillChange.sink { changes += 1 }
        defer { token.cancel() }
        model.dismissDetail()
        XCTAssertEqual(changes, 0)
        model.detail = try item("active")
        model.detailLoading = true
        model.dismissDetail()
        XCTAssertNil(model.detail)
        XCTAssertFalse(model.detailLoading)
        let settled = changes
        model.dismissDetail()
        XCTAssertEqual(changes, settled)
        var idleResumeChanges = 0
        let resume = model.$resumeLoadingID.dropFirst().sink { _ in idleResumeChanges += 1 }
        defer { resume.cancel() }
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.cancelSearch()
        XCTAssertEqual(idleResumeChanges, 0)
    }

    func testCancelSearchRestoresOriginAndKeepsLibraryFiltersSeparate() {
        let model = fixture().model
        let navigation = SeatNavigation()
        model.query = "Library filter"
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(model.searchDraft, "")
        XCTAssertEqual(model.searchTerm, "", "Opening a new search from Home must show recommendations.")
        model.searchTerm = "New search"
        XCTAssertEqual(model.query, "Library filter")
        model.cancelSearch()
        XCTAssertEqual(model.page, "home")
        XCTAssertEqual(model.query, "Library filter")
        model.navigateForward()
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertEqual(model.searchTerm, "New search")
    }

    func testLibrarySearchCarriesTheInlineQueryOnlyFromTheLibrary() {
        let model = fixture().model
        let navigation = SeatNavigation()
        model.navigate(to: "library")
        model.query = "Library filter"
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(model.searchTerm, "Library filter")
        XCTAssertEqual(model.searchDraft, "Library filter")
        model.cancelSearch()
        XCTAssertEqual(model.page, "library")
        model.navigate(to: "favorites")
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertTrue(model.searchTerm.isEmpty)
        XCTAssertTrue(model.searchDraft.isEmpty)
        model.cancelSearch()
        XCTAssertEqual(model.page, "favorites")
        XCTAssertEqual(model.query, "Library filter")
    }

    func testLibraryListSearchKeepsWordMatchingFiltersAndOriginalDraft() throws {
        let fixture = fixture()
        let model = fixture.model
        model.navigate(to: "library")
        model.items = try [
            item("kept", name: "Blue Planet East"),
            item("duplicate", name: "Blue Planet East", favorite: false),
            item("wrong-year", name: "Blue Planet East", year: 2023),
            item("other", name: "Another East")
        ]
        model.query = "EAST blue"
        model.filterYear = 2026
        model.filterGenre = "Drama"
        model.watchFilter = .unwatched
        model.favoritesOnly = true
        model.sortOrder = .nameDescending
        XCTAssertEqual(model.displayedItems.map(\.id), ["kept"])
        let navigation = SeatNavigation()
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(model.page, "searchList")
        XCTAssertEqual(model.searchSource, .library)
        XCTAssertEqual(model.searchResults(), model.displayedItems)
        model.navigate(to: "searchLibrary")
        XCTAssertEqual(model.searchResults().map(\.id), ["kept", "duplicate", "wrong-year"])
        model.navigateBack()
        XCTAssertEqual(model.searchResults(), model.displayedItems)
        model.editSearchDraft("blue planet")
        XCTAssertTrue(model.submitSearchDraft())
        XCTAssertEqual(model.searchResults().map(\.id), ["kept"])
        model.editSearchDraft("another")
        model.navigate(to: "searchLibrary")
        XCTAssertEqual(model.searchResults().map(\.id), ["kept", "duplicate", "wrong-year"])
        model.navigateBack()
        XCTAssertEqual(model.searchSource, .library)
        XCTAssertEqual(model.searchDraft, "another")
        XCTAssertEqual(model.searchTerm, "blue planet")
        XCTAssertTrue(model.submitSearchDraft())
        XCTAssertEqual(model.searchResults().map(\.id), ["other"])
        model.items.append(try item("late", name: "Another West"))
        XCTAssertEqual(model.searchResults().map(\.id), ["late", "other"])
        model.editSearchDraft("")
        XCTAssertEqual(model.searchResults().map(\.id), ["kept", "late", "other"])
        model.cancelSearch()
        XCTAssertEqual(model.page, "library")
        XCTAssertNil(model.searchSource)
        XCTAssertEqual(model.query, "EAST blue")
        XCTAssertEqual(model.displayedItems.map(\.id), ["kept"])
        XCTAssertEqual(fixture.credentials.readCount, 0)
    }

    func testLibraryRecentUsesDatedCatalogAndRestoresFilteredLibrary() throws {
        let fixture = fixture()
        let model = fixture.model
        model.items = try (1...28).map { day in
            try item("film-\(day)", date: String(format: "2026-11-%02dT12:00:00Z", day))
        }
        model.items.append(try item("undated"))
        let homeRail = HomeLibraryContent.recentlyAdded(from: model.items)
        model.navigate(to: "library")
        model.query = "unmatched"
        model.filterYear = 1980
        model.sortOrder = .nameDescending
        model.navigate(to: "home")
        model.openLibraryRecent()
        XCTAssertEqual(model.page, "libraryRecent")
        XCTAssertEqual(model.saved.browsingLocations.first?.page, "libraryRecent")
        let recent = model.browseItems(for: .libraryRecent)
        XCTAssertEqual(recent.count, 28)
        XCTAssertEqual(Array(recent.prefix(12)), homeRail)
        XCTAssertEqual(recent.last?.id, "film-1")
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        XCTAssertEqual(model.searchSource, .libraryRecent)
        XCTAssertEqual(model.searchResults(), recent)
        model.searchTerm = "合成"
        XCTAssertEqual(model.searchResults(), recent)
        model.items.append(try item("latest", date: "2026-12-01T12:00:00Z"))
        XCTAssertEqual(model.searchResults().first?.id, "latest")
        model.cancelSearch()
        XCTAssertEqual(model.page, "libraryRecent")
        model.navigateBack()
        XCTAssertEqual(model.page, "home")
        model.navigateBack()
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.query, "unmatched")
        XCTAssertEqual(model.filterYear, 1980)
        XCTAssertEqual(model.sortOrder, .nameDescending)
        XCTAssertTrue(model.displayedItems.isEmpty)
        XCTAssertEqual(fixture.credentials.readCount, 0)
        model.openLibraryRecent()
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.libraries = [MediaLibrary(id: "other", name: "其他")]
        XCTAssertTrue(model.searchResults().isEmpty)
        XCTAssertTrue(model.browseItems(for: .libraryRecent).isEmpty)
        XCTAssertFalse(model.canNavigateBack)
    }

    func testSearchDraftSurvivesHistoryWithoutReplacingSubmittedQuery() throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        XCTAssertTrue(navigation.requestSearch(model: model))
        model.editSearchDraft("  movie  ")
        XCTAssertTrue(model.searchTerm.isEmpty)
        XCTAssertTrue(model.submitSearchDraft())
        XCTAssertEqual(model.searchTerm, "movie")
        XCTAssertEqual(model.searchDraft, "movie")
        model.editSearchDraft("next")
        model.showDetail(try item("detail"))
        model.navigateBack()
        XCTAssertEqual(model.searchDraft, "next")
        XCTAssertEqual(model.searchTerm, "movie")

        model.navigate(to: "searchServer")
        XCTAssertEqual(model.searchDraft, "next")
        XCTAssertEqual(model.searchTerm, "movie")
        model.editSearchDraft("   ")
        XCTAssertFalse(model.submitSearchDraft())
        XCTAssertEqual(model.searchTerm, "movie")
        model.editSearchDraft("")
        XCTAssertTrue(model.searchTerm.isEmpty)
        model.navigateBack()
        XCTAssertEqual(model.searchDraft, "next")
        XCTAssertEqual(model.searchTerm, "movie")
        model.cancelSearch()
        XCTAssertEqual(model.page, "home")
        XCTAssertTrue(model.searchDraft.isEmpty)
        model.navigateForward()
        XCTAssertEqual(model.searchDraft, "next")
        XCTAssertEqual(model.searchTerm, "movie")
        model.cancelSearch()
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertTrue(model.searchDraft.isEmpty)
        XCTAssertTrue(model.searchTerm.isEmpty)
    }

    func testCancelRestoresTheOriginOnceAndKeepsIntermediateScopesForForward() throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        model.navigate(to: "library", level: .shelf)
        XCTAssertTrue(model.displaysBackButton)
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(model.page, "searchList")
        model.navigate(to: "searchLibrary")
        model.editSearchDraft("未提交")
        model.navigate(to: "searchList")
        var restored: [String] = []
        let token = model.$page.dropFirst().sink { restored.append($0) }
        model.cancelSearch()
        token.cancel()
        XCTAssertEqual(restored, ["library"])
        XCTAssertEqual(model.browseLevel, .shelf)
        XCTAssertTrue(model.displaysBackButton)
        model.navigateForward()
        XCTAssertEqual(model.page, "searchList")
        XCTAssertFalse(model.displaysBackButton)
        model.navigateForward()
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertEqual(model.searchDraft, "未提交")
        model.navigateForward()
        XCTAssertEqual(model.page, "searchList")
        model.cancelSearch()
        model.navigateBack()
        XCTAssertEqual(model.page, "home")
        XCTAssertFalse(model.displaysBackButton)
        model.navigate(to: "library")
        XCTAssertTrue(model.canNavigateBack)
        XCTAssertFalse(model.displaysBackButton)
    }

    func testSearchHistoryOnlyRecordsIntentAndClearsWithBrowseAccess() throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        XCTAssertTrue(navigation.requestSearch(model: model))
        model.editSearchDraft("未提交")
        XCTAssertTrue(model.recentSearches.isEmpty)
        for term in ["  Blue ", "次日", "BLUE", " ", String(repeating: "x", count: 129)] {
            model.editSearchDraft(term)
            _ = model.submitSearchDraft()
        }
        XCTAssertEqual(model.recentSearches, ["BLUE", "次日"])
        model.editSearchDraft("")
        model.repeatSearch("次日")
        XCTAssertEqual(model.searchTerm, "次日")
        XCTAssertEqual(model.recentSearches, ["次日", "BLUE"])
        model.forgetSearch("次日")
        XCTAssertEqual(model.searchTerm, "次日")
        model.cancelSearch()
        model.navigateForward()
        XCTAssertEqual(model.recentSearches, ["BLUE"])
        model.forgetSearch()
        XCTAssertTrue(model.recentSearches.isEmpty)
        for number in 0..<12 {
            model.editSearchDraft(String(number))
            XCTAssertTrue(model.submitSearchDraft())
        }
        XCTAssertEqual(model.recentSearches, (2...11).reversed().map(String.init))
        model.libraries.removeLast()
        XCTAssertTrue(model.recentSearches.isEmpty)
        model.editSearchDraft("")
        model.repeatSearch("11")
        XCTAssertTrue(model.searchTerm.isEmpty, "A delayed click cannot replay a term after access changed")
    }

    func testUnavailableLibraryCannotRequestSearchOrNavigate() throws {
        let scenarios: [(String, (ApplicationModel) -> Void)] = [
            ("no connection", { $0.saved.selectedID = nil }),
            ("no selection", { $0.selectedLibraryID = "" }),
            ("removed library", { $0.libraries = [] }),
            ("unknown library", { $0.selectedLibraryID = "missing" }),
            ("unselected server library", { $0.saved.connections[0].libraryIDs = ["other"] })
        ]
        for (name, change) in scenarios {
            let model = fixture().model
            change(model)
            let navigation = SeatNavigation()
            XCTAssertFalse(navigation.canSearch(model: model), name)
            XCTAssertFalse(navigation.requestSearch(model: model), name)
            XCTAssertEqual(model.page, "home", name)
            XCTAssertNil(navigation.searchRequest, name)
        }
    }

    func testDelayedSearchRejectsEveryAccessibleIdentityBoundary() throws {
        let scenarios: [(String, (ApplicationModel) -> Void)] = [
            ("connection", {
                let replacementID = UUID()
                $0.saved.connections[0].id = replacementID
                $0.saved.selectedID = replacementID
            }),
            ("server", { $0.saved.connections[0].serverID = "another-server" }),
            ("user", { $0.saved.connections[0].userID = "another-user" }),
            ("URL", { $0.saved.connections[0].baseURL = URL(string: "https://another.invalid")! }),
            ("library", { $0.selectedLibraryID = "other" })
        ]
        for (name, change) in scenarios {
            let model = fixture().model
            let navigation = SeatNavigation()
            XCTAssertTrue(navigation.requestSearch(model: model))
            change(model)
            XCTAssertTrue(navigation.canSearch(model: model), "The new \(name) is valid, but does not own the old request")
            XCTAssertFalse(navigation.consumeSearchRequest(model: model), name)
            XCTAssertNil(navigation.searchRequest, name)
        }
    }

    func testInterveningRouteDetailAndModalDiscardPendingFocus() throws {
        let movie = try item("movie")
        let scenarios: [(String, (ApplicationModel) -> Void)] = [
            ("other page", { $0.page = "home" }),
            ("detail", { $0.detail = movie }),
            ("login", { $0.showLogin = true }),
            ("preparing playback", { $0.launchingPlayback = true }),
            ("recovery", { model in
                model.recoveryPrompt = ApplicationModel.RecoveryPrompt(item: movie, connection: model.connection!,
                    mode: .automatic, mediaSourceID: nil, remoteTicks: 0, localTicks: 10_000_000,
                    generation: UUID(), sequence: nil, reuseWindow: false, autoPlayNext: false,
                    continuationOwner: nil, manualSwitchID: nil, playbackDefaults: .init())
            })
        ]
        for (name, change) in scenarios {
            let model = fixture().model
            let navigation = SeatNavigation()
            XCTAssertTrue(navigation.requestSearch(model: model))
            change(model)
            XCTAssertFalse(navigation.consumeSearchRequest(model: model), name)
            XCTAssertNil(navigation.searchRequest, name)
        }
    }

    func testModalAndPlaybackLaunchBlockSearchButExistingPlayerAllowsMainWindowBrowsing() throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        model.showLogin = true
        XCTAssertFalse(navigation.requestSearch(model: model))
        model.showLogin = false
        model.launchingPlayback = true
        XCTAssertFalse(navigation.requestSearch(model: model))
        model.launchingPlayback = false
        let connection = try XCTUnwrap(model.connection)
        model.player = NativePlaybackController(item: try item("playing"), connection: connection,
            client: MediaServerClient(connection: connection, token: "synthetic", deviceID: "test"), save: { _, _ in true })
        let player = model.player
        XCTAssertTrue(navigation.canSearch(model: model))
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertTrue(model.player === player, "Main-window browsing must preserve the existing playback session")
        XCTAssertTrue(navigation.consumeSearchRequest(model: model))
        model.player = nil
    }

    func testOldFocusTaskCannotConsumeNewerExplicitRequest() throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        XCTAssertTrue(navigation.requestSearch(model: model))
        let first = try XCTUnwrap(navigation.searchRequest)
        XCTAssertTrue(navigation.requestSearch(model: model))
        let second = try XCTUnwrap(navigation.searchRequest)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertFalse(navigation.consumeSearchRequest(model: model, requestID: first.id))
        XCTAssertEqual(navigation.searchRequest, second)
        XCTAssertTrue(navigation.consumeSearchRequest(model: model, requestID: second.id))
        XCTAssertFalse(navigation.consumeSearchRequest(model: model, requestID: second.id))
    }

    func testCatalogProgressAndResultReorderingNeverReplayFocus() throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        model.query = "e"
        model.items = try [item("z", name: "Zebra")]
        XCTAssertTrue(navigation.requestSearch(model: model))
        let request = try XCTUnwrap(navigation.searchRequest)
        model.items = try [item("z", name: "Zebra"), item("a", name: "Apple")]
        XCTAssertEqual(model.displayedItems.map(\.id), ["a", "z"])
        XCTAssertEqual(navigation.searchRequest, request, "Catalog arrival must not replace an explicit request")
        XCTAssertTrue(navigation.consumeSearchRequest(model: model))
        model.items = try [item("z", name: "Zebra"), item("a", name: "Apple"), item("b", name: "Berry")]
        model.query = "Berry"
        XCTAssertEqual(model.displayedItems.map(\.id), ["b"])
        XCTAssertNil(navigation.searchRequest)
        XCTAssertFalse(navigation.consumeSearchRequest(model: model), "Typing and late pages must not steal focus from a result or another control")
    }

    func testClearingFocusOnlyPublishesForOutstandingRequests() {
        let model = fixture().model
        let navigation = SeatNavigation()
        let keyboard = LibraryKeyboardNavigation()
        var changes = 0
        let search = navigation.objectWillChange.sink { changes += 1 }
        let library = keyboard.objectWillChange.sink { changes += 1 }
        defer { search.cancel(); library.cancel() }

        navigation.invalidate()
        keyboard.invalidatePendingFocus()
        XCTAssertEqual(changes, 0, "A route change with no pending focus must not invalidate the window")
        XCTAssertTrue(navigation.requestSearch(model: model))
        keyboard.move(delta: 0, ids: ["first"], scope: "movies")
        let active = changes
        navigation.invalidate()
        keyboard.invalidatePendingFocus()
        XCTAssertEqual(changes, active + 2)
        XCTAssertNil(navigation.searchRequest)
        XCTAssertNil(keyboard.focusRequest)
        XCTAssertEqual(keyboard.selectedID, "first")
        navigation.invalidate()
        keyboard.invalidatePendingFocus()
        XCTAssertEqual(changes, active + 2)
    }

    func testExplicitInvalidationCancelsRapidAwayAndBack() {
        let model = fixture().model
        let navigation = SeatNavigation()
        XCTAssertTrue(navigation.requestSearch(model: model))
        navigation.invalidate()
        model.page = "home"
        model.page = "library"
        XCTAssertFalse(navigation.consumeSearchRequest(model: model))
        XCTAssertNil(navigation.searchRequest)
    }

    func testSearchRecommendationBatchFollowsVisitAndResetsForNewSearch() throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        model.items = try (0..<32).map { try item("row-\($0)") }
        XCTAssertTrue(navigation.requestSearch(model: model))
        let first = model.searchPresentation().items
        let firstVisit = model.searchVisitID
        XCTAssertEqual(first.count, 24)
        model.advanceSearchRecommendations()
        let next = model.searchPresentation().items
        let nextVisit = model.searchVisitID
        XCTAssertNotEqual(firstVisit, nextVisit)
        XCTAssertEqual(next.first?.id, "row-24")
        XCTAssertEqual(Set(next.map(\.id)).count, 24)

        model.editSearchDraft("草稿")
        model.showDetail(try XCTUnwrap(next.first))
        model.advanceSearchRecommendations()
        model.navigateBack()
        XCTAssertEqual(model.searchDraft, "草稿")
        XCTAssertEqual(model.searchPresentation().items, next)
        XCTAssertEqual(model.searchVisitID, nextVisit)
        model.navigate(to: "searchServer")
        XCTAssertEqual(model.searchRecommendationOffset, 0)
        model.navigateBack()
        XCTAssertEqual(model.searchPresentation().items, next)
        XCTAssertEqual(model.searchVisitID, nextVisit)

        model.editSearchDraft("")
        XCTAssertEqual(model.searchPresentation().items, first)
        XCTAssertNotEqual(model.searchVisitID, firstVisit)
        XCTAssertNotEqual(model.searchVisitID, nextVisit)
        model.advanceSearchRecommendations()
        model.editSearchDraft("影片")
        XCTAssertTrue(model.submitSearchDraft())
        model.editSearchDraft("")
        XCTAssertEqual(model.searchPresentation().items, first)
        XCTAssertNotEqual(model.searchVisitID, firstVisit)
        XCTAssertNotEqual(model.searchVisitID, nextVisit)
        model.advanceSearchRecommendations()
        let resumedVisit = model.searchVisitID
        model.cancelSearch()
        XCTAssertEqual(model.page, "home")
        XCTAssertEqual(model.searchRecommendationOffset, 0)
        model.navigateForward()
        XCTAssertEqual(model.searchPresentation().items, next)
        XCTAssertEqual(model.searchVisitID, resumedVisit)
        model.cancelSearch()
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertEqual(model.searchPresentation().items, first)
        XCTAssertNotEqual(model.searchVisitID, firstVisit)
        XCTAssertNotEqual(model.searchVisitID, nextVisit)
        model.advanceSearchRecommendations()
        model.libraries = [MediaLibrary(id: "other", name: "其他")]
        XCTAssertEqual(model.searchRecommendationOffset, 0)
        XCTAssertTrue(model.searchPresentation().items.isEmpty)
    }

    func testSearchScrollMemoryEvictsOldBatchesWithoutLosingOtherBrowsePositions() {
        let memory = BrowseScrollMemory()
        memory.record(353, for: "library")
        memory.record(24, for: "search|oldest")
        memory.record(31, for: "search|recent")
        for number in 0..<(BrowseHistory.capacity + 1) * 2 {
            memory.record(CGFloat(number), for: "search|\(number)")
            memory.record(73, for: "search|recent")
        }
        XCTAssertNil(memory.position(for: "search|oldest"))
        XCTAssertEqual(memory.position(for: "search|recent"), 73)
        XCTAssertEqual(memory.position(for: "library"), 353)
    }

    func testTypingDraftDoesNotRepublishTheLibraryOrRebuildCommittedResults() throws {
        let model = fixture().model
        let navigation = SeatNavigation()
        XCTAssertTrue(navigation.requestSearch(model: model))
        model.editSearchDraft("影片")
        XCTAssertTrue(model.submitSearchDraft())
        let batch = model.searchPresentation()
        var globalChanges = 0
        let token = model.objectWillChange.sink { globalChanges += 1 }
        defer { token.cancel() }
        for draft in ["新", "新电", "新电影", "新电"] {
            model.editSearchDraft(draft)
            XCTAssertEqual(model.searchDraft, draft)
            XCTAssertEqual(model.searchTerm, "影片")
            XCTAssertTrue(model.searchPresentation() === batch)
        }
        XCTAssertEqual(globalChanges, 0)
        XCTAssertTrue(model.submitSearchDraft())
        XCTAssertGreaterThan(globalChanges, 0)
        XCTAssertEqual(model.searchTerm, "新电")
    }

    func testSubmittedSearchReusesRowsAndGroupsUntilActualSourceChanges() throws {
        let model = fixture().model
        model.items = try [item("first", name: "蓝色星球"), item("second", name: "月球")]
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.editSearchDraft("蓝色")
        XCTAssertTrue(model.submitSearchDraft())
        let submitted = model.searchPresentation()
        XCTAssertFalse(submitted.isPreparing)
        XCTAssertEqual(submitted.groups.first?.items.map(\.id), ["first"])
        for draft in ["草", "草稿", "草稿一", "  "] {
            model.editSearchDraft(draft)
            XCTAssertTrue(model.searchPresentation() === submitted)
        }
        model.items[0].name = "木星"
        let none = model.searchPresentation()
        XCTAssertFalse(none === submitted)
        XCTAssertTrue(none.items.isEmpty && none.groups.isEmpty)
        model.editSearchDraft("未提交")
        XCTAssertTrue(model.searchPresentation() === none)
        model.items[1].name = "蓝色月球"
        XCTAssertEqual(model.searchPresentation().items.map(\.id), ["second"])
        model.editSearchDraft("")
        XCTAssertEqual(model.searchPresentation().items.count, 2)
    }

    func testLargeSearchRejectsCancelledSupersededAndRevokedResults() async throws {
        let fixture = fixture()
        let model = fixture.model
        let seed = try item("初始", name: "Ｂｌｕｅ 星球")
        model.items = (0..<2_048).map { n in
            var row = seed
            row.id = "row-\(n)"
            return row
        }
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.editSearchDraft("blue")
        XCTAssertTrue(model.submitSearchDraft())
        let active = try XCTUnwrap(model.searchPresentation().pendingID)
        model.editSearchDraft("新的草稿")
        XCTAssertEqual(model.searchPresentation().pendingID, active)

        let cancelled = Task { await model.prepareSearch(active) }
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(model.searchPresentation().pendingID, active)
        let previous = Task { await model.prepareSearch(active) }
        await Task.yield()
        model.searchTerm = "没有的词"
        let missing = try XCTUnwrap(model.searchPresentation().pendingID)
        XCTAssertNotEqual(active, missing)
        await previous.value
        XCTAssertEqual(model.searchPresentation().pendingID, missing)
        await model.prepareSearch(missing)
        let empty = model.searchPresentation()
        XCTAssertFalse(empty.isPreparing)
        XCTAssertTrue(empty.items.isEmpty)

        model.searchTerm = "星球 blue"
        let priorPage = try XCTUnwrap(model.searchPresentation().pendingID)
        model.items[0].name = "晚到的修订"
        await model.prepareSearch(priorPage)
        let latest = try XCTUnwrap(model.searchPresentation().pendingID)
        XCTAssertNotEqual(priorPage, latest)
        await model.prepareSearch(latest)
        let matches = model.searchPresentation()
        XCTAssertFalse(matches.isPreparing)
        XCTAssertEqual(matches.items.count, model.items.count - 1)
        XCTAssertEqual(matches.groups.first?.items.first?.id, "row-1")
        model.editSearchDraft("不提交")
        XCTAssertTrue(model.searchPresentation() === matches)
        model.searchTerm = "月球"
        let stale = try XCTUnwrap(model.searchPresentation().pendingID)
        model.libraries = [MediaLibrary(id: "other", name: "其他")]
        await model.prepareSearch(stale)
        XCTAssertFalse(model.searchPresentation().isPreparing)
        XCTAssertTrue(model.searchPresentation().items.isEmpty)
        XCTAssertEqual(fixture.credentials.readCount, 0)
        await model.shutdown()
    }

    func testAppendingSearchPagesPreservesMatchesButReplacingOrRevokingDoesNot() async throws {
        let model = fixture().model
        let seed = try item("seed", name: "星球")
        model.items = (0..<1_024).map { n in
            var row = seed
            row.id = "item-\(n)"
            return row
        }
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.searchTerm = "星球"
        let id = try XCTUnwrap(model.searchPresentation().pendingID)
        await model.prepareSearch(id)
        let first = model.searchPresentation()
        XCTAssertEqual(first.items.count, 1_024)
        model.items.append(try item("page2", name: "星球续篇"))
        let second = model.searchPresentation()
        XCTAssertTrue(second.isPreparing)
        XCTAssertEqual(second.items, first.items)
        XCTAssertEqual(second.groups.first?.items, first.items)
        model.items.append(try item("page3", name: "星球前传"))
        let third = model.searchPresentation()
        let completedRows = model.items
        model.items = completedRows
        XCTAssertEqual(model.searchPresentation().pendingID, third.pendingID)
        XCTAssertEqual(model.searchPresentation().items.count, first.items.count)
        XCTAssertTrue(third.isPreparing)
        XCTAssertEqual(third.items, first.items)
        await model.prepareSearch(second.pendingID)
        XCTAssertEqual(model.searchPresentation().pendingID, third.pendingID)
        await model.prepareSearch(third.pendingID)
        XCTAssertEqual(model.searchPresentation().items.count, 1_026)
        var revision = model.items
        revision[0].name = "其他名称"
        revision.append(try item("changed", name: "星球"))
        model.items = revision
        let replaced = model.searchPresentation()
        XCTAssertTrue(replaced.isPreparing)
        XCTAssertTrue(replaced.items.isEmpty)
        await model.prepareSearch(replaced.pendingID)
        XCTAssertEqual(model.searchPresentation().items.count, 1_026)
        model.items.append(try item("page5"))
        XCTAssertFalse(model.searchPresentation().items.isEmpty)
        model.libraries = []
        XCTAssertTrue(model.searchPresentation().items.isEmpty)
        await model.shutdown()
    }

    func testLargeLibraryListPreparationTracksFiltersEvenWhenQueryDoesNotChange() async throws {
        let model = fixture().model
        let seed = try item("初始", name: "星球")
        model.items = (0..<1_200).map { n in
            var row = seed
            row.id = "row-\(n)"
            row.productionYear = n.isMultiple(of: 2) ? 2026 : 2025
            return row
        }
        model.navigate(to: "library")
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        XCTAssertFalse(model.searchPresentation().isPreparing, "Existing library rows need no extra sort")
        model.searchTerm = "星球"
        let allYears = try XCTUnwrap(model.searchPresentation().pendingID)
        model.filterYear = 2026
        let thisYear = try XCTUnwrap(model.searchPresentation().pendingID)
        XCTAssertNotEqual(thisYear, allYears)
        await model.prepareSearch(allYears)
        XCTAssertEqual(model.searchPresentation().pendingID, thisYear)
        await model.prepareSearch(thisYear)
        let filtered = model.searchPresentation()
        XCTAssertEqual(filtered.items.count, 600)
        XCTAssertTrue(filtered.items.allSatisfy { $0.productionYear == 2026 })
        model.filterYear = 2025
        XCTAssertTrue(model.searchPresentation().isPreparing)
        model.editSearchDraft("")
        XCTAssertFalse(model.searchPresentation().isPreparing)
        XCTAssertEqual(model.searchPresentation().items, model.displayedItems)
        await model.shutdown()
    }

    private func fixture() -> (model: ApplicationModel, credentials: NavigationCredentialSpy) {
        let connection = ServerConnection(kind: .emby, name: "合成 NAS", baseURL: URL(string: "https://navigation.invalid")!,
            serverID: "server", userID: "user", username: "fixture", libraryIDs: ["movies", "other"])
        var saved = SavedApplication()
        saved.connections = [connection]
        saved.selectedID = connection.id
        let credentials = NavigationCredentialSpy()
        let model = ApplicationModel(storage: NavigationMemoryStorage(saved), credentials: credentials.access,
            subtitleArchive: SubtitleArchive(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("seat-navigation-unused-\(UUID().uuidString)")))
        model.libraries = [MediaLibrary(id: "movies", name: "电影"), MediaLibrary(id: "other", name: "其他")]
        model.selectedLibraryID = "movies"
        return (model, credentials)
    }

    private func item(_ id: String, name: String = "合成影片", year: Int = 2026,
                      favorite: Bool = true, date: String? = nil) throws -> MediaItem {
        var object: [String: Any] = ["Id": id, "Name": name, "Type": "Movie", "ProductionYear": year,
            "Genres": ["Drama"], "UserData": ["Played": false, "IsFavorite": favorite, "PlaybackPositionTicks": 0]]
        if let date { object["DateCreated"] = date }
        return try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

private final class NavigationMemoryStorage: ApplicationPersisting {
    private var value: SavedApplication
    init(_ value: SavedApplication) { self.value = value }
    func load() throws -> SavedApplication { value }
    func save(_ data: SavedApplication) throws { value = data }
}

private final class NavigationCredentialSpy {
    var readCount = 0
    var access: CredentialAccess {
        CredentialAccess(read: { [self] _ in
            readCount += 1
            throw CredentialStoreError.notFound
        }, save: { _, _ in XCTFail("Search must not store credentials") },
           remove: { _ in XCTFail("Search must not remove credentials") })
    }
}
