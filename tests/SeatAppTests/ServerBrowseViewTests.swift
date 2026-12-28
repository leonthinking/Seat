import AppKit
import SwiftUI
import XCTest
import SeatCore
@testable import SeatApp

/// Exercises the real route, transport and native clip view using only synthetic
/// connections. A model count alone cannot prove that the grid exposes its tail.
@MainActor
final class ServerBrowseViewTests: XCTestCase {
    func testSeriesGridCombinesOnlyUnambiguousExplicitSeasonsFromOneLibrary() throws {
        func entry(_ id: String, _ name: String) throws -> MediaItem {
            let data = try JSONSerialization.data(withJSONObject: ["Id": id, "Name": name, "Type": "Series"])
            return try JSONDecoder().decode(MediaItem.self, from: data)
        }
        let first = try entry("s1", "合成24 第 1 季")
        let third = try entry("s3", "合成24 第3季")
        let tenth = try entry("s10", "合成24 第 10 季")
        let extra = try entry("special", "合成24 特别篇")
        let rows = [tenth, extra, third, first]
        let origins = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, Set(["source"])) })
        let grid = SeriesPosterGrid(items: rows, libraryIDs: origins)
        XCTAssertEqual(grid.posters.map(\.id), ["s10", "special"], "Use the first sorted position, not an invented season")
        let choices = try XCTUnwrap(grid.seasonsByPosterID["s10"])
        XCTAssertEqual(choices.title, "合成24")
        XCTAssertEqual(choices.choices.map(\.item), [first, third, tenth])
        let prefix = String(repeating: "长剧名", count: 25)
        let long = try [1, 3].map { try entry("s\($0)", prefix + " 第 \($0) 季") }
        let longGroup = try XCTUnwrap(SeriesPosterGrid(items: long, libraryIDs: origins).seasonsByPosterID["s1"])
        XCTAssertEqual(longGroup.choices.map(\.label), ["第 1 季", "第 3 季"])
        let duplicate = [first, try entry("s1", "合成24 第3季")]
        XCTAssertEqual(SeriesPosterGrid(items: duplicate, libraryIDs: origins).posters, duplicate)
        for source: Set<String> in [[], ["other"], ["source", "other"]] {
            var conflicting = origins
            conflicting[third.id] = source
            XCTAssertEqual(SeriesPosterGrid(items: rows, libraryIDs: conflicting).posters, rows)
        }
        for collision in ["合成24", "合成24 第 03 季"] {
            let expanded = rows + [try entry("collision", collision)]
            let all = origins.merging(["collision": ["source"]]) { a, _ in a }
            XCTAssertEqual(SeriesPosterGrid(items: expanded, libraryIDs: all).posters, expanded)
        }
        for name in ["合成24 第 0 季", "合成24 第 -1 季", "合成24 第二季", "合成24 第 2 季 下", "合成24 2", "合成 24 第 2 季"] {
            let pair = [first, try entry("s3", name)]
            XCTAssertEqual(SeriesPosterGrid(items: pair, libraryIDs: origins).posters, pair)
        }
    }

    func testSeriesCatalogTracksAmbiguousOriginsBeforeCrossLibraryDeduplication() async throws {
        let fixture = makeFixture(countPerLibrary: 0)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let first = ["Type": "Series", "Id": "one", "Name": "合成 第 1 季", "ParentId": "folder"]
        let second = ["Type": "Series", "Id": "two", "Name": "合成 第 2 季", "ParentId": "folder"]
        let other = ["Type": "Series", "Id": "other", "Name": "另一部 第 1 季", "ParentId": "folder"]
        let last = ["Type": "Series", "Id": "last", "Name": "另一部 第 2 季", "ParentId": "folder"]
        func serve(duplicate: [String: String]?) {
            ServerBrowseViewProtocol.handler = { request in
                if request.url!.path.hasSuffix("/Items") {
                    let parent = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                        .first { $0.name == "ParentId" }?.value
                    let items = parent == "movies" ? [first, second, other] : [duplicate, last].compactMap { $0 }
                    return .init(body: ["Items": items, "StartIndex": 0, "TotalRecordCount": items.count])
                }
                if duplicate == nil, request.url!.path.hasSuffix("/Views") {
                    return .init(body: ["Items": [["Id": "movies", "Name": "已授权"]]])
                }
                return fixture.server.reply(to: request)
            }
        }
        for duplicate in [first, ["Id": "one", "Type": "Movie"], ["Id": "one"]] {
            serve(duplicate: duplicate)
            if model.page == "series" { model.refreshServerBrowse() }
            else { model.navigate(to: "series") }
            try await waitUntil("Both selected libraries have returned the shared ID") { model.serverBrowseComplete }
            let original = try XCTUnwrap(model.seriesPosterGrid)
            XCTAssertEqual(model.serverBrowseCatalogItems.count, 4, "Keep ordinary cross-library ID deduplication")
            XCTAssertEqual(original.posters.map(\.id), model.browseItems(for: .series).map(\.id))
            XCTAssertTrue(original.seasonsByPosterID.isEmpty, "A second origin is ambiguous even for \(duplicate)")
        }
        serve(duplicate: nil)
        model.refreshServerBrowse()
        XCTAssertNil(model.seriesPosterGrid)
        try await waitUntil("Refreshing after a narrower Views response drops old origins") { model.serverBrowseComplete }
        let refreshed = try XCTUnwrap(model.seriesPosterGrid)
        XCTAssertEqual(model.serverBrowseLibraryIDs, ["movies"])
        XCTAssertEqual(refreshed.seasonsByPosterID["one"]?.choices.map(\.id), ["one", "two"])
        XCTAssertEqual(Set(refreshed.posters.map(\.id)), ["one", "other"])
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
    }

    func testSeasonPopoverUsesRealDetailIDsAndLeavesSearchAndYearOrderUngrouped() async throws {
        let fixture = makeFixture(countPerLibrary: 0)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let numbers = [1, 3, 5, 6, 7, 8, 9, 10]
        let series: [[String: Any]] = numbers.map { number in
            ["Id": "s\(number)", "Name": "合成24 第 \(number) 季", "Type": "Series", "ProductionYear": 2000 + number,
             "UserData": ["Played": [3, 5].contains(number), "IsFavorite": [1, 5].contains(number)]]
        }
        ServerBrowseViewProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/Items") {
                let first = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                    .contains { $0.name == "ParentId" && $0.value == "movies" } == true
                let items = first ? series : []
                return .init(body: ["Items": items, "StartIndex": 0, "TotalRecordCount": items.count], delay: first ? 0.02 : 0.25)
            }
            if path.hasSuffix("/Items/s3") { return .init(body: series[1]) }
            if path.hasPrefix("/Shows/s3/") { return .init(body: ["Items": [], "TotalRecordCount": 0]) }
            return fixture.server.reply(to: request)
        }
        let (view, close) = openAccessibleWindow(model, size: NSSize(width: 930, height: 650))
        defer { close() }
        model.navigate(to: "series")
        try await waitUntil("The first result cannot speak for every library") { !model.serverBrowseCatalogItems.isEmpty }
        XCTAssertNil(model.seriesPosterGrid)
        try await waitUntil("All authorized libraries complete") { model.serverBrowseComplete }
        try await settle(view)
        let grid = try XCTUnwrap(model.seriesPosterGrid)
        XCTAssertEqual(grid.posters.count, 1)
        XCTAssertEqual(model.browseItems(for: .series).count, numbers.count)
        XCTAssertEqual(grid.id, model.seriesPosterGrid?.id)
        XCTAssertGreaterThan(view.bounds.width, 800)
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        try press("series-seasons-s1", in: view)
        func choice(_ id: String) -> NSObject? {
            let key = DetailSourceKey(kind: "server-series", itemID: id).id
            return NSApp.windows.filter { $0.isVisible && !before.contains(ObjectIdentifier($0)) }
                .compactMap(\.contentView).compactMap { browseControl("detail-entry-\(key)", in: $0) }.first
        }
        try await waitUntil("The season picker must expose each separate server title") { choice("s3") != nil }
        let group = try XCTUnwrap(browseControl("series-seasons-s1", in: view))
        XCTAssertEqual((group as AnyObject).accessibilityLabel?(), "为合成24选择季，共 8 季")
        for number in numbers {
            let row = try XCTUnwrap(choice("s\(number)"))
            let suffix = [1: "，已收藏", 3: "，已看", 5: "，已收藏，已看"][number] ?? ""
            XCTAssertEqual((row as AnyObject).accessibilityLabel?(), "查看 合成24 第 \(number) 季，\(2000 + number) 年 详情" + suffix)
        }
        XCTAssertNil(choice("s2"))
        let finalChoice = try XCTUnwrap(choice("s10"))
        let lastFrame = (finalChoice as AnyObject).accessibilityFrame?() ?? .zero
        let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) && $0.frame.intersects(lastFrame) })
        XCTAssertTrue(panel.frame.contains(lastFrame), "Eight season choices should fit without scrolling")
        let button = try XCTUnwrap(choice("s3"))
        XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
        try await waitUntil("Season 3 must navigate to its own real detail") { model.detail?.id == "s3" && !model.detailLoading }
        XCTAssertNil(model.player)
        model.navigateBack()
        try await settle(view)
        XCTAssertNil(choice("s3"))
        XCTAssertEqual(model.page, "series")
        XCTAssertEqual(model.seriesPosterGrid?.posters.count, 1)
        try press("series-seasons-s1", in: view)
        try await waitUntil("The picker can be reopened after return") { choice("s3") != nil }
        try press("browse-display-mode", in: view)
        try await settle(view)
        XCTAssertNil(choice("s3"), "Switching to rows must dismiss the poster picker")
        XCTAssertNil(browseControl("series-seasons-s1", in: view))
        for id in ["s1", "s3", "s5"] {
            let key = DetailSourceKey(kind: "server-series", itemID: id).id
            XCTAssertNotNil(browseControl("detail-entry-\(key)", in: view))
        }
        try press("browse-display-mode", in: view)
        try await settle(view)
        XCTAssertNotNil(browseControl("series-seasons-s1", in: view))
        XCTAssertNil(choice("s3"))
        model.navigate(to: "searchList")
        model.searchTerm = "合成24"
        try await settle(view)
        XCTAssertNil(model.seriesPosterGrid)
        XCTAssertEqual(model.seriesListGrid?.id, grid.id, "The covered list must keep the same grouped posters")
        XCTAssertNil(browseControl("series-seasons-s1", in: view))
        let resultKey = DetailSourceKey(kind: "search", itemID: "s1").id
        XCTAssertNotNil(browseControl("detail-entry-\(resultKey)", in: view))
        XCTAssertEqual(model.searchResults().map(\.id), numbers.map { "s\($0)" })
        model.navigateBack()
        try await settle(view)
        try press("series-seasons-s1", in: view)
        try await waitUntil("A fresh picker is mounted on the restored page") { choice("s3") != nil }
        model.setTypeSort(.yearDescending, for: .series)
        try await settle(view)
        XCTAssertNil(choice("s3"), "Chronological order cannot inherit a picker from poster groups")
        XCTAssertNil(model.seriesPosterGrid)
        XCTAssertEqual(model.browseItems(for: .series).map(\.id), numbers.reversed().map { "s\($0)" })
        model.setTypeSort(.nameDescending, for: .series)
        XCTAssertEqual(model.seriesPosterGrid?.posters.map(\.id), ["s10"])
        model.refreshServerBrowse()
        XCTAssertNil(model.seriesPosterGrid)
        try await waitUntil("A refreshed grid must not reuse the old picker") { model.serverBrowseComplete }
        XCTAssertNotEqual(model.seriesPosterGrid?.id, grid.id)
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
    }

    private func enableAccessibilityTree() -> () -> Void {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let wasEnabled = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        return { app.accessibilitySetValue(wasEnabled, forAttribute: attribute) }
    }

    private func openAccessibleWindow(_ model: ApplicationModel, size: NSSize = NSSize(width: 1180, height: 740),
                                      libraryKeyboard: LibraryKeyboardNavigation? = nil,
                                      sidebarReport: (([String: CGRect]) -> Void)? = nil) -> (NSView, () -> Void) {
        let restore = enableAccessibilityTree()
        let host = makeHost(model, titled: true, libraryKeyboard: libraryKeyboard, sidebarReport: sidebarReport)
        host.window.setContentSize(size)
        host.window.center()
        host.window.orderFront(nil)
        return (host.controller.view, {
            host.window.contentViewController = nil
            host.window.close()
            restore()
        })
    }

    private func press(_ id: String, in view: NSView) throws {
        let button = try XCTUnwrap(browseControl(id, in: view), id)
        XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true, id)
    }

    private func browseControl(_ id: String, in node: NSObject, byLabel: Bool = false) -> NSObject? {
        let keys = byLabel ? ["accessibilityLabel", "accessibilityTitle"] : ["accessibilityIdentifier"]
        if node.responds(to: NSSelectorFromString("accessibilityPerformPress")) {
            for key in keys where node.responds(to: NSSelectorFromString(key)) {
                let value = node.value(forKey: key)
                if ((value as? NSAttributedString)?.string ?? value as? String) == id { return node }
            }
        }
        guard node.responds(to: NSSelectorFromString("accessibilityChildren")),
              let children = node.value(forKey: "accessibilityChildren") as? [NSObject] else { return nil }
        return children.lazy.compactMap { self.browseControl(id, in: $0, byLabel: byLabel) }.first
    }

    func testColdLibraryReservesTheGridAndSidebarRowsBeforeDiscovery() async throws {
        let fixture = makeFixture(countPerLibrary: 4)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        model.saved.connections[0].libraryIDs = ["movies", "series"]
        model.page = "library"
        var sidebar: [String: CGRect] = [:]
        let host = makeHost(model, sidebarReport: { sidebar = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        let firstFrame = try gridFrame("library-grid-loading", in: view)
        let sourceOrigin = try XCTUnwrap(sidebar["source-header"]).minY
        XCTAssertGreaterThan(firstFrame.height, 150)
        XCTAssertNotNil(sidebar["libraries-header"])
        XCTAssertNil(sidebar["library-selection-movies"], "Placeholder rows must not be navigation destinations")
        fixture.server.configure(delay: 0.3)
        model.refresh()
        try await waitUntil("Views should finish before the first catalog page") { !model.libraries.isEmpty }
        try await settle(view)
        let afterViews = try gridFrame("library-grid-loading", in: view)
        XCTAssertEqual(try XCTUnwrap(sidebar["source-header"]).minY, sourceOrigin, accuracy: 1)
        XCTAssertEqual(afterViews.minY, firstFrame.minY, accuracy: 2)
        try await waitUntil("The catalog should replace its reserved grid") { model.catalogComplete }
        try await settle(view)
        XCTAssertEqual(try gridFrame("library-results-grid", in: view).minY, firstFrame.minY, accuracy: 2)
        XCTAssertNil(probe(in: view, identifier: "library-grid-loading"))
    }

    func testServerBrowseAndSearchKeepFirstGridOriginThroughPagination() async throws {
        let fixture = makeFixture(countPerLibrary: 18)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        let view = host.controller.view
        fixture.server.configure(delay: 0.26)
        for route in ["movies", "continuing", "favorites", "searchServer"] {
            model.searchTerm = route == "searchServer" ? "合成内容" : ""
            model.navigate(to: route)
            try await settle(view)
            let loadingID = route == "searchServer" ? "search-grid-loading" : "server-browse-state-\(route)-loading"
            let readyID = route == "searchServer" ? "search-results-grid" : "server-browse-grid-\(route)"
            let skeleton = try gridFrame(loadingID, in: view)
            XCTAssertGreaterThan(skeleton.height, 150)
            try await waitUntil("The first page must leave another request in flight") {
                model.serverBrowseLoading && !(route == "continuing" ? model.serverContinuingItems : model.serverBrowseCatalogItems).isEmpty
            }
            try await settle(view)
            let partial = try gridFrame(readyID, in: view)
            XCTAssertEqual(partial.minY, skeleton.minY, accuracy: 2, route)
            XCTAssertNil(probe(in: view, identifier: loadingID), "Real results stay visible while later pages load")
            try await waitUntil("All pages should finish") { model.serverBrowseComplete }
            try await settle(view)
            XCTAssertEqual(try gridFrame(readyID, in: view).minY, partial.minY, accuracy: 1, route)
        }
    }

    func testLibrarySearchRecommendationsReserveTheirGridBeforeTheFirstRequest() async throws {
        let fixture = makeFixture(countPerLibrary: 4)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        model.navigate(to: "searchLibrary")
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        let skeleton = try gridFrame("search-grid-loading", in: view)
        XCTAssertNil(probe(in: view, identifier: "search-complete-empty"))
        try await loadHome(model)
        try await settle(view)
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertEqual(try gridFrame("search-results-grid", in: view).minY, skeleton.minY, accuracy: 1)
        XCTAssertNil(probe(in: view, identifier: "search-grid-loading"))
    }

    func testKnownEmptyLibrarySelectionImmediatelyShowsTerminalStates() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        model.saved.connections[0].libraryIDs = []
        fixture.server.configure(delay: 0.8)
        model.page = "library"
        var sidebar: [String: CGRect] = [:]
        let host = makeHost(model, sidebarReport: { sidebar = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        XCTAssertNil(probe(in: view, identifier: "library-grid-loading"))
        XCTAssertNotNil(sidebar["libraries-header"])
        XCTAssertNotNil(sidebar["choose-libraries"])
        for route in ["searchLibrary", "searchServer", "continuing"] {
            model.navigate(to: route)
            try await settle(view)
            if route == "continuing" {
                try assertRenderedState("empty", route: route, in: view)
                XCTAssertNil(probe(in: view, identifier: "server-browse-state-continuing-loading"))
            } else {
                XCTAssertNotNil(probe(in: view, identifier: "search-complete-empty"))
                XCTAssertNil(probe(in: view, identifier: "search-grid-loading"))
            }
        }
        await model.shutdown()
    }

    private func gridFrame(_ identifier: String, in root: NSView) throws -> CGRect {
        let anchor = try XCTUnwrap(probe(in: root, identifier: identifier), identifier)
        return anchor.convert(anchor.bounds, to: try XCTUnwrap(anchor.enclosingScrollView?.documentView))
    }

    func testServerBrowseRoutesRenderAllAuthorizedItemsPastHomeRailLimits() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        model.query = "a query matching none of the synthetic titles"
        model.filterYear = 1901
        model.filterGenre = "不存在的类型"
        model.watchFilter = .watched
        model.favoritesOnly = true
        model.sortOrder = .yearDescending
        let selectedLibraryID = model.selectedLibraryID
        XCTAssertTrue(model.displayedItems.isEmpty, "The fixture must have genuinely restrictive library filters")
        XCTAssertFalse(model.applicationPreferences.showRecentlyAdded)

        for route in ["recent", "continuing", "movies", "series", "other", "favorites"] {
            model.page = route
            try await waitUntil("The \(route) server feed should finish") { model.serverBrowseComplete && !model.serverBrowseLoading }
            try await settle(host.controller.view)
            let items = routeItems(model, route: route)
            XCTAssertEqual(Set(items.map(\.id)), fixture.server.expectedIDs(route: route),
                           "Each route must render the selected server's whole authorized collection")
            XCTAssertGreaterThan(items.count, 20, "This must exercise content beyond both original home rails")
            if route == "favorites" {
                XCTAssertNotNil(probe(in: host.controller.view, identifier: "favorites-heading-电影"))
                XCTAssertEqual(items.count, Set(items.map(\.id)).count)
            }
            let last = try XCTUnwrap(items.last)
            let scroll = try XCTUnwrap(routeScroll(in: host.controller.view, route: route))
            try await assertTailVisible(last.id, route: route, scroll: scroll, in: host.controller.view)
            XCTAssertEqual(model.selectedLibraryID, selectedLibraryID)
            XCTAssertEqual(model.query, "a query matching none of the synthetic titles")
            XCTAssertEqual(model.filterYear, 1901)
            XCTAssertEqual(model.filterGenre, "不存在的类型")
            XCTAssertEqual(model.watchFilter, .watched)
            XCTAssertTrue(model.favoritesOnly)
            XCTAssertEqual(model.sortOrder, .yearDescending)
            XCTAssertTrue(model.displayedItems.isEmpty, "A server route must not clear the library's saved filters")
        }
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testLibrarySidebarRestoresEachLibraryBeforeDiscoveryAndSwapsOnlyAfterLastPage() async throws {
        try await checkLibraryRestart(offline: false)
    }

    func testLibrarySidebarKeepsLastSelectionThroughOfflineDiscoveryAndManualRetry() async throws {
        try await checkLibraryRestart(offline: true)
    }

    func testRetainedLibraryGridRoutesNativeArrowKeysAfterDetailReturn() async throws {
        let fixture = makeFixture(countPerLibrary: 6)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let keyboard = LibraryKeyboardNavigation()
        let (view, close) = openAccessibleWindow(model, libraryKeyboard: keyboard)
        defer { close() }
        let window = try XCTUnwrap(view.window)
        window.makeKeyAndOrderFront(nil)
        try await settle(view)
        try press("sidebar-library-movies", in: view)
        try await waitUntil("The movie grid must be ready") {
            model.page == "library" && model.catalogComplete && model.libraryGridItems.count == 6
        }
        try await settle(view)
        let scope = try XCTUnwrap(keyboard.currentScope)
        let ids = model.libraryGridItems.map(\.id)
        let opened = try XCTUnwrap(ids.dropFirst().first)
        let following = try XCTUnwrap(ids.dropFirst(2).first)
        let series = Set(model.libraryGridItems.filter { $0.type == "Series" }.map(\.id))
        ServerBrowseViewProtocol.handler = { [server = fixture.server] request in
            if let path = request.url?.path, series.contains(where: {
                path == "/Shows/\($0)/Seasons" || path == "/Shows/\($0)/Episodes"
            }) {
                return .init(body: ["Items": [], "TotalRecordCount": 0])
            }
            return server.reply(to: request)
        }
        func key(_ text: String, code: UInt16) throws {
            let flags: NSEvent.ModifierFlags = code == 36 ? [] : [.function, .numericPad]
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }

        // Give only the first card focus through the model. From here the
        // native window must deliver each event to the currently focused card.
        keyboard.move(delta: 0, ids: ids, scope: scope)
        try await settle(view)
        XCTAssertNil(keyboard.focusRequest)
        try key("\u{f703}", code: 124)
        try await settle(view)
        XCTAssertEqual(keyboard.selectedID, opened)
        try key("\r", code: 36)
        try await waitUntil("Return should open the highlighted item") {
            model.detail?.id == opened && !model.detailLoading && !model.seriesLoading
        }
        XCTAssertNil(model.seriesError)
        XCTAssertNil(model.errorMessage)
        try await settle(view)
        try press("toolbar-back", in: view)
        try await waitUntil("Back should restore the library") { model.detail == nil && model.page == "library" }
        // Return focus is deferred until the scroll position has settled.
        try await settle(view)
        try await settle(view)
        XCTAssertEqual(keyboard.selectedID, opened)
        try key("\u{f703}", code: 124)
        try await settle(view)
        XCTAssertEqual(keyboard.selectedID, following)
        XCTAssertNil(keyboard.focusRequest)
        try key(" ", code: 49)
        try await waitUntil("Space should open the next item after returning") {
            model.detail?.id == following && !model.detailLoading && !model.seriesLoading
        }
        XCTAssertNil(model.seriesError)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
        await model.shutdown()
    }

    func testLibrarySidebarKeepsKeyboardSelectionWhenDiscoveryConfirmsThePreviewedLibrary() async throws {
        try await checkLibraryRestart(offline: false, keyboard: LibraryKeyboardNavigation())
    }

    func testHomeLibraryTileOpensItsCachedGridBeforeDiscovery() async throws {
        try await checkLibraryRestart(offline: false, openFromHome: true)
    }

    private func checkLibraryRestart(offline: Bool, keyboard: LibraryKeyboardNavigation? = nil,
                                     openFromHome: Bool = false) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatLibraryWindow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try ApplicationStorage(directory: directory)
        try storage.save(viewProfile())
        let seedCount = keyboard == nil ? 2 : 3
        let first = makeFixture(countPerLibrary: seedCount, storage: storage)
        defer { first.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        try await loadHome(first.model)
        for id in ["movies", "series", "movies"] {
            first.model.navigate(to: "library", libraryID: id)
            try await waitUntil("Prime the complete \(id) library") {
                first.model.homeContentReady && first.model.catalogComplete && first.model.selectedLibraryID == id
            }
            XCTAssertEqual(Set(first.model.items.map(\.id)), Set((0..<seedCount).map { "\(id)-\($0)" }))
        }
        await first.model.shutdown()

        // Fifteen items fit on a server page. A different sixteen-item response
        // lets us detect an early partial update even if the count is hidden.
        let reopened = makeFixture(countPerLibrary: 16, storage: try ApplicationStorage(directory: directory))
        defer { reopened.session.invalidateAndCancel() }
        let model = reopened.model
        let views = DispatchQueue(label: "library.restart.views")
        let lastPage = DispatchQueue(label: "library.restart.tail")
        let discovery = XCTestExpectation(description: "Discovery is in flight")
        let tail = XCTestExpectation(description: "The new library is waiting for page two")
        discovery.assertForOverFulfill = false
        tail.assertForOverFulfill = false
        let online: (URLRequest) -> ServerBrowseViewProtocol.Reply = { request in
            if request.url?.path.hasSuffix("/Views") == true {
                var reply = reopened.server.reply(to: request)
                reply.deliveryQueue = views
                return reply
            }
            let reply = reopened.server.reply(to: request)
            guard request.url?.path.hasSuffix("/Items") == true,
                  var rows = reply.body["Items"] as? [[String: Any]],
                  let firstID = rows.first?["Id"] as? String else { return reply }
            var body = reply.body
            rows[0]["Id"] = "updated-" + firstID
            body["Items"] = rows
            let held = firstID == "series-15"
            if held { tail.fulfill() }
            return .init(body: body, deliveryQueue: held ? lastPage : .global())
        }
        ServerBrowseViewProtocol.handler = { request in
            if request.url?.path.hasSuffix("/Views") == true {
                discovery.fulfill()
                if offline { return .init(body: [:], status: 503, deliveryQueue: views) }
            }
            return online(request)
        }
        let (view, close) = openAccessibleWindow(model, libraryKeyboard: keyboard)
        defer { close() }
        func card(_ id: String) -> NSObject? {
            let key = DetailSourceKey(kind: "library", itemID: id).id
            return browseControl("detail-entry-\(key)", in: view)
        }
        func checkCached(_ id: String) throws {
            XCTAssertEqual(model.page, "library")
            let firstCard = try XCTUnwrap(card("\(id)-0"))
            XCTAssertTrue(try XCTUnwrap(view.window).frame.intersects((firstCard as AnyObject).accessibilityFrame?() ?? .zero))
            XCTAssertNotNil(card("\(id)-1"))
            XCTAssertNil(card(id == "movies" ? "series-0" : "movies-0"))
            XCTAssertNil(card("updated-\(id)-0"))
            XCTAssertNil(probe(in: view, identifier: "library-grid-loading"))
            XCTAssertNil(model.errorMessage)
            let labels = browseLabels(in: view, rejectProgress: true)
            XCTAssertFalse(labels.contains { $0.contains("正在读取") || $0.contains("正在刷新")
                || $0.contains("正在加载") || $0.contains("不完整") }, "\(labels)")
        }
        // Use the mounted grid's own scope, and require its actual card to
        // consume each focus request. Network delivery must never move focus.
        func moveRight(_ keyboard: LibraryKeyboardNavigation, to expected: String) async throws {
            XCTAssertNotNil(card(expected))
            let scope = try XCTUnwrap(keyboard.currentScope)
            keyboard.move(delta: 1, ids: model.libraryGridItems.map(\.id), scope: scope)
            XCTAssertEqual(keyboard.focusRequest?.itemID, expected)
            try await waitUntil("The visible library card consumes its focus request") {
                keyboard.focusRequest == nil && keyboard.selectedID == expected
            }
        }
        var cachedIDs: [String] = []
        try await withHeldDelivery(lastPage) {
            try await withHeldDelivery(views) {
                model.refresh()
                await fulfillment(of: [discovery], timeout: 5)
                try await settle(view)
                XCTAssertEqual(model.page, "home")
                if keyboard != nil || openFromHome { XCTAssertEqual(model.homeDisplayLibraryID, "movies") }
                XCTAssertNil(browseControl("sidebar-library-removed", in: view))
                if openFromHome {
                    XCTAssertNotNil(browseControl("home-library-movies", in: view))
                    XCTAssertNil(browseControl("home-library-removed", in: view))
                    let tile = try XCTUnwrap(browseControl("home-library-series", in: view))
                    XCTAssertTrue(try XCTUnwrap(view.window).frame.intersects((tile as AnyObject).accessibilityFrame?() ?? .zero))
                }
                let entry = openFromHome ? "home" : "sidebar"
                let route = openFromHome ? ["series"] : ["series", "movies", "series"]
                for id in route {
                    let start = ContinuousClock.now
                    try press("\(entry)-library-\(id)", in: view)
                    try await waitUntil("The correct library must appear before discovery returns") {
                        view.layoutSubtreeIfNeeded()
                        return card("\(id)-0") != nil
                    }
                    print("Cached library \(id) first card with Views held \(start.duration(to: .now))")
                    try await settle(view)
                    XCTAssertFalse(model.hasSearchableLibrary || model.hasSearchableServerFeed)
                    try checkCached(id)
                }
                if let keyboard {
                    cachedIDs = model.libraryGridItems.map(\.id)
                    XCTAssertEqual(cachedIDs.count, 3)
                    let scope = try XCTUnwrap(keyboard.currentScope)
                    keyboard.select(itemID: try XCTUnwrap(cachedIDs.first), ids: cachedIDs, scope: scope)
                    try await moveRight(keyboard, to: XCTUnwrap(cachedIDs.dropFirst().first))
                    XCTAssertFalse(model.hasSearchableLibrary || model.hasSearchableServerFeed)
                }
            }
            if offline {
                try await waitUntil("Failed discovery settles without leaving the library") { model.homeContentReady }
                try await settle(view)
                try checkCached("series")
                XCTAssertFalse(model.hasSearchableLibrary)
                ServerBrowseViewProtocol.handler = online
                try press("toolbar-refresh", in: view)
            }
            await fulfillment(of: [tail], timeout: 5)
            if offline {
                XCTAssertTrue(model.isToolbarRefreshing, "Manual retry provides feedback")
            } else {
                try await settle(view)
                try checkCached("series")
                if let keyboard {
                    XCTAssertEqual(model.selectedLibraryID, "series")
                    XCTAssertEqual(model.libraryGridItems.map(\.id), cachedIDs)
                    XCTAssertEqual(keyboard.selectedID, cachedIDs.dropFirst().first)
                    XCTAssertNil(keyboard.focusRequest)
                    try await moveRight(keyboard, to: XCTUnwrap(cachedIDs.last))
                }
            }
        }
        try await waitUntil("Refresh completes in the library chosen before discovery") {
            model.homeContentReady && model.catalogComplete && model.items.count == 16 && !model.isToolbarRefreshing
        }
        try await settle(view)
        XCTAssertTrue(model.hasSearchableLibrary)
        XCTAssertEqual(model.selectedLibraryID, "series")
        XCTAssertEqual(model.page, "library")
        XCTAssertNotNil(card("updated-series-0"))
        XCTAssertNil(card("movies-0"))
        XCTAssertNil(card("series-0"))
        XCTAssertNil(model.errorMessage)
        await model.shutdown()
    }

    func testRemovingOneFavoriteKeepsTheOtherCardVisibleDuringRefreshAndOfflineRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatFavoriteWindow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = viewProfile()
        profile.applicationPreferences.startupPage = .lastBrowsed
        try ApplicationStorage(directory: directory).save(profile)

        for restart in [false, true] {
            let fixture = makeFixture(countPerLibrary: 1, storage: try ApplicationStorage(directory: directory))
            defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
            let model = fixture.model
            let (view, close) = openAccessibleWindow(model)
            defer { close() }
            func entry(_ id: String) -> String {
                "detail-entry-\(DetailSourceKey(kind: "server-favorites", itemID: id).id)"
            }
            if !restart {
                try await loadHome(model)
                try await settle(view)
                try press("navigation-favorites", in: view)
                try await waitUntil("Read both favorites before changing one") {
                    model.serverBrowseComplete && !model.serverBrowseLoading
                }
                try await settle(view)
                XCTAssertNotNil(browseControl(entry("series-0"), in: view))
                try press(entry("movies-0"), in: view)
                try await waitUntil("The selected favorite opens its detail") {
                    model.detail?.id == "movies-0" && !model.detailLoading
                }
                try await settle(view)
            }

            let queue = DispatchQueue(label: "favorites.after-write")
            let checking = XCTestExpectation(description: "Silent refresh is waiting for discovery")
            checking.assertForOverFulfill = false
            let removed = XCTestExpectation(description: "Exactly one favorite is removed")
            removed.assertForOverFulfill = true
            ServerBrowseViewProtocol.handler = { request in
                let path = request.url!.path
                if !restart, path.hasSuffix("/FavoriteItems/movies-0"), request.httpMethod == "DELETE" {
                    removed.fulfill()
                    return .init(body: [:])
                }
                if !restart, path.hasSuffix("/Items/movies-0") {
                    var item = fixture.server.reply(to: request).body
                    item["UserData"] = ["IsFavorite": false, "Played": false, "PlaybackPositionTicks": 12_000_000_000] as [String: Any]
                    return .init(body: item)
                }
                if path.hasSuffix("/Views") { checking.fulfill() }
                return .init(body: [:], status: 503, deliveryQueue: queue)
            }
            try await withHeldDelivery(queue) {
                if restart {
                    model.refresh()
                } else {
                    try press("detail-favorite-action", in: view)
                    await fulfillment(of: [removed], timeout: 5)
                    try await waitUntil("Readback confirms removal before returning to the list") {
                        !model.userStateBusy && model.detail?.userData.isFavorite == false
                    }
                    try press("toolbar-back", in: view)
                }
                await fulfillment(of: [checking], timeout: 5)
                try await waitUntil("Unchanged card is visible with discovery held") {
                    view.layoutSubtreeIfNeeded()
                    return model.detail == nil && model.page == "favorites" && self.browseControl(entry("series-0"), in: view) != nil
                }
                try await settle(view)
                let card = try XCTUnwrap(browseControl(entry("series-0"), in: view))
                XCTAssertTrue(try XCTUnwrap(view.window).frame.intersects((card as AnyObject).accessibilityFrame?() ?? .zero))
                XCTAssertNil(browseControl(entry("movies-0"), in: view))
                XCTAssertNil(probe(in: view, identifier: "server-browse-state-favorites-loading"))
                XCTAssertTrue(model.serverBrowseComplete && model.serverBrowseLoading)
                XCTAssertFalse(model.isToolbarRefreshing || model.serverBrowseContentPending)
                if restart { XCTAssertFalse(model.hasSearchableLibrary || model.hasSearchableServerFeed) }
            }
            try await waitUntil("Temporary discovery failure settles") { model.homeContentReady && !model.serverBrowseLoading }
            XCTAssertEqual(model.browseItems(for: .favorites).map(\.id), ["series-0"])
            XCTAssertNil(model.serverBrowseError)
            await model.shutdown()
        }
    }

    func testVerifiedHomeShelfLinksOpenWhileTabRecheckWaitsForViews() async throws {
        try await checkHomeShelfRecheck(undated: false, revoke: false)
        try await checkHomeShelfRecheck(undated: true, revoke: false)
    }

    func testVerifiedHomeShelfLinksDisappearWhenTabRecheckRevokesAccess() async throws {
        try await checkHomeShelfRecheck(undated: false, revoke: true)
        try await checkHomeShelfRecheck(undated: true, revoke: true)
    }

    func testRecentShelfRestoresScrolledCatalogWhileTabRecheckWaitsForViews() async throws {
        try await checkHomeShelfRecheck(undated: false, revoke: false, restoringScroll: true)
    }

    private func checkHomeShelfRecheck(undated: Bool, revoke: Bool, restoringScroll: Bool = false) async throws {
        var profile = viewProfile()
        profile.applicationPreferences.showRecentlyAdded = true
        let fixture = makeFixture(countPerLibrary: restoringScroll ? 36 : 2, storage: ServerBrowseViewStorage(profile))
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let serve: (URLRequest) -> ServerBrowseViewProtocol.Reply = { [server = fixture.server] request in
            let reply = server.reply(to: request)
            guard undated, request.url?.lastPathComponent == "Items",
                  var rows = reply.body["Items"] as? [[String: Any]] else { return reply }
            for index in rows.indices { rows[index].removeValue(forKey: "DateCreated") }
            var body = reply.body
            body["Items"] = rows
            return .init(body: body)
        }
        ServerBrowseViewProtocol.handler = serve
        try await loadHome(model)
        XCTAssertEqual(model.homeSnapshot?.homeFallback, undated)
        let (view, close) = openAccessibleWindow(model)
        defer { close() }
        let title = undated ? "打开片库" : "查看本库全部"
        let route = undated ? "library" : "libraryRecent"
        func link() -> NSObject? { browseControl(title, in: view, byLabel: true) }
        func movie(_ kind: String) -> NSObject? {
            // Only the most recent twelve items appear on Home. The fixture
            // cycles through the days of November after its 28th entry.
            let key = DetailSourceKey(kind: kind, itemID: restoringScroll ? "movies-27" : "movies-0").id
            return browseControl("detail-entry-\(key)", in: view)
        }
        try await settle(view)
        XCTAssertNotNil(link(), title)
        var priorOffset: CGFloat?
        if restoringScroll {
            model.openLibraryRecent()
            try await settle(view)
            let scroll = try XCTUnwrap(routeScroll(in: view, route: route))
            priorOffset = try await scrollToFraction(0.44, scroll: scroll, in: view)
        }
        func verifyContent() throws {
            if let priorOffset {
                let scroll = try XCTUnwrap(routeScroll(in: view, route: route))
                XCTAssertEqual(scroll.contentView.bounds.origin.y, priorOffset, accuracy: 2)
            } else {
                XCTAssertNotNil(movie(undated ? "library" : "server-libraryRecent"), route)
            }
        }
        model.navigate(to: "favorites")
        try await waitUntil("Favorites should finish before returning to Home") {
            model.serverBrowseComplete && !model.serverBrowseLoading
        }
        let views = DispatchQueue(label: "home.shelf.recheck")
        ServerBrowseViewProtocol.handler = { request in
            guard request.url?.lastPathComponent == "Views" else { return serve(request) }
            if revoke { return .init(body: ["Items": []], deliveryQueue: views) }
            var reply = serve(request)
            reply.deliveryQueue = views
            return reply
        }
        try await withHeldDelivery(views) {
            model.navigate(to: "home")
            try await waitUntil("Wait past the deferred tab change for the actual check") { model.libraryListPending }
            try await settle(view)
            XCTAssertTrue(model.catalogLoading && model.hasSearchableLibrary)
            XCTAssertNotNil(movie("home-recent"))
            let button = try XCTUnwrap(link(), title)
            XCTAssertTrue(try XCTUnwrap(view.window).frame.intersects((button as AnyObject).accessibilityFrame?() ?? .zero))
            guard !revoke else { return }
            XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true, title)
            try await settle(view)
            XCTAssertEqual(model.page, route)
            XCTAssertTrue(model.libraryListPending)
            try verifyContent()
        }
        try await waitUntil("The active route must finish its own verification") { model.homeContentReady }
        try await settle(view)
        if revoke {
            XCTAssertEqual(model.page, "home")
            XCTAssertFalse(model.hasSearchableLibrary)
            XCTAssertNil(model.homeSnapshot)
            XCTAssertNil(link(), title)
            XCTAssertNil(movie("home-recent"))
        } else {
            XCTAssertEqual(model.page, route)
            XCTAssertTrue(model.catalogComplete && model.hasSearchableLibrary)
            try verifyContent()
        }
    }

    func testRestartRendersHomeAndFourSidebarListsBeforeDiscoveryAndKeepsCardsOffline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatBrowseWindow-\(UUID().uuidString)")
        let storage = try ApplicationStorage(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = viewProfile()
        profile.applicationPreferences.showHomeRecommendations = true
        profile.applicationPreferences.showRecentlyAdded = true
        profile.applicationPreferences.autoRotateHomeRecommendations = false
        try storage.save(profile)

        let first = makeFixture(countPerLibrary: 2, storage: storage)
        defer { first.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        ServerBrowseViewProtocol.handler = { request in
            if request.url?.path.hasSuffix("/Resume") == true {
                return .init(body: ["Items": [], "TotalRecordCount": 0, "StartIndex": 0])
            }
            let reply = first.server.reply(to: request)
            guard request.url?.path.hasSuffix("/Items") == true,
                  var rows = reply.body["Items"] as? [[String: Any]], !rows.isEmpty else { return reply }
            rows[0]["BackdropImageTags"] = ["synthetic-hero"]
            return .init(body: ["Items": rows, "TotalRecordCount": rows.count, "StartIndex": 0])
        }
        try await loadHome(first.model)
        XCTAssertEqual(first.model.homeRecommendations.map(\.id), ["movies-0"])
        // Movies and series have never been visited. Both must reuse the full recent catalog.
        for route in ["recent", "favorites"] {
            first.model.navigate(to: route)
            try await waitUntil("Prime \(route)") { first.model.serverBrowseComplete && !first.model.serverBrowseLoading }
        }
        await first.model.shutdown()

        let reopened = makeFixture(countPerLibrary: 0, storage: try ApplicationStorage(directory: directory))
        defer { reopened.session.invalidateAndCancel() }
        let model = reopened.model
        let network = DispatchQueue(label: "cached-browse.restart")
        let checking = XCTestExpectation(description: "Discovery remains outstanding during all sidebar clicks")
        checking.assertForOverFulfill = false
        ServerBrowseViewProtocol.handler = { request in
            if request.url?.path.hasSuffix("/Views") == true { checking.fulfill() }
            return .init(body: [:], status: 503, deliveryQueue: network)
        }
        let (view, close) = openAccessibleWindow(model, size: NSSize(width: 1100, height: 910))
        defer { close() }
        func checkCard(_ id: String, kind: String) throws {
            let key = DetailSourceKey(kind: kind, itemID: id).id
            let card = try XCTUnwrap(browseControl("detail-entry-\(key)", in: view), kind)
            XCTAssertTrue(try XCTUnwrap(view.window).frame.intersects((card as AnyObject).accessibilityFrame?() ?? .zero), kind)
            XCTAssertFalse(model.isToolbarRefreshing || model.hasSearchableLibrary || model.hasSearchableServerFeed)
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.serverBrowseError)
            let labels = browseLabels(in: view, rejectProgress: true)
            if kind == "home-recent" {
                XCTAssertTrue(labels.contains { $0.contains("开始观看后") }, "The cached empty resume rail needs its hint")
            }
            XCTAssertFalse(labels.contains { $0.contains("正在读取") || $0.contains("正在刷新媒体库")
                || $0.contains("正在加载推荐影片") || $0.contains("正在加载最近添加") || $0.contains("不完整") }, "\(labels)")
        }
        func measureFirstCard(_ id: String, kind: String, from started: ContinuousClock.Instant) async throws {
            let key = DetailSourceKey(kind: kind, itemID: id).id
            try await waitUntil("Cached \(kind) card appears with discovery held") {
                view.layoutSubtreeIfNeeded()
                return self.browseControl("detail-entry-\(key)", in: view) != nil
            }
            print("Cached browse \(kind) first card with Views held \(started.duration(to: .now))")
        }
        try await withHeldDelivery(network) {
            let started = ContinuousClock.now
            model.refresh()
            try await measureFirstCard("movies-1", kind: "home-recent", from: started)
            await fulfillment(of: [checking], timeout: 5)
            try await waitUntil("The cached banner must appear before Views") { !model.homeRecommendations.isEmpty }
            try await settle(view)
            XCTAssertNotNil(browseControl("查看推荐 合成内容 movies 000 详情", in: view, byLabel: true))
            try checkCard("movies-1", kind: "home-recent")
            // The empty resume line leaves the top of Recent visible. Scroll
            // its full first card into view before allowing any server reply.
            func homeInput(_ node: NSView) -> HomeCarouselScrollInput.Probe? {
                (node as? HomeCarouselScrollInput.Probe) ?? node.subviews.lazy.compactMap(homeInput).first
            }
            let scroll = try XCTUnwrap(homeInput(view)?.enclosingScrollView)
            XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1)
            _ = try await scrollToFraction(1, scroll: scroll, in: view)
            let key = DetailSourceKey(kind: "home-recent", itemID: "movies-1").id
            let card = try XCTUnwrap(browseControl("detail-entry-\(key)", in: view))
            let frame = try XCTUnwrap((card as AnyObject).accessibilityFrame?())
            XCTAssertTrue(try XCTUnwrap(view.window).frame.contains(frame) && !frame.isEmpty)
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(view)
            XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1)
            XCTAssertTrue(model.libraries.isEmpty && model.items.isEmpty)
            let lists: [(BrowseDestination, [String])] = [
                (.favorites, ["movies-0", "series-0"]),
                (.recent, ["movies-1", "series-1", "movies-0", "series-0"]),
                (.movies, ["movies-0", "series-0"]),
                (.series, ["movies-1", "series-1"])
            ]
            for (destination, ids) in lists {
                let route = destination.rawValue
                let started = ContinuousClock.now
                try press("navigation-\(route)", in: view)
                try await measureFirstCard(ids[0], kind: "server-\(route)", from: started)
                try await waitUntil("Cached \(route) before any network response") { model.page == route && model.serverBrowseComplete }
                try await settle(view)
                XCTAssertEqual(model.browseItems(for: destination).map(\.id), ids)
                XCTAssertTrue(model.serverBrowseLoading && !model.serverBrowseContentPending)
                XCTAssertNil(probe(in: view, identifier: "server-browse-state-\(route)-loading"))
                try checkCard(ids[0], kind: "server-\(route)")
            }
        }
        try await waitUntil("A transient server failure settles in the background") { model.homeContentReady && !model.serverBrowseLoading }
        try await settle(view)
        XCTAssertEqual(model.page, "series")
        try checkCard("movies-1", kind: "server-series")
        try press("navigation-home", in: view)
        try await settle(view)
        try checkCard("movies-1", kind: "home-recent")
        await model.shutdown()
    }

    func testMountedResumeCardTracksSameIDProgressTitleAndPlaybackAvailability() async throws {
        let fixture = makeFixture(countPerLibrary: 1)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        func movie(_ title: String, minutes: Int) throws -> MediaItem {
            let row: [String: Any] = [
                "Id": "movies-0", "Type": "Movie", "Name": title, "RunTimeTicks": 54_000_000_000 as Int64,
                "UserData": ["Played": false, "PlaybackPositionTicks": Int64(minutes) * 600_000_000] as [String: Any]
            ]
            return try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        }
        model.continuing = [try movie("原片名", minutes: 20)]
        let (view, close) = openAccessibleWindow(model)
        defer { close() }
        func check(_ title: String, elapsed: String, remaining: String, enabled: Bool) async throws {
            try await settle(view)
            let card = try XCTUnwrap(browseControl("resume-movies-0", in: view))
            func text(_ key: String) -> String? {
                guard card.responds(to: NSSelectorFromString(key)) else { return nil }
                let value = card.value(forKey: key)
                return (value as? NSAttributedString)?.string ?? value as? String
            }
            XCTAssertEqual(text("accessibilityLabel"), "继续观看 \(title)，剩余 \(remaining)")
            XCTAssertEqual(text("accessibilityValue"), "\(elapsed) / 1:30:00")
            XCTAssertEqual((card as AnyObject).isAccessibilityEnabled?(), enabled)
        }

        // Change one input at a time, keeping the same mounted shelf and ForEach identity.
        try await check("原片名", elapsed: "20:00", remaining: "1:10:00", enabled: true)
        model.continuing = [try movie("原片名", minutes: 25)]
        try await check("原片名", elapsed: "25:00", remaining: "1:05:00", enabled: true)
        model.continuing = [try movie("新片名", minutes: 25)]
        try await check("新片名", elapsed: "25:00", remaining: "1:05:00", enabled: true)
        model.launchingPlayback = true
        try await check("新片名", elapsed: "25:00", remaining: "1:05:00", enabled: false)
        model.launchingPlayback = false
        try await check("新片名", elapsed: "25:00", remaining: "1:05:00", enabled: true)
        await model.shutdown()
    }

    func testRestartShowsCachedHomeRailAndSidebarCardsWhileViewsIsBlocked() async throws {
        for (count, compatibility) in [(1, false), (0, false), (1, true)] {
            let listCount = compatibility ? 1 : count * 2
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SeatResumeWindow-\(UUID().uuidString)")
            let storage = try ApplicationStorage(directory: directory)
            defer { try? FileManager.default.removeItem(at: directory) }
            var profile = viewProfile()
            profile.connections[0].compatibilityMode = compatibility
            try storage.save(profile)
            let first = makeFixture(countPerLibrary: count, storage: storage)
            if compatibility {
                // The selected library has no progress, but the second library does.
                ServerBrowseViewProtocol.handler = { request in
                    let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                    if query?.contains(URLQueryItem(name: "ParentId", value: "movies")) == true {
                        return .init(body: ["Items": [], "TotalRecordCount": 0, "StartIndex": 0])
                    }
                    return first.server.reply(to: request)
                }
            }
            try await loadHome(first.model)
            first.model.navigate(to: "continuing")
            try await waitUntil("Save the complete list independently of the home rail") {
                first.model.serverBrowseComplete && !first.model.serverBrowseLoading
            }
            await first.model.shutdown()
            first.session.invalidateAndCancel()

            let reopened = makeFixture(countPerLibrary: count, storage: try ApplicationStorage(directory: directory))
            defer { reopened.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
            let model = reopened.model
            let network = DispatchQueue(label: "cached-continuing.restart")
            let checking = XCTestExpectation(description: "Views is still outstanding")
            checking.assertForOverFulfill = false
            ServerBrowseViewProtocol.handler = { request in
                if request.url?.path.hasSuffix("/Views") == true { checking.fulfill() }
                return .init(body: [:], status: 503, deliveryQueue: network)
            }
            let (view, close) = openAccessibleWindow(model)
            defer { close() }
            func verifyProgress(_ id: String) throws {
                let card = try XCTUnwrap(browseControl(id, in: view))
                func text(_ key: String) -> String? {
                    guard card.responds(to: NSSelectorFromString(key)) else { return nil }
                    let value = card.value(forKey: key)
                    return (value as? NSAttributedString)?.string ?? value as? String
                }
                if compatibility {
                    // A cached compatibility entry has no single verified direct-play version.
                    XCTAssertTrue((text("accessibilityValue") ?? "").isEmpty)
                    XCTAssertTrue(text("accessibilityLabel")?.contains("已观看 20:00") == true)
                } else {
                    XCTAssertEqual(text("accessibilityValue"), "20:00 / 1:30:00")
                    XCTAssertTrue(text("accessibilityLabel")?.contains("剩余 1:10:00") == true)
                }
            }
            func checkHome() throws {
                XCTAssertEqual(model.page, "home")
                let labels = browseLabels(in: view)
                XCTAssertFalse(labels.contains { $0.contains("正在加载继续观看") || $0.contains("暂时无法读取继续观看")
                    || $0.contains("更新失败，显示上次读取的观看记录") }, "\(labels)")
                if count == 0 || compatibility {
                    XCTAssertTrue(labels.contains { $0.contains("开始观看后") }, "\(labels)")
                    if compatibility {
                        XCTAssertTrue(model.libraries.isEmpty && model.homeContinuingHasMultipleLibraries)
                        XCTAssertTrue(labels.contains("查看所有已选库的续看"))
                    }
                } else {
                    let card = try XCTUnwrap(browseControl("resume-movies-0", in: view))
                    XCTAssertTrue(try XCTUnwrap(view.window).frame.intersects((card as AnyObject).accessibilityFrame?() ?? .zero))
                    try verifyProgress("resume-movies-0")
                }
            }
            try await withHeldDelivery(network) {
                model.refresh()
                await fulfillment(of: [checking], timeout: 5)
                try await settle(view)
                try checkHome()
                if compatibility {
                    let link = try XCTUnwrap(browseControl("查看所有已选库的续看", in: view, byLabel: true))
                    XCTAssertTrue((link as AnyObject).accessibilityPerformPress?() == true)
                } else {
                    try press("navigation-continuing", in: view)
                }
                try await waitUntil("The sidebar must open the persisted list without a network response") {
                    model.page == "continuing" && model.serverBrowseComplete
                }
                try await settle(view)
                try assertSilentContinuing(count: listCount, in: view)
                if count > 0 {
                    try verifyProgress("resume-series-0")
                    let key = DetailSourceKey(kind: "server-continuing-continue", itemID: "series-0").id
                    XCTAssertNotNil(browseControl("detail-entry-\(key)", in: view))
                }
            }
            try await waitUntil("Both offline checks should settle") { model.homeContentReady && !model.serverBrowseLoading }
            try await settle(view)
            XCTAssertEqual(model.page, "continuing")
            try assertSilentContinuing(count: listCount, in: view)
            try press("navigation-home", in: view)
            try await settle(view)
            try checkHome()
            await model.shutdown()
        }
    }

    func testContinuingSidebarReopensCachedCardsBeforeViewsAndSwapsOnlyAfterTheLastPage() async throws {
        let fixture = makeFixture(countPerLibrary: 1)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let (view, close) = openAccessibleWindow(model)
        defer { close() }
        try await settle(view)
        try press("navigation-continuing", in: view)
        try await waitUntil("Prime a complete list through the actual sidebar") { model.serverBrowseComplete }
        try await settle(view)
        try press("navigation-home", in: view)
        try await settle(view)
        let oldKey = DetailSourceKey(kind: "server-continuing-continue", itemID: "movies-0").id
        let oldCard = "detail-entry-\(oldKey)"
        XCTAssertNil(browseControl(oldCard, in: view), "The home rail is a different surface")

        let checking = XCTestExpectation(description: "The server is checking Views")
        let scanning = XCTestExpectation(description: "One library has returned, the second is outstanding")
        let views = DispatchQueue(label: "continuing.views")
        let lastPage = DispatchQueue(label: "continuing.last-page")
        ServerBrowseViewProtocol.handler = { request in
            let url = request.url!
            if url.path.hasSuffix("/Views") {
                var reply = fixture.server.reply(to: request)
                reply.deliveryQueue = views
                checking.fulfill()
                return reply
            }
            if url.path.hasSuffix("/Resume") {
                let second = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .contains(URLQueryItem(name: "ParentId", value: "series")) == true
                let ids = second ? ["new-series"] : ["new-movie", "another-movie"]
                let rows: [[String: Any]] = ids.map {
                    ["Id": $0, "Name": $0, "Type": "Movie", "RunTimeTicks": 54_000_000_000 as Int64,
                     "UserData": ["Played": false, "PlaybackPositionTicks": 12_000_000_000 as Int64]]
                }
                if second { scanning.fulfill() }
                return .init(body: ["Items": rows, "StartIndex": 0, "TotalRecordCount": rows.count],
                             deliveryQueue: second ? lastPage : .global())
            }
            return fixture.server.reply(to: request)
        }
        let scroll = try await withHeldDelivery(lastPage) {
            let original = try await withHeldDelivery(views) {
                let start = ContinuousClock.now
                try press("navigation-continuing", in: view)
                try await waitUntil("Cached card appears without any Views response") {
                    view.layoutSubtreeIfNeeded()
                    return self.browseControl(oldCard, in: view) != nil
                }
                let cachedCardDelay = start.duration(to: .now)
                await fulfillment(of: [checking], timeout: 5)
                try await settle(view)
                let card = try XCTUnwrap(browseControl(oldCard, in: view))
                print("Continuing sidebar press to cached AX card (Views held): \(cachedCardDelay)")
                XCTAssertTrue(try XCTUnwrap(view.window).frame.intersects((card as AnyObject).accessibilityFrame?() ?? .zero))
                let resume = try XCTUnwrap(browseControl("resume-movies-0", in: view))
                XCTAssertTrue(resume.responds(to: NSSelectorFromString("isAccessibilityEnabled")) &&
                              resume.value(forKey: "accessibilityEnabled") as? Bool == true)
                try assertSilentContinuing(count: 2, in: view)
                return try XCTUnwrap(routeScroll(in: view, route: "continuing"))
            }
            await fulfillment(of: [scanning], timeout: 5)
            try await settle(view)
            XCTAssertNotNil(browseControl(oldCard, in: view))
            XCTAssertNil(browseControl("resume-new-movie", in: view), "Do not replace a complete list with just the first library")
            try assertSilentContinuing(count: 2, in: view)
            return original
        }
        try await waitUntil("The background scan has published the complete replacement") { !model.serverBrowseLoading }
        try await settle(view)
        XCTAssertTrue(scroll === routeScroll(in: view, route: "continuing"))
        XCTAssertNil(browseControl(oldCard, in: view))
        XCTAssertNotNil(browseControl("resume-new-movie", in: view))
        XCTAssertNotNil(browseControl("resume-new-series", in: view))
        try assertSilentContinuing(count: 3, in: view)

        try press("navigation-home", in: view)
        try await settle(view)
        ServerBrowseViewProtocol.handler = { request in
            if request.url?.path.hasSuffix("/Views") == true { return .init(body: [:], status: 403, deliveryQueue: views) }
            return fixture.server.reply(to: request)
        }
        try await withHeldDelivery(views) {
            try press("navigation-continuing", in: view)
            try await settle(view)
            XCTAssertNotNil(browseControl("resume-new-movie", in: view))
        }
        try await waitUntil("Denied access retires the cached results") { model.serverBrowseError != nil }
        try await settle(view)
        try assertRenderedState("error", route: "continuing", in: view)
        XCTAssertNil(probe(in: view, identifier: "server-browse-grid-continuing"))
        XCTAssertNil(browseControl("resume-new-movie", in: view))
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testContinuingCachedEmptyStaysVisibleUntilRevalidatedAndManualRefreshShowsFeedback() async throws {
        let fixture = makeFixture(countPerLibrary: 0)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        var frames: [String: CGRect] = [:]
        let (view, close) = openAccessibleWindow(model, sidebarReport: { frames = $0 })
        defer { close() }
        try await settle(view)
        let views = DispatchQueue(label: "continuing.empty.views")
        ServerBrowseViewProtocol.handler = { request in
            var reply = fixture.server.reply(to: request)
            if request.url?.path.hasSuffix("/Views") == true { reply.deliveryQueue = views }
            return reply
        }
        try await withHeldDelivery(views) {
            model.navigate(to: "continuing")
            try await settle(view)
            try assertRenderedState("loading", route: "continuing", in: view)
        }
        try await waitUntil("An empty list is a complete result") { model.serverBrowseComplete }
        model.navigate(to: "home")
        try await settle(view)
        fixture.server.configure(countPerLibrary: 1)
        try await withHeldDelivery(views) {
            model.navigate(to: "continuing")
            try await settle(view)
            try assertSilentContinuing(count: 0, in: view)
            XCTAssertNil(frames["toolbar-refresh-skeleton"])
        }
        try await waitUntil("The next scan finds new progress") { !model.serverBrowseLoading }
        try await settle(view)
        try assertSilentContinuing(count: 2, in: view)
        try await withHeldDelivery(views) {
            try press("toolbar-refresh", in: view)
            try await settle(view)
            XCTAssertTrue(model.isToolbarRefreshing)
            XCTAssertGreaterThan(try XCTUnwrap(frames["toolbar-refresh-skeleton"]).height, 0)
        }
        try await waitUntil("Toolbar refresh finishes") {
            !model.isToolbarRefreshing && !model.serverBrowseLoading && frames["toolbar-refresh-skeleton"] == nil
        }
        try await settle(view)
        try assertSilentContinuing(count: 2, in: view)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    private struct FavoriteDetail: View {
        @ObservedObject var model: ApplicationModel
        let artwork: DetailArtwork
        @StateObject private var scrollMemory = BrowseScrollMemory()

        var body: some View {
            if let item = model.detail {
                MediaDetailView(model: model, item: item, artwork: artwork, scrollMemory: scrollMemory,
                                presentationScope: HomeArtworkScope(model: model))
            }
        }
    }

    func testCinematicDetailFavoriteKeepsItsFrameThroughBusySuccessAndDismissal() async throws {
        let fixture = makeFixture(countPerLibrary: 1)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let movie = try XCTUnwrap(model.items.first(where: { $0.id == "movies-0" }))
        model.showDetail(movie, fromHero: true)
        try await waitUntil("Synthetic movie detail is ready") { model.detail?.id == movie.id && !model.detailLoading }
        XCTAssertEqual(model.detail?.userData.isFavorite, true)

        let restore = enableAccessibilityTree()
        defer { restore() }
        let image = NSImage(size: NSSize(width: 160, height: 90), flipped: false) { rect in
            NSColor.darkGray.setFill()
            rect.fill()
            return true
        }
        let artwork = DetailArtwork(poster: nil, posterPending: false, landscape: image,
                                    appearance: .init(colorField: image, isLight: false))
        let view = NSHostingView(rootView: FavoriteDetail(model: model, artwork: artwork))
        view.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 1300, height: 980), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        try await settle(view)

        func frames() throws -> [CGRect] {
            try ["detail-primary-play", "detail-favorite-action", "detail-played-action"].map { id in
                let control = try XCTUnwrap(browseControl(id, in: view), id)
                let frame = try XCTUnwrap((control as AnyObject).accessibilityFrame?(), id)
                XCTAssertGreaterThan(frame.height, 0, id)
                return frame
            }
        }
        let baseline = try frames()
        let queue = DispatchQueue(label: "favorites.hold-window-write")
        ServerBrowseViewProtocol.handler = { request in
            if request.url!.path.hasSuffix("/FavoriteItems/movies-0"), request.httpMethod == "DELETE" {
                return .init(body: [:], deliveryQueue: queue)
            }
            if request.url!.path.hasSuffix("/Items/movies-0") {
                var item = fixture.server.reply(to: request).body
                item["UserData"] = ["IsFavorite": false, "Played": false, "PlaybackPositionTicks": 12_000_000_000] as [String: Any]
                return .init(body: item)
            }
            return fixture.server.reply(to: request)
        }
        try await withHeldDelivery(queue) {
            try press("detail-favorite-action", in: view)
            try await waitUntil("The native heart button must start a write") { model.userStateBusy }
            try await settle(view)
            XCTAssertTrue(browseLabels(in: view).contains("正在同步…"))
            XCTAssertEqual(try frames(), baseline, "The progress indicator must not move the button being clicked")
        }
        try await waitUntil("Favorite removal confirmed by readback") {
            !model.userStateBusy && model.detail?.userData.isFavorite == false
        }
        try await settle(view)
        XCTAssertTrue(browseLabels(in: view).contains("已取消收藏"))
        XCTAssertFalse(browseLabels(in: view).contains("正在同步…"))
        XCTAssertEqual(try frames(), baseline, "Confirmation occupies the same slot as progress")
        try await waitUntil("Confirmation dismissed") { !self.browseLabels(in: view).contains("已取消收藏") }
        try await settle(view)
        XCTAssertEqual(try frames(), baseline, "Dismissing the confirmation must not move the buttons")

        // A rejection still needs the full server message, never a stale success.
        ServerBrowseViewProtocol.handler = { request in
            if request.url!.path.hasSuffix("/FavoriteItems/movies-0"), request.httpMethod == "POST" {
                return .init(body: [:], status: 403)
            }
            return fixture.server.reply(to: request)
        }
        try press("detail-favorite-action", in: view)
        try await waitUntil("Rejection is visible after readjusting the same heart") {
            !model.userStateBusy && model.userStateError != nil
        }
        try await settle(view)
        let error = try XCTUnwrap(model.userStateError)
        let labels = browseLabels(in: view)
        XCTAssertTrue(labels.contains(error))
        XCTAssertFalse(labels.contains("已取消收藏") || labels.contains("已加入收藏") || labels.contains("正在同步…"))
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testDetailFeedbackIsolatesProgressAndRejectionButKeepsAccountRecovery() async throws {
        let fixture = makeFixture(countPerLibrary: 4)
        let model = fixture.model
        addTeardownBlock { @MainActor [session = fixture.session] in
            // A failed assertion can leave the next library's Resume request
            // queued. Never invalidate its transport while it can start work.
            let idle = { !model.loading && !model.catalogLoading && !model.continuingLoading
                && !model.detailLoading && !model.userStateBusy }
            let deadline = Date().addingTimeInterval(5)
            while !idle(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            let settled = idle()
            XCTAssertTrue(settled, "Recovery requests must finish before closing the session")
            await model.shutdown()
            if settled { session.invalidateAndCancel() }
            ServerBrowseViewProtocol.handler = nil
        }
        try await loadHome(model)
        let movie = try XCTUnwrap(model.items.first(where: { $0.id == "movies-0" }))
        let other = try XCTUnwrap(model.items.first(where: { $0.id == "movies-3" }))
        let restore = enableAccessibilityTree()
        defer { restore() }
        let artwork = DetailArtwork(poster: nil, posterPending: false, landscape: nil, appearance: .neutral)
        let view = NSHostingView(rootView: FavoriteDetail(model: model, artwork: artwork))
        view.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 1100, height: 760), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }

        for code in [403, 503] {
            model.showDetail(movie)
            try await waitUntil("First detail is ready") { !model.detailLoading && model.detail?.id == movie.id }
            try await settle(view)
            let queue = DispatchQueue(label: "favorites.hold-navigation-write")
            ServerBrowseViewProtocol.handler = { request in
                if request.url!.path.hasSuffix("/FavoriteItems/movies-0"), request.httpMethod == "DELETE" {
                    return .init(body: [:], status: code, deliveryQueue: queue)
                }
                return fixture.server.reply(to: request)
            }
            try await withHeldDelivery(queue) {
                try press("detail-favorite-action", in: view)
                try await waitUntil("Favorite write started") { model.userStateBusy }
                try await settle(view)
                XCTAssertTrue(browseLabels(in: view).contains("正在同步…"))
                if code == 403 {
                    // A reused ID and a coincidental match to the requested value aren't a confirmation.
                    var replacement = movie
                    replacement.type = "Video"
                    replacement.userData.isFavorite = false
                    model.detail = replacement
                    try await settle(view)
                    let labels = browseLabels(in: view)
                    XCTAssertFalse(labels.contains("正在同步…") || labels.contains("已取消收藏"))
                }
                model.goBackFromDetail()
                model.showDetail(other)
                try await waitUntil("Second detail remains available") { !model.detailLoading && model.detail?.id == other.id }
                try await settle(view)
                XCTAssertTrue(model.userStateBusy)
                XCTAssertFalse(browseLabels(in: view).contains("正在同步…"), "Another movie owns this request")
                let button = try XCTUnwrap(browseControl("detail-favorite-action", in: view))
                XCTAssertEqual((button as AnyObject).isAccessibilityEnabled?(), false)
            }
            try await waitUntil("First request has ended") { !model.userStateBusy }
            try await settle(view)
            let recover = browseControl("detail-user-state-refresh", in: view)
            if code == 403 {
                XCTAssertNil(model.userStateError)
                XCTAssertFalse(browseLabels(in: view).contains(MediaServerError.httpStatus(403).localizedDescription))
                XCTAssertNil(recover)
            } else {
                XCTAssertNotNil(recover)
                XCTAssertTrue(model.userStateNeedsRefresh)
                XCTAssertTrue(browseLabels(in: view).contains("需重新确认服务器状态后，才能继续播放或修改。"))
                // The catalog and Resume run in parallel. Hold the first
                // library until the catalog has actually won that race.
                let first = XCTestExpectation(description: "Movie Resume request started")
                let second = XCTestExpectation(description: "Series Resume request followed")
                ServerBrowseViewProtocol.handler = { [server = fixture.server] request in
                    var reply = server.reply(to: request)
                    if let url = request.url, url.path.hasSuffix("/Items/Resume") {
                        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                        if items?.contains(URLQueryItem(name: "ParentId", value: "movies")) == true {
                            reply.deliveryQueue = queue
                            first.fulfill()
                        } else if items?.contains(URLQueryItem(name: "ParentId", value: "series")) == true {
                            second.fulfill()
                        }
                    }
                    return reply
                }
                try await withHeldDelivery(queue) {
                    try press("detail-user-state-refresh", in: view)
                    await fulfillment(of: [first], timeout: 5)
                    try await waitUntil("Reconciliation unlocks playback") { !model.userStateNeedsRefresh && model.catalogComplete }
                    XCTAssertTrue(model.continuingLoading)
                    XCTAssertFalse(model.homeContentReady)
                }
                await fulfillment(of: [second], timeout: 5)
                try await waitUntil("Both libraries and the refreshed detail are ready") {
                    model.homeContentReady && !model.detailLoading
                }
                XCTAssertNil(model.userStateError)
            }
            model.goBackFromDetail()
        }
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
    }

    private func withHeldDelivery<T>(_ queue: DispatchQueue, _ check: () async throws -> T) async rethrows -> T {
        queue.suspend()
        defer { queue.resume() }
        return try await check()
    }

    private func browseLabels(in view: NSView, rejectProgress: Bool = false) -> [String] {
        var labels: [String] = []
        func collect(_ node: NSObject) {
            if rejectProgress { XCTAssertNotEqual((node as AnyObject).accessibilityRole?(), .progressIndicator) }
            for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
                where node.responds(to: NSSelectorFromString(key)) {
                let value = node.value(forKey: key)
                if let label = (value as? NSAttributedString)?.string ?? value as? String { labels.append(label) }
            }
            if node.responds(to: NSSelectorFromString("accessibilityChildren")),
               let children = node.value(forKey: "accessibilityChildren") as? [NSObject] { children.forEach(collect) }
        }
        collect(view)
        return labels
    }

    private func assertSilentContinuing(count: Int, in view: NSView) throws {
        let labels = browseLabels(in: view, rejectProgress: true)
        XCTAssertNil(probe(in: view, identifier: "server-browse-state-continuing-loading"))
        XCTAssertFalse(labels.contains { $0.contains("正在读取") || $0.contains("不完整") || $0.contains("正在刷新媒体库") }, "\(labels)")
        XCTAssertTrue(labels.contains { $0.contains("已选 2 个片库") }, "\(labels)")
        if count == 0 {
            try assertRenderedState("empty", route: "continuing", in: view)
            XCTAssertTrue(labels.contains { $0.contains("暂无续看记录") }, "\(labels)")
        } else {
            XCTAssertTrue(labels.contains { $0.contains("共 \(count) 项") }, "\(labels)")
        }
    }

    func testServerBrowseNativeScrollSurvivesDetailAndRouteRoundTrip() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        model.page = "continuing"
        try await waitUntil("Continue feed should load") { model.serverBrowseComplete }
        try await settle(host.controller.view)
        let continuing = try XCTUnwrap(routeScroll(in: host.controller.view, route: "continuing"))
        let continuingOffset = try await scrollToFraction(0.55, scroll: continuing, in: host.controller.view)
        let movie = try XCTUnwrap(model.serverContinuingItems.first { $0.type == "Movie" })
        model.showDetail(movie)
        try await waitUntil("Synthetic detail should finish") { !model.detailLoading && model.detail?.id == movie.id }
        try await settle(host.controller.view)
        XCTAssertTrue(routeScroll(in: host.controller.view, route: "continuing") === continuing,
                      "Opening detail must keep the actual server clip view mounted")
        model.goBackFromDetail()
        try await settle(host.controller.view)
        XCTAssertEqual(model.page, "continuing")
        XCTAssertNil(model.detail)
        XCTAssertEqual(continuing.contentView.bounds.origin.y, continuingOffset, accuracy: 2)

        model.page = "recent"
        try await waitUntil("Recent feed should load") { model.serverBrowseComplete }
        try await settle(host.controller.view)
        let recent = try XCTUnwrap(routeScroll(in: host.controller.view, route: "recent"))
        XCTAssertEqual(recent.contentView.bounds.origin.y, 0, accuracy: 1,
                       "A first visit to another route must not inherit Continue Watching's offset")
        let recentOffset = try await scrollToFraction(0.35, scroll: recent, in: host.controller.view)
        model.page = "continuing"
        try await waitUntil("Continue feed should reload") { model.serverBrowseComplete }
        try await settle(host.controller.view)
        let returnedContinue = try XCTUnwrap(routeScroll(in: host.controller.view, route: "continuing"))
        XCTAssertEqual(returnedContinue.contentView.bounds.origin.y, continuingOffset, accuracy: 2)
        try await waitUntil("Revalidation completes without moving the restored list") { !model.serverBrowseLoading }
        try await settle(host.controller.view)
        XCTAssertTrue(routeScroll(in: host.controller.view, route: "continuing") === returnedContinue)
        XCTAssertEqual(returnedContinue.contentView.bounds.origin.y, continuingOffset, accuracy: 2)
        model.page = "recent"
        try await waitUntil("Recent feed should reload") { model.serverBrowseComplete }
        try await settle(host.controller.view)
        let returnedRecent = try XCTUnwrap(routeScroll(in: host.controller.view, route: "recent"))
        XCTAssertEqual(returnedRecent.contentView.bounds.origin.y, recentOffset, accuracy: 2)
        try await waitUntil("Recent finishes revalidating") { !model.serverBrowseLoading }
        try await settle(host.controller.view)
        XCTAssertTrue(routeScroll(in: host.controller.view, route: "recent") === returnedRecent)
        XCTAssertEqual(returnedRecent.contentView.bounds.origin.y, recentOffset, accuracy: 2)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testFixedMediaTypeRoutesKeepIndependentNativeScrollPositions() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        var positions: [String: CGFloat] = [:]
        for (index, route) in ["movies", "series", "other"].enumerated() {
            model.page = route
            try await waitUntil("Type collection \(route) should load") { model.serverBrowseComplete }
            try await settle(host.controller.view)
            let scroll = try XCTUnwrap(routeScroll(in: host.controller.view, route: route))
            XCTAssertEqual(scroll.contentView.bounds.origin.y, 0, accuracy: 1)
            positions[route] = try await scrollToFraction(0.3 + CGFloat(index) * 0.2, scroll: scroll, in: host.controller.view)
        }
        for route in ["movies", "series", "other"] {
            model.page = route
            try await waitUntil("Type collection \(route) should reload") { model.serverBrowseComplete }
            try await settle(host.controller.view)
            let scroll = try XCTUnwrap(routeScroll(in: host.controller.view, route: route))
            XCTAssertEqual(scroll.contentView.bounds.origin.y, try XCTUnwrap(positions[route]), accuracy: 2,
                           "Each fixed type needs a separate scroll-memory scope")
            try await waitUntil("Type collection \(route) finishes revalidating") { !model.serverBrowseLoading }
            try await settle(host.controller.view)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, try XCTUnwrap(positions[route]), accuracy: 2)
        }
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testTitledWindowKeepsBrowseContentBelowToolbar() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        let host = makeHost(model, titled: true, sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.setContentSize(NSSize(width: 1100, height: 720))
        let view = host.controller.view
        try await loadHome(model)
        model.navigate(to: "series")
        try await waitUntil("The series grid is ready") { model.serverBrowseComplete }
        try await settle(view)
        let toolbar = try XCTUnwrap(frames["navigation-toolbar"])
        XCTAssertGreaterThan(host.window.frame.height - host.window.contentLayoutRect.maxY, 0)
        let scroll = try XCTUnwrap(routeScroll(in: view, route: "series"))
        let parent = try XCTUnwrap(view.superview)
        let middle = scroll.convert(scroll.bounds, to: view).midX
        let titlePoint = CGPoint(x: middle, y: toolbar.midY)
        func backgroundAtTitle() throws -> NSColor {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let x = Int(titlePoint.x * CGFloat(image.pixelsWide) / view.bounds.width)
            let y = Int(titlePoint.y * CGFloat(image.pixelsHigh) / view.bounds.height)
            return try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        }
        let background = try backgroundAtTitle()
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames["browse-type-sort"]).minY, toolbar.maxY)
        // Move the first poster row through the top edge of the native clip.
        let grid = try gridFrame("server-browse-grid-series", in: view)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: grid.minY + 15))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(view)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, grid.minY)
        XCTAssertEqual(frames["navigation-toolbar"], toolbar)
        let scrolled = try backgroundAtTitle()
        XCTAssertEqual(scrolled.redComponent, background.redComponent, accuracy: 0.01)
        XCTAssertEqual(scrolled.greenComponent, background.greenComponent, accuracy: 0.01)
        XCTAssertEqual(scrolled.blueComponent, background.blueComponent, accuracy: 0.01)
        let titleHit = view.hitTest(view.convert(titlePoint, to: parent))
        XCTAssertFalse(titleHit?.enclosingScrollView === scroll, "The toolbar must not open a poster behind it")
        let cardPoint = CGPoint(x: middle, y: toolbar.maxY + 30)
        let cardHit = view.hitTest(view.convert(cardPoint, to: parent))
        XCTAssertTrue(cardHit?.enclosingScrollView === scroll, "The visible part of a clipped poster is still interactive")

        model.navigate(to: "movies")
        try await waitUntil("The movie grid is ready") { model.serverBrowseComplete }
        try await settle(view)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames["browse-type-sort"]).minY, toolbar.maxY)
        model.navigate(to: "series")
        try await waitUntil("The series grid returns") { model.serverBrowseComplete }
        try await settle(view)
        let restored = try XCTUnwrap(routeScroll(in: view, route: "series"))
        XCTAssertEqual(restored.contentView.bounds.minY, grid.minY + 15, accuracy: 2)
        await model.shutdown()
    }

    func testTypeSortControlRestoresEachOrderAndLeavesChronologicalPagesAlone() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        let host = makeHost(model, sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await loadHome(model)
        for route in [BrowseDestination.movies, .series, .other, .recent, .continuing, .favorites] {
            model.navigate(to: route.rawValue)
            try await waitUntil("Type collection should load") { model.serverBrowseComplete }
            try await settle(view)
            guard [.movies, .series, .other].contains(route) else {
                XCTAssertNil(frames["browse-type-sort"], route.title)
                continue
            }
            let picker = try XCTUnwrap(frames["browse-type-sort"])
            let pane = try XCTUnwrap(frames["content"])
            XCTAssertTrue(pane.insetBy(dx: -1, dy: -1).contains(picker), "Content \(pane), sort \(picker)")
            XCTAssertGreaterThan(picker.width, 80)
            let scroll = try XCTUnwrap(routeScroll(in: view, route: route.rawValue))
            let offset = try await scrollToFraction(0.48, scroll: scroll, in: view)
            XCTAssertGreaterThan(offset, 30)
            model.setTypeSort(.yearDescending, for: route)
            try await settle(view)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, 0, accuracy: 2)
            model.setTypeSort(.nameAscending, for: route)
            try await settle(view)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, offset, accuracy: 2)
        }
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
        await model.shutdown()
    }

    func testServerBrowseRefreshRestoresOffsetWhileVisibleAndBehindDetail() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        model.page = "recent"
        try await waitUntil("Recent feed should load") { model.serverBrowseComplete }
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(routeScroll(in: host.controller.view, route: "recent"))
        let original = try await scrollToFraction(0.65, scroll: scroll, in: host.controller.view)
        for behindDetail in [false, true] {
            if behindDetail {
                model.showDetail(try XCTUnwrap(model.serverRecentItems.first { $0.type == "Movie" }))
                try await waitUntil("Synthetic detail should load") { !model.detailLoading }
                try await settle(host.controller.view)
            }
            model.refreshServerBrowse()
            XCTAssertTrue(model.serverBrowseLoading)
            XCTAssertTrue(model.serverRecentItems.isEmpty)
            try await settle(host.controller.view)
            try await waitUntil("The refreshed collection should finish") { model.serverBrowseComplete && !model.serverBrowseLoading }
            try await settle(host.controller.view)
            if behindDetail {
                model.goBackFromDetail()
                try await settle(host.controller.view)
            }
            let returned = try XCTUnwrap(routeScroll(in: host.controller.view, route: "recent"))
            XCTAssertTrue(returned === scroll)
            XCTAssertEqual(returned.contentView.bounds.origin.y, original, accuracy: 2,
                           "A short loading placeholder must not overwrite the saved offset")
        }
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testWidenedCatalogSearchKeepsItsSourceScrollViewUntilCancel() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        for route in ["movies", "series", "other", "recent"] {
            model.navigate(to: route, level: .shelf)
            try await waitUntil("The selected catalog is live") { model.serverBrowseComplete && !model.serverBrowseLoading }
            try await settle(view)
            let source = try XCTUnwrap(routeScroll(in: view, route: route))
            let offset = try await scrollToFraction(0.48, scroll: source, in: view)
            let feed = model.searchFeedID
            let seriesGridID = model.seriesListGrid?.id
            XCTAssertTrue(SeatNavigation().requestSearch(model: model))
            for scope in ["searchList", "searchServer"] {
                if scope != model.page { model.navigate(to: scope) }
                try await settle(view)
                XCTAssertTrue(routeScroll(in: view, route: route) === source, route)
                XCTAssertEqual(source.contentView.bounds.origin.y, offset, accuracy: 2)
                XCTAssertEqual(model.searchFeedID, feed)
                XCTAssertEqual(model.seriesListGrid?.id, seriesGridID)
                XCTAssertNil(model.seriesPosterGrid)
                let search = try XCTUnwrap(routeScroll(in: view, route: scope))
                let center = CGPoint(x: search.bounds.midX, y: search.bounds.midY)
                let hit = view.hitTest(search.convert(center, to: try XCTUnwrap(view.superview)))
                XCTAssertTrue(hit?.enclosingScrollView === search, "Only the search overlay accepts input")
            }
            model.cancelSearch()
            try await settle(view)
            XCTAssertEqual(model.page, route)
            XCTAssertTrue(routeScroll(in: view, route: route) === source)
            XCTAssertEqual(source.contentView.bounds.origin.y, offset, accuracy: 2)
            XCTAssertEqual(model.searchFeedID, feed)
        }
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
    }

    func testSearchReturnsToItsScrollOffsetAfterPlaybackCloseRefreshBehindDetail() async throws {
        let fixture = makeFixture(countPerLibrary: 66)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        model.searchTerm = "合成内容"
        model.navigate(to: "searchServer")
        try await waitUntil("Both search pages of both authorized libraries should load") { model.serverBrowseComplete }
        XCTAssertEqual(model.serverBrowseCatalogItems.count, 132)
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(routeScroll(in: host.controller.view, route: "searchServer"))
        let offset = try await scrollToFraction(0.6, scroll: scroll, in: host.controller.view)
        model.showDetail(try XCTUnwrap(model.serverBrowseCatalogItems.first { $0.type == "Movie" }))
        try await waitUntil("Detail should load") { !model.detailLoading }
        fixture.server.configure(delay: 0.1)
        model.refresh(preservingHomeRecommendations: true)
        try await settle(host.controller.view)
        try await waitUntil("Playback-close refresh should finish") { model.catalogComplete && model.serverBrowseComplete && !model.detailLoading }
        model.navigateBack()
        try await settle(host.controller.view)
        XCTAssertEqual(model.page, "searchServer")
        XCTAssertEqual(model.searchTerm, "合成内容")
        let restored = try XCTUnwrap(routeScroll(in: host.controller.view, route: "searchServer"))
        XCTAssertEqual(restored.contentView.bounds.origin.y, offset, accuracy: 2)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testLosingALibraryDoesNotWidenAnActiveFavoritesCategorySearch() async throws {
        let fixture = makeFixture(countPerLibrary: 12)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        model.navigate(to: "favorites")
        try await waitUntil("All selected libraries") { model.serverBrowseComplete && !model.serverBrowseLoading }
        model.navigate(to: "favorites", level: .favorites(.movies))
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        model.editSearchDraft("合成内容")
        XCTAssertTrue(model.submitSearchDraft())
        XCTAssertEqual(Set(model.searchResults().map(\.type)), ["Movie"])
        let remaining = try XCTUnwrap(model.selectedLibrary)
        model.libraries = [remaining]
        XCTAssertFalse(model.canNavigateBack)
        XCTAssertTrue(model.recentSearches.isEmpty)
        try await waitUntil("Narrower access") { model.serverBrowseComplete && !model.serverBrowseLoading }
        XCTAssertTrue(model.serverBrowseCatalogItems.contains { $0.type != "Movie" })
        let results = model.searchResults()
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy { $0.type == "Movie" && $0.id.hasPrefix(remaining.id + "-") })
        XCTAssertEqual(model.browseLevel, .favorites(.movies))
        XCTAssertEqual(model.searchSource, .favorites)
        await model.shutdown()
    }

    func testFavoritesDrillDownKeepsCategoryAcrossDetailAndSearchAndReturnsToOverview() async throws {
        let fixture = makeFixture(countPerLibrary: 18)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let (view, close) = openAccessibleWindow(model)
        defer { close() }
        try await loadHome(model)
        try await settle(view)
        try press("navigation-favorites", in: view)
        try await waitUntil("Mixed favorites should load") { model.serverBrowseComplete && !model.serverBrowseLoading }
        try await settle(view)
        XCTAssertTrue(model.canNavigateBack)
        XCTAssertFalse(model.displaysBackButton)
        XCTAssertNil(browseControl("toolbar-back", in: view))
        XCTAssertNotNil(browseControl("toolbar-tabs", in: view))
        let overview = model.browseItems(for: .favorites)
        let movies = overview.filter { $0.type == "Movie" }
        XCTAssertGreaterThan(overview.count, movies.count)
        try press("favorites-all-movies", in: view)
        try await settle(view)
        XCTAssertEqual(model.browseLevel, .favorites(.movies))
        XCTAssertTrue(model.displaysBackButton)
        XCTAssertNil(browseControl("favorites-all-movies", in: view))
        XCTAssertNil(browseControl("toolbar-tabs", in: view))
        XCTAssertEqual(model.browseItems(for: .favorites).map(\.id), movies.map(\.id))
        let id = try XCTUnwrap(movies.first?.id)
        try press("detail-entry-" + DetailSourceKey(kind: "server-favorites", itemID: id).id, in: view)
        try await waitUntil("Favorite detail should settle") { model.detail?.id == id && !model.detailLoading }
        try await settle(view)
        try press("toolbar-back", in: view)
        try await settle(view)
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.browseLevel, .favorites(.movies))
        let sourceScroll = try XCTUnwrap(routeScroll(in: view, route: "favorites"))
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        try await settle(view)
        XCTAssertTrue(routeScroll(in: view, route: "favorites") === sourceScroll,
                      "The search panel must not slide its source list away or rebuild it")
        XCTAssertNil(browseControl("toolbar-back", in: view))
        XCTAssertNil(browseControl("detail-entry-" + DetailSourceKey(kind: "server-favorites", itemID: id).id, in: view))
        let searchRows = try XCTUnwrap(routeScroll(in: view, route: "searchList")?.documentView)
        XCTAssertNil(probe(in: searchRows, identifier: "favorites-heading-电影"), "The selected category is already in the scope")
        XCTAssertFalse(browseLabels(in: view).contains("普通片库目录可能不包含已收藏的单集。"))
        XCTAssertEqual(model.page, "searchList")
        XCTAssertFalse(model.displaysBackButton)
        XCTAssertEqual(model.searchResults().map(\.id), movies.map(\.id))
        model.editSearchDraft("合成内容")
        XCTAssertTrue(model.submitSearchDraft())
        XCTAssertEqual(model.searchResults().map(\.id), movies.map(\.id))
        model.cancelSearch()
        try await settle(view)
        XCTAssertTrue(routeScroll(in: view, route: "favorites") === sourceScroll)
        XCTAssertEqual(model.browseLevel, .favorites(.movies))
        try press("toolbar-back", in: view)
        try await settle(view)
        XCTAssertFalse(model.displaysBackButton)
        XCTAssertEqual(model.browseLevel, .root)
        XCTAssertEqual(model.browseItems(for: .favorites).map(\.id), overview.map(\.id))
        XCTAssertNotNil(browseControl("favorites-all-movies", in: view))
        model.navigateForward()
        XCTAssertEqual(model.browseLevel, .favorites(.movies))
        model.navigate(to: "favorites")
        XCTAssertEqual(model.browseLevel, .root)
        XCTAssertFalse(model.displaysBackButton)
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        XCTAssertEqual(model.searchResults().map(\.id), overview.map(\.id))
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
        await model.shutdown()
    }

    func testListSearchPreservesFavoriteSectionsAndServerOrderWithinEachType() async throws {
        let fixture = makeFixture(countPerLibrary: 6)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        model.navigate(to: "favorites")
        try await waitUntil("The mixed favorites from both libraries must load") { model.serverBrowseComplete }
        let view = host.controller.view
        let expected = routeItems(model, route: "favorites")
        XCTAssertEqual(Set(expected.map(\.type)), ["Movie", "Series", "Video"])
        for phase in 0..<4 {
            if phase == 1 { XCTAssertTrue(SeatNavigation().requestSearch(model: model)) }
            if phase == 2 {
                model.editSearchDraft("合成内容")
                XCTAssertTrue(model.submitSearchDraft())
            }
            if phase == 3 { model.cancelSearch() }
            try await settle(view)
            XCTAssertEqual(model.page, phase == 1 || phase == 2 ? "searchList" : "favorites")
            let items = model.page == "favorites" ? model.browseItems(for: .favorites) : model.searchResults()
            XCTAssertEqual(SearchPresentation.groups(items).flatMap(\.items), expected)
            let activeRows = try XCTUnwrap(routeScroll(in: view, route: model.page)?.documentView)
            XCTAssertNotNil(probe(in: activeRows, identifier: "favorites-heading-电影"))
        }
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testInlineReturnKeepsFilteredResultsAndListSearchRestoresScroll() async throws {
        let fixture = makeFixture()
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        model.navigate(to: "library")
        model.favoritesOnly = true
        model.sortOrder = .nameDescending
        let view = host.controller.view
        try await settle(view)
        func inlineField(in node: NSView) -> NSTextField? {
            if let field = node as? NSTextField, field.isEditable, field.placeholderString == "在此列表查找" { return field }
            return node.subviews.lazy.compactMap { inlineField(in: $0) }.first
        }
        let field = try XCTUnwrap(inlineField(in: view))
        XCTAssertTrue(host.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("movies 合成", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(view)
        let visible = model.displayedItems
        XCTAssertEqual(visible.count, 18)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await settle(view)
        XCTAssertEqual(model.page, "searchList")
        XCTAssertEqual(model.recentSearches, ["movies 合成"])
        XCTAssertEqual(model.searchResults(), visible)
        func destinationField(in node: NSView) -> NSSearchField? {
            if let field = node as? NSSearchField, field.isEditable { return field }
            return node.subviews.lazy.compactMap { destinationField(in: $0) }.first
        }
        let destination = try XCTUnwrap(destinationField(in: view))
        XCTAssertEqual(destination.stringValue, "movies 合成")
        XCTAssertTrue(try XCTUnwrap(destination.currentEditor()) === host.window.firstResponder)
        XCTAssertNil(field.currentEditor())
        XCTAssertNotNil(probe(in: view, identifier: "search-results-grid"))
        model.cancelSearch()
        XCTAssertEqual(model.query, "movies 合成")
        XCTAssertTrue(model.favoritesOnly)
        XCTAssertEqual(model.sortOrder, .nameDescending)
        model.openLibraryRecent()
        try await settle(view)
        let recent = try XCTUnwrap(routeScroll(in: view, route: "libraryRecent"))
        let offset = try await scrollToFraction(0.44, scroll: recent, in: view)
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        try await settle(view)
        XCTAssertEqual(model.searchResults().count, 36)
        let search = try XCTUnwrap(routeScroll(in: view, route: "searchList"))
        XCTAssertEqual(search.contentView.bounds.origin.y, 0, accuracy: 2)
        _ = try await scrollToFraction(0.72, scroll: search, in: view)
        model.cancelSearch()
        try await settle(view)
        let restored = try XCTUnwrap(routeScroll(in: view, route: "libraryRecent"))
        XCTAssertEqual(restored.contentView.bounds.origin.y, offset, accuracy: 2)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    func testHomeDefersOffscreenPostersAndKeepsTheirPositionOnReturn() async throws {
        var profile = viewProfile()
        profile.applicationPreferences.showHomeRecommendations = true
        profile.applicationPreferences.autoRotateHomeRecommendations = false
        profile.applicationPreferences.showRecentlyAdded = true
        let fixture = makeFixture(countPerLibrary: 18, storage: ServerBrowseViewStorage(profile))
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        ServerBrowseViewProtocol.handler = { request in
            let reply = fixture.server.reply(to: request)
            guard request.url?.path.hasSuffix("/Items") == true,
                  var rows = reply.body["Items"] as? [[String: Any]], !rows.isEmpty else { return reply }
            rows[0]["BackdropImageTags"] = ["synthetic-hero"]
            var body = reply.body
            body["Items"] = rows
            return .init(body: body)
        }
        try await loadHome(model)
        XCTAssertFalse(model.homeRecommendations.isEmpty)
        let (view, close) = openAccessibleWindow(model, size: NSSize(width: 1170, height: 820))
        defer { close() }
        try await settle(view)
        XCTAssertFalse(model.displayedContinuing.isEmpty)
        let first = try XCTUnwrap(model.browseItems(for: .libraryRecent).first)
        let id = "detail-entry-" + DetailSourceKey(kind: "home-recent", itemID: first.id).id
        func carousel(_ node: NSView) -> HomeCarouselScrollInput.Probe? {
            (node as? HomeCarouselScrollInput.Probe) ?? node.subviews.lazy.compactMap(carousel).first
        }
        let scroll = try XCTUnwrap(carousel(view)?.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let originalHeight = document.bounds.height
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1)
        if NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled || NSApp.isFullKeyboardAccessEnabled {
            XCTAssertNotNil(browseControl(id, in: view), "Assistive navigation must not wait for a scroll")
        } else {
            XCTAssertNil(browseControl(id, in: view), "The next shelf lies below the visible resume cards")
        }
        let offset = try await scrollToFraction(1, scroll: scroll, in: view)
        let card = try XCTUnwrap(browseControl(id, in: view))
        let frame = try XCTUnwrap((card as AnyObject).accessibilityFrame?())
        XCTAssertTrue(try XCTUnwrap(view.window).frame.contains(frame) && !frame.isEmpty)
        XCTAssertEqual(document.bounds.height, originalHeight, accuracy: 2, "Mounting the row must not change the scroll range")
        try press(id, in: view)
        try await waitUntil("The first recent poster must open its own detail") { model.detail?.id == first.id }
        try await settle(view)
        try press("toolbar-back", in: view)
        try await settle(view)
        XCTAssertNil(model.detail)
        XCTAssertNotNil(browseControl(id, in: view))
        XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 2)
        await model.shutdown()
    }

    func testPreparedFavoritesLayOutOnlySmallAuthorizedRowsAndWaitForSelectionBeforeLoadingPictures() async throws {
        try await checkPreparedFavorites(select: false)
        try await checkPreparedFavorites(select: true)
    }

    private func checkPreparedFavorites(select: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ContinuingCache(directory: directory)
        let fixture = makeFixture(countPerLibrary: 3, cache: cache)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let connection = try XCTUnwrap(model.connection)
        let data = try JSONSerialization.data(withJSONObject: ["Id": "preview", "Type": "Movie", "Name": "合成电影",
            "ImageTags": ["Primary": "v1"], "UserData": ["IsFavorite": true]])
        let item = try JSONDecoder().decode(MediaItem.self, from: data)
        cache.saveBrowse(.init(libraryIDs: ["movies", "series"], items: [item]), scope: .favorites, for: connection)
        let saved = await cache.loadBrowse(.favorites, for: connection)
        XCTAssertEqual(saved?.items.map(\.id), ["preview"])
        let (view, close) = openAccessibleWindow(model)
        defer { close() }
        try await loadHome(model)
        try await waitUntil("Small authorized preview") { model.preparedFavorites != nil }
        try await settle(view)
        XCTAssertEqual(model.page, "home")
        XCTAssertTrue(model.serverBrowseCatalogItems.isEmpty)
        let scroll = try XCTUnwrap(routeScroll(in: view, route: "favorites"))
        let id = "detail-entry-" + DetailSourceKey(kind: "server-favorites", itemID: item.id).id
        XCTAssertNil(browseControl(id, in: view))
        XCTAssertNil(browseControl("favorites-all-movies", in: view))
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty, "A background layout must not request a poster")
        if !select {
            XCTAssertTrue(SeatNavigation().requestSearch(model: model))
            try await settle(view)
            XCTAssertNil(routeScroll(in: view, route: "favorites"))
            model.cancelSearch()
            try await settle(view)
            XCTAssertNil(routeScroll(in: view, route: "favorites"))
            XCTAssertFalse(fixture.server.unexpectedPaths.contains { $0.hasSuffix("/preview/Images/Primary") })
            await model.shutdown()
            return
        }
        fixture.server.configure(delay: 0.25)
        model.navigate(to: "favorites")
        try await settle(view)
        XCTAssertTrue(routeScroll(in: view, route: "favorites") === scroll)
        XCTAssertNotNil(browseControl(id, in: view))
        try await waitUntil("The visible card may request its image") {
            fixture.server.unexpectedPaths.contains { $0.hasSuffix("/preview/Images/Primary") }
        }
        try await waitUntil("Fresh response replaces the local preview") { !model.serverBrowseLoading && model.serverBrowseComplete }
        try await settle(view)
        XCTAssertNil(browseControl(id, in: view))
        XCTAssertNotNil(browseControl("favorites-all-movies", in: view))
        await model.shutdown()
    }

    func testFavoritesLayoutBudgetSeparatesPreparedRowsFromVisitedOverviews() async throws {
        for (previewCount, liveCount) in [(8, 24), (9, 26)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let cache = ContinuingCache(directory: directory)
            let fixture = makeFixture(countPerLibrary: liveCount, cache: cache)
            defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
            let model = fixture.model
            let connection = try XCTUnwrap(model.connection)
            let items = try (0..<previewCount).map { index in
                let data = try JSONSerialization.data(withJSONObject: [
                    "Id": "preview-\(index)", "Type": "Movie", "Name": "合成电影 \(index)",
                    "UserData": ["IsFavorite": true]
                ])
                return try JSONDecoder().decode(MediaItem.self, from: data)
            }
            cache.saveBrowse(.init(libraryIDs: ["movies", "series"], items: items), scope: .favorites, for: connection)
            try await loadHome(model)
            try await waitUntil("Even a larger preview can supply data") { model.preparedFavorites != nil }
            XCTAssertEqual(model.preparedFavorites?.items.count, previewCount)
            XCTAssertEqual(model.retainedFavorites?.entry.items.count, previewCount == 8 ? 8 : nil)
            model.navigate(to: "favorites")
            try await waitUntil("The full response must replace all preview items") {
                model.serverBrowseComplete && !model.serverBrowseLoading
            }
            XCTAssertEqual(Set(model.serverBrowseCatalogItems.map(\.id)), fixture.server.expectedIDs(route: "favorites"))
            XCTAssertEqual(model.serverBrowseCatalogItems.count, liveCount)
            model.navigate(to: "home")
            XCTAssertEqual(model.retainedFavorites?.entry.items.count, liveCount == 24 ? 24 : nil)
            await model.shutdown()
        }
    }

    func testSmallFavoritesStayMountedOnlyAcrossPeerTabsAndRecheckPermissions() async throws {
        let fixture = makeFixture(countPerLibrary: 3)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let (view, close) = openAccessibleWindow(model)
        defer { close() }
        try await settle(view)
        XCTAssertNil(routeScroll(in: view, route: "favorites"))
        let id = "detail-entry-" + DetailSourceKey(kind: "server-favorites", itemID: "movies-0").id
        try press("navigation-favorites", in: view)
        try await waitUntil("Verified favorites") { model.serverBrowseComplete && !model.serverBrowseLoading }
        try await settle(view)
        let grid = try XCTUnwrap(routeScroll(in: view, route: "favorites"))
        XCTAssertNotNil(browseControl(id, in: view))
        try press("navigation-home", in: view)
        try await settle(view)
        XCTAssertTrue(routeScroll(in: view, route: "favorites") === grid)
        XCTAssertNil(browseControl(id, in: view))
        XCTAssertNil(browseControl("favorites-all-movies", in: view))
        let center = CGPoint(x: grid.bounds.midX, y: grid.bounds.midY)
        let hit = view.hitTest(grid.convert(center, to: view.superview))
        XCTAssertFalse(hit === grid || hit?.isDescendant(of: grid) == true)
        let responder = view.window?.firstResponder as? NSView
        XCTAssertFalse(responder === grid || responder?.isDescendant(of: grid) == true)
        try press("navigation-favorites", in: view)
        try await settle(view)
        XCTAssertTrue(routeScroll(in: view, route: "favorites") === grid)
        XCTAssertNotNil(browseControl(id, in: view))
        try await waitUntil("The second selection still verifies the feed") { !model.serverBrowseLoading && model.serverBrowseComplete }
        try press("navigation-home", in: view)
        try await settle(view)
        XCTAssertTrue(routeScroll(in: view, route: "favorites") === grid)
        model.refreshFromToolbar()
        XCTAssertTrue(model.isToolbarRefreshing)
        try await waitUntil("The explicit Home refresh has finished") { !model.isToolbarRefreshing }
        try await settle(view)
        XCTAssertNil(model.retainedFavorites, "A completed Home refresh must not resurrect the hidden grid")
        XCTAssertNil(routeScroll(in: view, route: "favorites"))
        try press("navigation-favorites", in: view)
        try await waitUntil("Refresh did not disable favorites") { model.serverBrowseComplete && !model.serverBrowseLoading }
        try await settle(view)
        let next = try XCTUnwrap(routeScroll(in: view, route: "favorites"))
        XCTAssertFalse(next === grid)
        try press("navigation-home", in: view)
        try await settle(view)
        XCTAssertTrue(routeScroll(in: view, route: "favorites") === next)
        XCTAssertTrue(SeatNavigation().requestSearch(model: model))
        try await settle(view)
        XCTAssertNil(routeScroll(in: view, route: "favorites"))
        model.cancelSearch()
        try await settle(view)
        XCTAssertNil(routeScroll(in: view, route: "favorites"))
        ServerBrowseViewProtocol.handler = { request in
            if request.url?.lastPathComponent == "Views" { return .init(body: ["Items": []]) }
            return fixture.server.reply(to: request)
        }
        model.navigate(to: "favorites")
        try await waitUntil("The NAS can revoke all previously visible libraries") { !model.serverBrowseLoading && model.libraries.isEmpty }
        try await settle(view)
        XCTAssertNil(browseControl(id, in: view))
        model.navigate(to: "home")
        try await settle(view)
        XCTAssertNil(routeScroll(in: view, route: "favorites"))
        XCTAssertNil(browseControl(id, in: view))
        await model.shutdown()
    }

    func testLeavingFavoritesCategoryOrDetailDoesNotBuildAnInvisibleOverview() async throws {
        let fixture = makeFixture(countPerLibrary: 3)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let (view, close) = openAccessibleWindow(model)
        defer { close() }
        for fromCategory in [true, false] {
            model.navigate(to: "favorites")
            try await waitUntil("Verified favorites") { model.serverBrowseComplete && !model.serverBrowseLoading }
            try await settle(view)
            if fromCategory {
                try press("favorites-all-movies", in: view)
                try await settle(view)
                XCTAssertEqual(model.browseLevel, .favorites(.movies))
            } else {
                try press("detail-entry-" + DetailSourceKey(kind: "server-favorites", itemID: "movies-0").id, in: view)
                try await waitUntil("Detail reached") { model.detail?.id == "movies-0" }
                try await settle(view)
            }
            model.navigate(to: "home")
            try await settle(view)
            XCTAssertEqual(model.browseLevel, .root)
            XCTAssertNil(model.detail)
            XCTAssertNil(model.retainedFavorites)
            XCTAssertNil(routeScroll(in: view, route: "favorites"))
        }
        await model.shutdown()
    }

    func testUnfilledRecommendationsAlreadyReserveTheirScrollRangeAndRefreshShapes() async throws {
        let fixture = makeFixture(countPerLibrary: 30)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        model.navigate(to: "searchLibrary")
        let items = model.searchPresentation().items
        XCTAssertEqual(items.count, 24)
        let size = CGSize(width: 930, height: 650)
        var shapes: [CGRect] = []
        var hasTitles = false
        func grid(paused: Bool) -> some View {
            ScrollView {
                RecommendationGrid(model: model, items: items, size: model.applicationPreferences.posterSize,
                                   caption: .secondary, visit: model.searchVisitID, restoring: false)
                    .disabled(paused)
            }
            .shelfRefreshViewport(size)
            .onPreferenceChange(ShelfRefreshRegionsKey.self) { regions in
                shapes = regions.filter { $0.cornerRadius == 9 }.map(\.frame)
                // Only mounted cards publish a title region. The poster
                // rectangles on their own cannot distinguish the two phases.
                hasTitles = regions.contains { $0.cornerRadius == 6 }
            }
        }

        // Freeze the opening layout before the first batch. A refresh can
        // snapshot these exact regions even if the user hasn't seen artwork.
        let host = NSHostingController(rootView: grid(paused: true))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        host.view.frame = CGRect(origin: .zero, size: size)
        defer { window.contentViewController = nil; window.close() }
        try await settle(host.view)
        let scroll = try XCTUnwrap(probe(in: host.view, identifier: "search-results-grid")?.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let initial = shapes
        let initialHeight = document.bounds.height
        let immediate = NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled ||
            NSApp.isFullKeyboardAccessEnabled
        XCTAssertEqual(hasTitles, immediate, "Only assistive navigation should bypass the paused opening batch")
        XCTAssertGreaterThan(initialHeight, size.height + 200)
        XCTAssertGreaterThan(Set(initial.map(\.minY)).count, 1, "More than one visible row needs refresh coverage")
        // A new first batch can be cancelled while the toolbar is taking
        // focus. It must not fill a covered grid or consume the next opening.
        host.rootView = grid(paused: false)
        host.view.layoutSubtreeIfNeeded()
        host.rootView = grid(paused: true)
        host.view.layoutSubtreeIfNeeded()
        try await settle(host.view)
        XCTAssertEqual(hasTitles, immediate)
        XCTAssertEqual(document.bounds.height, initialHeight, accuracy: 2)
        XCTAssertEqual(initial.count, shapes.count)
        host.rootView = grid(paused: false)
        try await waitUntil("The unpaused grid must replace its reservations with real cards") {
            host.view.layoutSubtreeIfNeeded()
            return hasTitles
        }
        try await settle(host.view)
        XCTAssertTrue(probe(in: host.view, identifier: "search-results-grid")?.enclosingScrollView === scroll)
        XCTAssertEqual(document.bounds.height, initialHeight, accuracy: 2)
        XCTAssertEqual(initial.count, shapes.count)
        for (before, after) in zip(initial, shapes) {
            XCTAssertEqual(before.minX, after.minX, accuracy: 1)
            XCTAssertEqual(before.minY, after.minY, accuracy: 1)
            XCTAssertEqual(before.height, after.height, accuracy: 1)
        }
        await model.shutdown()
    }

    func testRecommendationGridKeepsLastCardReachableAcrossResizeReturnAndBatchChange() async throws {
        let fixture = makeFixture(countPerLibrary: 30)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        try await loadHome(model)
        let (view, close) = openAccessibleWindow(model)
        defer { close() }
        let window = try XCTUnwrap(view.window)
        model.navigate(to: "searchLibrary")
        try await settle(view)
        let first = model.searchPresentation().items
        XCTAssertEqual(first.count, 24)
        let scroll = try XCTUnwrap(probe(in: view, identifier: "search-results-grid")?.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let last = try XCTUnwrap(first.last)
        func card(_ item: MediaItem) -> String {
            "detail-entry-" + DetailSourceKey(kind: "search", itemID: item.id).id
        }
        for width in [1607.0, 930.0] {
            window.setContentSize(NSSize(width: width, height: 650))
            try await settle(view)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: document.bounds.height - scroll.contentView.bounds.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(view)
            let button = try XCTUnwrap(browseControl(card(last), in: view))
            let bounds = try XCTUnwrap(button.value(forKey: "accessibilityFrame") as? NSRect)
            let viewport = window.convertToScreen(scroll.contentView.convert(scroll.contentView.bounds, to: nil))
            XCTAssertGreaterThan(bounds.height, 140)
            XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(bounds), "\(viewport) should contain \(bounds)")
        }
        let offset = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(offset, 300)
        try press(card(last), in: view)
        try await waitUntil("Last recommendation must open its own detail") { model.detail?.id == last.id }
        try await settle(view)
        try press("toolbar-back", in: view)
        try await settle(view)
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.searchPresentation().items, first)
        XCTAssertTrue(probe(in: view, identifier: "search-results-grid")?.enclosingScrollView === scroll)
        XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 2)

        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(view)
        try press("search-recommendations-refresh", in: view)
        try await settle(view)
        let next = model.searchPresentation().items
        XCTAssertEqual(next.count, 24)
        XCTAssertEqual(next.prefix(6).map(\.id), model.searchDirectory.suffix(6).map(\.id))
        let head = try XCTUnwrap(next.first)
        try press(card(head), in: view)
        try await waitUntil("A batch change must update the visible action") { model.detail?.id == head.id }
        await model.shutdown()
    }

    func testDedicatedSearchFieldWaitsForReturnBeforeReplacingRecommendations() async throws {
        let fixture = makeFixture(countPerLibrary: 4)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        model.navigate(to: "searchLibrary")
        let view = host.controller.view
        try await settle(view)
        func searchField(in node: NSView) -> NSTextField? {
            if let field = node as? NSTextField, field.isEditable, field.placeholderString == "搜索" { return field }
            return node.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        let field = try XCTUnwrap(searchField(in: view))
        XCTAssertTrue(host.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let unmatched = "UNMATCHED-SEAT-MERGE"
        editor.insertText(unmatched, replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(view)
        XCTAssertEqual(model.searchDraft, unmatched)
        XCTAssertTrue(model.searchTerm.isEmpty)
        XCTAssertFalse(model.items.isEmpty)
        XCTAssertNil(probe(in: view, identifier: "search-complete-empty"))

        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await settle(view)
        XCTAssertEqual(model.searchTerm, unmatched)
        XCTAssertNotNil(probe(in: view, identifier: "search-complete-empty"))
    }

    func testSearchReportsNoMatchingFilmOnlyAfterServerCatalogSucceeds() async throws {
        let fixture = makeFixture(countPerLibrary: 0)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        fixture.server.configure(status: 500)
        model.searchTerm = "Missing title"
        model.navigate(to: "searchServer")
        try await waitUntil("Search should expose a failed catalog read") { model.serverBrowseError != nil }
        try await settle(host.controller.view)
        XCTAssertNil(probe(in: host.controller.view, identifier: "search-complete-empty"))
        fixture.server.configure(status: 200)
        model.refreshServerBrowse()
        try await waitUntil("Retry should finish reading the empty catalog") { model.serverBrowseComplete }
        try await settle(host.controller.view)
        let view = host.controller.view
        let label = try XCTUnwrap(probe(in: view, identifier: "search-complete-empty"))
        let scroll = try XCTUnwrap(routeScroll(in: view, route: "searchServer"))
        let frame = label.convert(label.bounds, to: scroll)
        XCTAssertEqual(frame.midX, scroll.bounds.midX, accuracy: 1)
        XCTAssertEqual(frame.midY, scroll.bounds.midY, accuracy: 1)
    }

    func testEmptySeriesFilterOnCachedMovieCatalogShowsOnlyRefreshError() async throws {
        let fixture = makeFixture(countPerLibrary: 1)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await loadHome(model)
        model.navigate(to: "series")
        try await waitUntil("The movie-only catalog is complete") { model.serverBrowseComplete && !model.serverBrowseLoading }
        try await settle(view)
        XCTAssertEqual(model.serverBrowseCatalogItems.count, 2)
        XCTAssertTrue(model.browseItems(for: .series).isEmpty)
        try assertRenderedState("empty", route: "series", in: view)
        fixture.server.configure(status: 503)
        model.refreshServerBrowse()
        try await waitUntil("Retry failed but the catalog survived") { !model.serverBrowseLoading && model.serverBrowseError != nil }
        try await settle(view)
        XCTAssertEqual(model.serverBrowseCatalogItems.count, 2)
        try assertRenderedState("error", route: "series", in: view)
        XCTAssertNil(probe(in: view, identifier: "server-browse-state-series-empty"))
        await model.shutdown()
    }

    func testServerBrowseLoadingEmptyFailureAndRetryHaveRenderedStates() async throws {
        try await assertServerBrowseStates(route: "recent", expectedCount: 72)
        try await assertServerBrowseStates(route: "favorites", expectedCount: 36)
    }

    private func assertServerBrowseStates(route: String, expectedCount: Int) async throws {
        let fixture = makeFixture(countPerLibrary: 0)
        defer { fixture.session.invalidateAndCancel(); ServerBrowseViewProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await loadHome(model)
        fixture.server.configure(delay: 0.2)
        model.page = route
        XCTAssertTrue(model.serverBrowseLoading)
        try await settle(host.controller.view)
        try assertRenderedState("loading", route: route, in: host.controller.view)
        try await waitUntil("An empty feed should finish without being an error") { model.serverBrowseComplete && !model.serverBrowseLoading }
        try await settle(host.controller.view)
        XCTAssertNil(model.serverBrowseError)
        try assertRenderedState("empty", route: route, in: host.controller.view)

        fixture.server.configure(countPerLibrary: 36, status: 500, delay: 0.04)
        model.refreshServerBrowse()
        try await waitUntil("A failed feed must stop loading and expose its failure") { !model.serverBrowseLoading && model.serverBrowseError != nil }
        try await settle(host.controller.view)
        XCTAssertFalse(model.serverBrowseComplete)
        try assertRenderedState("error", route: route, in: host.controller.view)
        XCTAssertNil(probe(in: host.controller.view, identifier: "server-browse-state-\(route)-empty"),
                     "A network failure must not be presented as an empty media collection")

        fixture.server.configure(status: 200)
        model.refreshServerBrowse()
        try await waitUntil("Retry should recover the complete feed") { model.serverBrowseComplete && !model.serverBrowseLoading }
        try await settle(host.controller.view)
        XCTAssertNil(model.serverBrowseError)
        let items = routeItems(model, route: route)
        XCTAssertEqual(items.count, expectedCount)
        XCTAssertNil(probe(in: host.controller.view, identifier: "server-browse-state-\(route)-error"))
        let scroll = try XCTUnwrap(routeScroll(in: host.controller.view, route: route))
        try await assertTailVisible(try XCTUnwrap(items.last).id, route: route, scroll: scroll, in: host.controller.view)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    private func viewProfile() -> SavedApplication {
        let connection = ServerConnection(kind: .emby, name: "独立浏览页 · 合成服务器", baseURL: URL(string: "https://server-browse.invalid")!,
                                          serverID: "fixture-server", userID: "fixture-user", username: "fixture-only",
                                          libraryIDs: ["movies", "series", "removed"])
        var saved = SavedApplication()
        saved.connections = [connection]; saved.selectedID = connection.id
        saved.applicationPreferences.showHomeRecommendations = false
        saved.applicationPreferences.showRecentlyAdded = false
        return saved
    }

    private func makeFixture(countPerLibrary: Int = 36, storage: (any ApplicationPersisting)? = nil,
                             cache: ContinuingCache? = nil)
        -> (model: ApplicationModel, session: URLSession, server: ServerBrowseViewServer) {
        let server = ServerBrowseViewServer(countPerLibrary: countPerLibrary)
        ServerBrowseViewProtocol.handler = { server.reply(to: $0) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ServerBrowseViewProtocol.self]
        let session = URLSession(configuration: configuration)
        let credentials = CredentialAccess(read: { _ in "synthetic-token" },
                                           save: { _, _ in XCTFail("Browsing must not write credentials") },
                                           remove: { _ in XCTFail("Browsing must not remove credentials") })
        let model = ApplicationModel(storage: storage ?? ServerBrowseViewStorage(viewProfile()), credentials: credentials,
                                     clientFactory: { MediaServerClient(connection: $0, token: $1, deviceID: $2, session: session) },
                                     subtitleArchive: SubtitleArchive(directory: FileManager.default.temporaryDirectory
                                        .appendingPathComponent("seat-server-browse-unused-\(UUID().uuidString)", isDirectory: true)),
                                     continuingCache: cache)
        return (model, session, server)
    }

    private func loadHome(_ model: ApplicationModel) async throws {
        model.refresh()
        try await waitUntil("Synthetic home should load through the real client") { model.catalogComplete && model.homeContentReady }
        XCTAssertEqual(Set(model.libraries.map(\.id)), ["movies", "series"])
    }

    private func routeItems(_ model: ApplicationModel, route: String) -> [MediaItem] {
        switch route {
        case "recent": return model.serverRecentItems
        case "continuing": return model.serverContinuingItems
        case "favorites":
            // Favorites retains the server order inside each media type.
            let source = model.serverBrowseCatalogItems
            return ["Movie", "Series", "Episode"].flatMap { type in source.filter { $0.type == type } }
                + source.filter { !["Movie", "Series", "Episode"].contains($0.type) }
        case "movies": return model.serverBrowseCatalogItems.filter { $0.type == "Movie" }
        case "series": return model.serverBrowseCatalogItems.filter { $0.type == "Series" }
        default: return model.serverBrowseCatalogItems.filter { $0.isPlayable && $0.type != "Movie" && $0.type != "Series" }
        }
    }

    private func makeHost(_ model: ApplicationModel, titled: Bool = false, libraryKeyboard: LibraryKeyboardNavigation? = nil,
                          sidebarReport: (([String: CGRect]) -> Void)? = nil)
        -> (controller: NSHostingController<AnyView>, window: NSWindow) {
        _ = NSApplication.shared
        let root = AnyView(SeatRootView(model: model, libraryKeyboard: libraryKeyboard)
            .preferredColorScheme(.dark).tint(SeatStyle.accent)
            .onControlFramesChange { sidebarReport?($0) }
            .transaction { $0.disablesAnimations = true })
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        let size = NSSize(width: 930, height: 650)
        let style: NSWindow.StyleMask = titled ? [.titled, .closable, .resizable, .fullSizeContentView] : [.borderless]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        if titled {
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.toolbarStyle = .unified
            window.toolbar = NSToolbar()
        }
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        controller.view.frame = NSRect(origin: .zero, size: size)
        return (controller, window)
    }

    private func waitUntil(_ message: String, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    private func settle(_ view: NSView) async throws {
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        view.layoutSubtreeIfNeeded()
    }

    private func probe(in view: NSView, identifier: String) -> NSView? {
        if view.identifier?.rawValue == identifier { return view }
        return view.subviews.lazy.compactMap { self.probe(in: $0, identifier: identifier) }.first
    }

    private func routeScroll(in view: NSView, route: String) -> NSScrollView? {
        probe(in: view, identifier: "server-browse-scroll-probe-\(route)")?.enclosingScrollView
    }

    private func scrollToFraction(_ fraction: CGFloat, scroll: NSScrollView, in view: NSView) async throws -> CGFloat {
        let maximum = try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(maximum, 200, "The fixture must genuinely overflow the native clip view")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: maximum * fraction))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(view)
        let actual = scroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(actual, 50)
        return actual
    }

    private func assertTailVisible(_ itemID: String, route: String, scroll: NSScrollView, in view: NSView) async throws {
        let document = try XCTUnwrap(scroll.documentView)
        // Lazy grids refine their height after materializing another screenful.
        // Follow the measured bottom, rather than assuming a fixed row height.
        for _ in 0..<4 {
            let maximum = max(0, document.bounds.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: maximum))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(view)
        }
        let tail = try XCTUnwrap(probe(in: view, identifier: "server-browse-last-item-\(route)-\(itemID)"),
                                "The last real card must exist beyond the old home-rail limits")
        let card = tail.convert(tail.bounds, to: document)
        XCTAssertGreaterThan(card.width, 0)
        XCTAssertGreaterThan(card.height, 0)
        XCTAssertGreaterThan(card.intersection(scroll.documentVisibleRect).height, 0,
                             "The last card must actually be reachable in the native viewport")
        XCTAssertLessThanOrEqual(document.bounds.width, scroll.contentView.bounds.width + 1)
        XCTAssertLessThanOrEqual(card.maxX, document.bounds.maxX + 1)
    }

    private func assertRenderedState(_ state: String, route: String, in view: NSView) throws {
        let stateView = try XCTUnwrap(probe(in: view, identifier: "server-browse-state-\(route)-\(state)"))
        let scroll = try XCTUnwrap(stateView.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let frame = stateView.convert(stateView.bounds, to: document)
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertGreaterThan(frame.intersection(scroll.documentVisibleRect).height, 0,
                             "The \(state) state must occupy the visible content, not merely exist in model state")
    }
}

private final class ServerBrowseViewStorage: ApplicationPersisting {
    private var saved: SavedApplication
    init(_ saved: SavedApplication) { self.saved = saved }
    func load() throws -> SavedApplication { saved }
    func save(_ data: SavedApplication) throws { saved = data }
}

private final class ServerBrowseViewProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        let body: [String: Any]
        var status = 200
        var delay: TimeInterval = 0.04
        var deliveryQueue: DispatchQueue = .global()
    }
    static var handler: ((URLRequest) -> Reply)?
    private let lock = NSLock()
    private var cancelled = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let reply = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        reply.deliveryQueue.asyncAfter(deadline: .now() + reply.delay) { [self] in
            lock.lock(); let stopped = cancelled; lock.unlock()
            guard !stopped else { return }
            do {
                let data = try JSONSerialization.data(withJSONObject: reply.body)
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status,
                    httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
    override func stopLoading() { lock.lock(); cancelled = true; lock.unlock() }
}

/// No fixture request can escape to a network. Unselected and deleted libraries
/// deliberately contain rows, so accidental broad requests cannot look correct.
private final class ServerBrowseViewServer: @unchecked Sendable {
    private let lock = NSLock()
    private var countPerLibrary: Int
    private var status = 200
    private var delay: TimeInterval = 0.04
    private var unknown: [String] = []
    init(countPerLibrary: Int) { self.countPerLibrary = countPerLibrary }
    var unexpectedPaths: [String] { lock.lock(); defer { lock.unlock() }; return unknown }
    func configure(countPerLibrary: Int? = nil, status: Int? = nil, delay: TimeInterval? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let countPerLibrary { self.countPerLibrary = countPerLibrary }
        if let status { self.status = status }
        if let delay { self.delay = delay }
    }
    func expectedIDs(route: String) -> Set<String> {
        lock.lock(); let count = countPerLibrary; lock.unlock()
        let expectedType: String? = ["movies": "Movie", "series": "Series", "other": "Video"][route]
        return Set(["movies", "series"].flatMap { library in
            (0..<count).filter { (expectedType == nil || Self.types[$0 % 3] == expectedType) && (route != "favorites" || $0.isMultiple(of: 2)) }
                .map { "\(library)-\($0)" }
        })
    }
    private static let types = ["Movie", "Series", "Video"]
    private func rows(library: String, count: Int) -> [[String: Any]] {
        (0..<count).map { index in
            ["Id": "\(library)-\(index)", "Name": String(format: "合成内容 %@ %03d", library, index),
             "Type": Self.types[index % 3], "ParentId": library, "ProductionYear": 2026,
             "DateCreated": String(format: "2026-11-%02dT12:%02d:00Z", index % 28 + 1, index),
             "Overview": "独立服务器浏览页验收使用的合成内容。", "Genres": ["剧情"],
             "RunTimeTicks": 54_000_000_000 as Int64,
             "UserData": ["Played": false, "PlaybackPositionTicks": 12_000_000_000 as Int64, "IsFavorite": index.isMultiple(of: 2)]]
        }
    }
    func reply(to request: URLRequest) -> ServerBrowseViewProtocol.Reply {
        let path = request.url?.path ?? ""
        let query = Dictionary((URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        lock.lock(); let count = countPerLibrary, status = self.status, delay = self.delay; lock.unlock()
        if path == "/Users/fixture-user/Views" {
            return .init(body: ["Items": [
                ["Id": "movies", "Name": "合成电影库", "CollectionType": "movies"],
                ["Id": "series", "Name": "合成综合库", "CollectionType": "mixed"],
                ["Id": "private", "Name": "未选择库", "CollectionType": "movies"]
            ]], delay: delay)
        }
        if path == "/Users/fixture-user/Items" || path == "/Users/fixture-user/Items/Resume" {
            let items = query["ParentId"].map { rows(library: $0, count: count) }
                ?? ["movies", "series", "private", "removed"].flatMap { rows(library: $0, count: count) }
            let offset = max(0, Int(query["StartIndex"] ?? "0") ?? 0)
            // A server may return fewer rows than requested. Fifteen forces the
            // new complete feeds to visit real subsequent pages for each library.
            let limit = min(15, max(1, Int(query["Limit"] ?? "60") ?? 60))
            return .init(body: ["Items": Array(items.dropFirst(offset).prefix(limit)), "StartIndex": offset,
                                "TotalRecordCount": items.count], status: status, delay: delay)
        }
        if path.hasPrefix("/Users/fixture-user/Items/"),
           let item = ["movies", "series"].flatMap({ rows(library: $0, count: count) })
                .first(where: { $0["Id"] as? String == request.url?.lastPathComponent }) {
            return .init(body: item, delay: delay)
        }
        lock.lock(); unknown.append(path); lock.unlock()
        return .init(body: [:], status: 404, delay: delay)
    }
}
