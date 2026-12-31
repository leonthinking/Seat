import AppKit
import SwiftUI
import Observation
import XCTest
import SeatCore
@testable import SeatApp

/// Layout-only acceptance using synthetic content. These tests never load the
/// user's application storage, credentials, media servers, or playback engine.
final class BrowseViewLayoutTests: XCTestCase {
    // The sidebar is clamped in the compact window and can use its saved
    // width in the wide one. Add intermediate widths only at a real breakpoint.
    private static let compactAndWideWindows = [NSSize(width: 930, height: 650), NSSize(width: 1607, height: 978)]

    @MainActor
    func testDetailResumeHasOneNamedMenuSeparateFromThePrimaryAction() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }

        let model = try makeFixture()
        model.detail = model.items[0]
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)

        let play = try XCTUnwrap(frames["detail-primary-play"])
        let menu = try XCTUnwrap(frames["detail-more-playback"])
        XCTAssertGreaterThanOrEqual(menu.minX - play.maxX, 8)
        XCTAssertEqual(menu.midY, play.midY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(menu.width, 28)
        XCTAssertGreaterThanOrEqual(menu.height, 28)

        let items = menuItems(in: host.controller.view)
        let more = items.filter { $0.name == "更多播放操作" }
        XCTAssertEqual(more.count, 1, "Expected one localized menu in \(items)")
        let target = try XCTUnwrap(more.first?.frame)
        XCTAssertGreaterThanOrEqual(target.width, 28)
        XCTAssertGreaterThanOrEqual(target.height, 28)
        XCTAssertFalse(items.contains { $0.name == "More" })
        let popup = try XCTUnwrap(playbackMenu(in: host.controller.view))
        XCTAssertTrue(host.window.makeFirstResponder(popup))
        XCTAssertTrue(host.window.firstResponder === popup)
        XCTAssertNotNil(popup.itemArray.first?.image)
        let restart = try XCTUnwrap(popup.item(withTitle: "从头播放"))
        XCTAssertNotNil(restart.target)
        XCTAssertNotNil(restart.action)
        model.launchingPlayback = true
        try await settle(host.controller.view)
        XCTAssertFalse(popup.isEnabled)
        model.launchingPlayback = false
        model.detail = model.items[4]
        try await settle(host.controller.view)
        XCTAssertNil(frames["detail-more-playback"], "A film without saved progress already starts at the beginning")
    }

    @MainActor
    func testIdenticalDetailReplyEnablesNativePlaybackMenuAndRestoresScrollWithoutBroadcast() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model, memory = BrowseScrollMemory()
        model.selectedLibraryID = "movies"
        let connection = try XCTUnwrap(model.connection)
        var row = detailArtworkMovie(id: "identical", hasBackdrop: false, hasPoster: false)
        row["UserData"] = ["PlaybackPositionTicks": 600_000_000]
        row["Overview"] = String(repeating: "合成的长简介。\n", count: 45)
        let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        memory.setOverviewExpanded(true, for: "\(connection.id.uuidString)|\(item.id)")
        let scope = BrowseScrollMemory.recommendationScope(connection, itemID: item.id, seasonID: "")
        let saved: CGFloat = 72
        memory.record(saved, for: scope)

        // Mount the already-open visit so no pending transition or artwork can wake up the controls.
        let delivery = DispatchQueue(label: "identical.detail")
        delivery.suspend()
        var held = true
        defer { if held { delivery.resume() } }
        BrowseLayoutURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/Users/fixture-user/Items/" + item.id)
            return .init(body: row, delay: 0, deliveryQueue: delivery)
        }
        model.showDetail(item, fromHero: true)
        let host = makeHost(model: model, size: NSSize(width: 960, height: 640), memory: memory)
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settleNavigationChange(view)
        let menu = try XCTUnwrap(playbackMenu(in: view))
        let clip = try XCTUnwrap(menu.enclosingScrollView?.contentView)
        func offset() -> CGFloat { clip.bounds.minY - clip.documentRect.minY + clip.contentInsets.top }
        XCTAssertTrue(model.isLoadingPresentedDetailMetadata)
        XCTAssertFalse(menu.isEnabled)
        XCTAssertGreaterThan(clip.documentRect.height - clip.bounds.height, saved)
        XCTAssertEqual(offset(), 0, accuracy: 1)

        var broadcasts = 0
        let observer = model.objectWillChange.sink { _ in broadcasts += 1 }
        defer { observer.cancel() }
        delivery.resume(); held = false
        try await waitUntil("Identical metadata must release the native menu and restore the saved position") {
            !model.detailLoading && self.playbackMenu(in: view)?.isEnabled == true && abs(offset() - saved) <= 1
        }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.detail, item)
        XCTAssertEqual(broadcasts, 0)
    }

    @MainActor
    func testTwoSameNameVersionCardsShowOnlyTheSelectedFormatWithoutStartingPlayback() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let model = try makeFixture()
        model.detail = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
            {"Id":"versions","Name":"同名剪辑","Type":"Movie",
             "MediaSources":[{"Id":"one","Name":"影院版","Container":"mkv",
                              "MediaStreams":[{"Type":"Video","Width":1920,"Height":1080}]},
                             {"Id":"two","Name":"影院版","Container":"mp4",
                              "MediaStreams":[{"Type":"Video","Width":1280,"Height":720}]}]}
            """#.utf8))
        let host = makeHost(model: model, size: NSSize(width: 1080, height: 730))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settleNavigationChange(view)
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("detail-selected-format"))
        for (index, container, size, previous) in [(0, "MKV", "1920 × 1080", "MP4"), (1, "MP4", "1280 × 720", "MKV")] {
            try pressAction("detail-version-option-\(index)", in: view)
            try await settle(view)
            XCTAssertFalse(accessibilityIdentifiers(in: view).contains("detail-version-menu"))
            let formats = nodes(in: view).filter {
                $0.responds(to: NSSelectorFromString("accessibilityIdentifier")) &&
                    $0.value(forKey: "accessibilityIdentifier") as? String == "detail-selected-format"
            }.map { name($0) }
            XCTAssertTrue(formats.contains { $0.contains(container) && $0.contains(size) }, "\(formats)")
            XCTAssertFalse(formats.contains { $0.contains(previous) }, "\(formats)")
            XCTAssertFalse(model.launchingPlayback)
            XCTAssertNil(model.player)
        }
    }

    @MainActor
    func testDetailVersionChoiceIsNextToPlayAndTechnicalFieldsOpenAfterCredits() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let model = try makeFixture()
        let memory = BrowseScrollMemory()
        let movie = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
            {"Id":"versioned","Name":"两种剪辑","Type":"Movie","PremiereDate":"2020-01-05T00:00:00Z",
             "UserData":{"PlaybackPositionTicks":900000000,"Played":false},"People":[{"Name":"林海","Type":"Actor"}],
             "MediaSources":[{"Id":"cut-a","Name":"院线版","Size":123456789,
                              "MediaStreams":[{"Type":"Video","Width":1920,"Height":1080,"Codec":"h264"}]},
                             {"Id":"cut-b","Name":"导演剪辑版"}]}
            """#.utf8))
        model.detail = movie
        let scope = "\(try XCTUnwrap(model.connection).id.uuidString)|\(movie.id)"
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650),
                            memory: memory, sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settleNavigationChange(view)
        XCTAssertNil(frames["detail-version-menu"], "Cards are the only picker for two to four versions")
        let initialPlay = try XCTUnwrap(frames["detail-primary-play"])
        let strip = try XCTUnwrap(frames["detail-version-strip"])
        XCTAssertGreaterThanOrEqual(strip.width, 396, "Both comparison cards fit the smallest supported window")
        XCTAssertLessThanOrEqual(strip.maxY, initialPlay.minY)
        XCTAssertLessThan(initialPlay.minY - strip.maxY, 18)
        var cuts = movie.mediaSources
        for index in 3...5 {
            var cut = movie.mediaSources[0]
            cut.id = "cut-\(index)"
            cuts.append(cut)
        }
        model.detail?.mediaSources = Array(cuts.prefix(4))
        try await settle(view)
        XCTAssertNil(frames["detail-version-menu"])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames["detail-version-strip"]).height, strip.height * 2)
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("detail-version-option-3"))
        model.detail?.mediaSources = cuts
        try await settle(view)
        XCTAssertNil(frames["detail-version-strip"])
        let play = try XCTUnwrap(frames["detail-primary-play"])
        let choice = try XCTUnwrap(frames["detail-version-menu"])
        XCTAssertLessThanOrEqual(choice.maxY, play.minY)
        XCTAssertLessThan(play.minY - choice.maxY, 18)
        XCTAssertEqual(choice.height, 34, accuracy: 1)
        XCTAssertGreaterThan(choice.width, 110, "Leave room for the title and the dropdown indicator")
        XCTAssertLessThan(choice.width, 210, "The version prompt must hug its contents")
        let longName = "版本 2 · " + String(repeating: "导演剪辑版", count: 12) + " · 3840 × 2160"
        let longLabel = NSHostingController(rootView: DetailVersionMenuLabel(title: longName))
        let longSize = longLabel.sizeThatFits(in: CGSize(width: 900, height: 80))
        XCTAssertGreaterThan(longSize.width, choice.width)
        XCTAssertLessThanOrEqual(longSize.width, 321)
        XCTAssertEqual(longSize.height, choice.height, accuracy: 1)
        let menus = nodes(in: view).filter { node in
            guard node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
                  node.value(forKey: "accessibilityIdentifier") as? String == "detail-version-menu",
                  node.responds(to: NSSelectorFromString("accessibilityRole")),
                  let role = node.value(forKey: "accessibilityRole") as? String else { return false }
            return role == "AXMenuButton" || role == "AXPopUpButton"
        }
        XCTAssertEqual(Set(menus.map(ObjectIdentifier.init)).count, 1)
        let spoken = menus.flatMap { node in
            ["accessibilityLabel", "accessibilityTitle", "accessibilityDescription", "accessibilityValue"].compactMap { key -> String? in
                guard node.responds(to: NSSelectorFromString(key)) else { return nil }
                let raw = node.value(forKey: key)
                return (raw as? NSAttributedString)?.string ?? raw as? String
            }
        }.joined(separator: " ")
        XCTAssertTrue(spoken.contains("播放版本"), spoken)
        XCTAssertFalse(spoken.localizedCaseInsensitiveContains("film strip"), spoken)
        XCTAssertFalse(spoken.localizedCaseInsensitiveContains("chevron"), spoken)
        XCTAssertFalse(memory.resourcesExpanded(for: scope))
        XCTAssertNil(frames["detail-technical-information"])
        func restart(in view: NSView) -> NSPopUpButton? {
            if let popup = view as? NSPopUpButton, popup.toolTip == "更多播放操作" { return popup }
            return view.subviews.lazy.compactMap { restart(in: $0) }.first
        }
        XCTAssertFalse(try XCTUnwrap(restart(in: view)).isEnabled, "From-beginning must also wait for a version")
        model.detail?.mediaSources = movie.mediaSources
        try await settle(view)
        XCTAssertFalse(try XCTUnwrap(restart(in: view)).isEnabled)
        try pressAction("detail-version-option-1", in: view)
        try await settle(view)
        XCTAssertTrue(try XCTUnwrap(restart(in: view)).isEnabled)
        XCTAssertNil(model.player, "Selecting a version must never auto-play")
        try savePreviewIfRequested(view, name: "movie-selected-version")
        // When only the first cut remains the second choice cannot silently transfer to it.
        model.detail?.mediaSources = [movie.mediaSources[0]]
        try await settle(view)
        XCTAssertNil(frames["detail-version-strip"])
        XCTAssertNotNil(frames["detail-version-menu"], "Confirm a remaining version when the previous selection was lost")
        XCTAssertFalse(try XCTUnwrap(restart(in: view)).isEnabled)
        model.detail?.mediaSources = movie.mediaSources
        try await settle(view)
        try pressAction("detail-version-option-0", in: view)
        try await settle(view)
        var unsupported = movie.mediaSources[1]
        unsupported.requiresOpening = true
        model.detail?.mediaSources = [unsupported]
        try await settle(view)
        XCTAssertFalse(try XCTUnwrap(restart(in: view)).isEnabled)
        XCTAssertNil(frames["detail-version-menu"], "No choice can be made until the unsupported source is refreshed")
        unsupported.requiresOpening = false
        unsupported.id = "bad cut"
        model.detail?.mediaSources = [movie.mediaSources[0], unsupported]
        try await settle(view)
        XCTAssertFalse(try XCTUnwrap(restart(in: view)).isEnabled)
        XCTAssertNil(frames["detail-version-menu"])
        XCTAssertNotNil(frames["detail-version-strip"], "A valid cut in a mixed list remains available by explicit choice")
        try pressAction("detail-version-option-0", in: view)
        try await settle(view)
        model.detail?.mediaSources = Array(movie.mediaSources.prefix(1))
        try await settle(view)
        XCTAssertNil(frames["detail-version-menu"], "One valid version requires no extra step")
        XCTAssertTrue(try XCTUnwrap(restart(in: view)).isEnabled)
        XCTAssertNil(frames["detail-technical-information"])
        memory.setResourcesExpanded(true, for: scope)
        try await settle(view)
        let credits = try XCTUnwrap(frames["detail-credits"])
        let technical = try XCTUnwrap(frames["detail-technical-information"])
        XCTAssertGreaterThan(technical.minY, credits.maxY)
        XCTAssertGreaterThan(technical.height, 100)
        assertVerticalScrollDocumentsFit(view, route: "version detail")
        await model.shutdown()
    }

    @MainActor
    func testSeriesActionsStillNameTheWholeShowDuringAnEpisodePreview() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let series = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: fixture.server.series))
        model.showDetail(series)
        try await waitUntil("Load the synthetic show's seasons and episodes") {
            !model.seriesLoading && !model.detailLoading && model.seasons.count == 2
        }
        model.selectSeason("season-2")
        let episode = try XCTUnwrap(model.episodes.dropFirst(2).first)
        model.preview(episode)
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        func actionNames() -> [String] {
            nodes(in: view).filter { ($0 as AnyObject).accessibilityRole?() == .button }.map(name)
        }
        try await settleNavigationChange(view)
        XCTAssertEqual(model.seriesPlaybackCandidate?.id, episode.id)
        let seriesTarget = try XCTUnwrap(model.seriesResumeCandidate)
        XCTAssertEqual(seriesTarget.parentIndexNumber, 1)
        XCTAssertNotEqual(seriesTarget.id, episode.id)
        XCTAssertEqual(actionNames().filter { $0.hasPrefix("整剧播放，") },
                       ["整剧播放，播放 · 第 1 季 · 第 1 集，合成分集 01-01"],
                       "Speak the series scope and the episode coordinates exactly once")
        let seriesButton = try XCTUnwrap(frames["detail-primary-play"])
        let preview = try XCTUnwrap(frames["series-episode-preview"])
        let previewButton = try XCTUnwrap(frames["series-preview-play"])
        XCTAssertGreaterThan(preview.minY, seriesButton.maxY)
        XCTAssertTrue(preview.contains(previewButton))
        XCTAssertEqual(actionNames().filter { $0 == "收藏整剧" }.count, 1)
        XCTAssertEqual(actionNames().filter { $0 == "标记整剧已看" }.count, 1)
        model.detail?.userData = MediaUserData(played: true, isFavorite: true)
        try await settle(view)
        XCTAssertEqual(model.previewEpisode?.id, episode.id)
        XCTAssertTrue(actionNames().contains("取消整剧收藏"))
        XCTAssertTrue(actionNames().contains("标记整剧未看"))
        assertVerticalScrollDocumentsFit(view, route: "series action labels")
        try pressAction("detail-choose-episode", in: view)
        try await settle(view)
        XCTAssertEqual(model.previewEpisode?.id, episode.id)
        XCTAssertEqual(model.selectedSeasonID, "season-2")
        let visiblePreview = try XCTUnwrap(frames["series-episode-preview"])
        XCTAssertGreaterThanOrEqual(visiblePreview.minY, SeatSidebarMetrics.titlebarHeight - 1)
        XCTAssertLessThan(visiblePreview.minY, view.bounds.height / 2)
        try savePreviewIfRequested(view, name: "series-before-locating")
        try pressAction("series-locate-episode", in: view)
        try await settle(view)
        XCTAssertEqual(model.selectedSeasonID, "season-1")
        XCTAssertEqual(model.previewEpisode?.id, seriesTarget.id)
        XCTAssertNil(model.resumeLoadingID)
        XCTAssertNil(model.player)
        let located = try XCTUnwrap(frames["series-preview-play"])
        XCTAssertEqual(try XCTUnwrap(frames["series-episode-preview"]).minY, visiblePreview.minY, accuracy: 2,
                       "Locating an episode should move the rail without moving the outer detail page")
        XCTAssertGreaterThanOrEqual(located.minY, SeatSidebarMetrics.titlebarHeight - 1)
        XCTAssertLessThan(located.maxY, view.bounds.height)
        try savePreviewIfRequested(view, name: "series-located")
        model.selectSeason("season-2")
        try await settle(view)
        XCTAssertNil(frames["series-episode-preview"])
        XCTAssertNil(frames["series-preview-play"])
        XCTAssertEqual(model.seriesResumeCandidate?.id, seriesTarget.id)
        model.showDetail(episode)
        try await waitUntil("Open the episode's own detail") { !model.detailLoading && model.detail?.id == episode.id }
        try await settleNavigationChange(view)
        let episodeActions = actionNames()
        XCTAssertFalse(episodeActions.contains { $0.contains("整剧") })
        XCTAssertTrue(episodeActions.contains("收藏"))
        XCTAssertTrue(episodeActions.contains("标记已看"))
        await model.shutdown()
    }

    @MainActor
    func testServerAndEpisodeMenusExposeFullSizeNamedControls() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let connection = try XCTUnwrap(model.connection)
        model.navigate(to: "servers")
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)
        func check(_ name: String, in view: NSView, size: CGFloat) throws -> NSPopUpButton {
            let matches = menuItems(in: view).filter { $0.name == name }
            XCTAssertEqual(matches.count, 1, name)
            let target = try XCTUnwrap(matches.first?.frame)
            XCTAssertGreaterThanOrEqual(target.width, size, name)
            XCTAssertGreaterThanOrEqual(target.height, size, name)
            let parent = try XCTUnwrap(view.superview)
            let center = host.window.convertPoint(fromScreen: CGPoint(x: target.midX, y: target.midY))
            let popup = try XCTUnwrap(view.hitTest(parent.convert(center, from: nil)) as? NSPopUpButton, name)
            for edge in [CGPoint(x: target.minX + 1, y: target.midY), CGPoint(x: target.maxX - 1, y: target.midY),
                         CGPoint(x: target.midX, y: target.minY + 1), CGPoint(x: target.midX, y: target.maxY - 1)] {
                let point = parent.convert(host.window.convertPoint(fromScreen: edge), from: nil)
                XCTAssertTrue(view.hitTest(point) === popup, name)
            }
            XCTAssertTrue(host.window.makeFirstResponder(popup))
            XCTAssertTrue(host.window.firstResponder === popup)
            return popup
        }
        _ = try check("更多服务器操作，\(connection.name)", in: host.controller.view, size: 28)
        var other = connection
        other.id = UUID()
        other.userID = "other-account"
        other.username = "other-account"
        model.saved.connections.append(other)
        try await settleNavigationChange(host.controller.view)
        let names = nodes(in: host.controller.view).map(name)
        for title in ["\(connection.name)（1）", "\(connection.name)（2）"] {
            XCTAssertTrue(names.contains(title), "The management page uses the same name as the source selector")
            XCTAssertTrue(names.contains("打开服务器，\(title)"), "Server actions: \(names.filter { $0.contains("打开") || $0.contains("更多") })")
            _ = try check("更多服务器操作，\(title)", in: host.controller.view, size: 28)
        }
        model.saved.connections.removeLast()
        let series = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: fixture.server.series))
        model.showDetail(series)
        try await waitUntil("Load the synthetic episode controls") { !model.seriesLoading && !model.episodes.isEmpty }
        let episode = try XCTUnwrap(model.episodes.first)
        let episodes = NSHostingController(rootView: SeriesEpisodesView(model: model, series: series))
        episodes.sizingOptions = []
        host.window.contentViewController = episodes
        host.window.setContentSize(NSSize(width: 930, height: 650))
        try await settle(episodes.view)
        let episodeMenu = try check("更多分集操作，\(EpisodeDisplay.number(episode))", in: episodes.view, size: 24)
        model.launchingPlayback = true
        try await settle(episodes.view)
        XCTAssertFalse(episodeMenu.isEnabled)
        await model.shutdown()
    }

    @MainActor
    func testRecommendationCarouselWithTenWorksFitsCompactAndWideHome() async throws {
        _ = NSApplication.shared
        let fixture = try makeFixture()
        let recommendations = try (0..<10).map { index in
            try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: [
                "Id": "hero-\(index)", "Name": "横版推荐长标题，用于检查十部推荐在紧凑窗口中的影片信息排版 \(index)",
                "Type": index == 0 ? "Series" : "Movie", "ProductionYear": 2026,
                "Overview": String(repeating: "很长的合成简介用于确保标题和故事介绍在紧凑窗口中仍有清晰的阅读空间。", count: 8),
                "BackdropImageTags": ["synthetic-backdrop"]
            ]))
        }
        for size in [NSSize(width: 666, height: 550), NSSize(width: 1100, height: 550),
                     NSSize(width: 1100, height: 610), NSSize(width: 1383, height: 811)] {
            let width = size.width
            var actions: [String: CGRect] = [:]
            var frames: [String: CGRect] = [:]
            let root = GeometryReader { window in
                ScrollView {
                    HomeHeroCarousel(model: fixture, items: recommendations, libraryName: "合成电影库", isVisible: true,
                                     toolbarBottom: window.frame(in: .global).minY + SeatSidebarMetrics.titlebarHeight)
                        .frame(height: HomeHeroCarousel.height(for: window.size))
                }.coordinateSpace(name: "home-scroll-viewport")
            }.preferredColorScheme(.dark)
                .resolveDetailSourceFrames()
                .onPreferenceChange(DetailSourceFrameKey.self) { actions = $0 }
                .onControlFramesChange { frames = $0 }
            let controller = NSHostingController(rootView: root)
            controller.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            controller.view.frame = NSRect(origin: .zero, size: size)
            defer { window.contentViewController = nil; window.close() }
            try await settle(controller.view)
            let hero = try XCTUnwrap(heroInput(in: controller.view))
            let detail = try XCTUnwrap(actions[DetailSourceKey(kind: "hero-detail", itemID: "hero-0").id])
            let indicator = try XCTUnwrap(frames["home-featured-position"])
            let title = try XCTUnwrap(frames["home-hero-title"])
            let metadata = try XCTUnwrap(frames["home-hero-metadata"])
            XCTAssertNil(frames["home-featured-cta"])
            XCTAssertTrue(detail.contains(indicator))
            XCTAssertEqual(indicator.midX, detail.midX, accuracy: 1)
            XCTAssertGreaterThan(indicator.minY, metadata.maxY + 42)
            XCTAssertLessThanOrEqual(indicator.width, 160, "The markers have no numeric counter or backing")
            XCTAssertLessThanOrEqual(indicator.height, 32)
            let previous = try XCTUnwrap(frames["home-featured-previous"])
            let next = try XCTUnwrap(frames["home-featured-next"])
            for arrow in [previous, next] {
                XCTAssertTrue(detail.contains(arrow))
                XCTAssertGreaterThanOrEqual(arrow.width, 28)
                XCTAssertGreaterThanOrEqual(arrow.height, 28)
                XCTAssertLessThan(arrow.maxY, title.minY)
            }
            XCTAssertEqual(previous.midY, next.midY, accuracy: 1)
            XCTAssertEqual(previous.minX - detail.minX, detail.maxX - next.maxX, accuracy: 1)
            XCTAssertLessThan(previous.minX - detail.minX, 20)
            XCTAssertEqual(detail.width, hero.bounds.width, accuracy: 1)
            XCTAssertEqual(detail.height, hero.bounds.height - SeatSidebarMetrics.titlebarHeight, accuracy: 1)
            XCTAssertNil(actions[DetailSourceKey(kind: "hero-primary", itemID: "hero-0").id])
            let fitting = controller.sizeThatFits(in: size)
            XCTAssertGreaterThan(controller.view.bounds.width, 0)
            XCTAssertGreaterThan(controller.view.bounds.height, 0)
            XCTAssertLessThanOrEqual(fitting.width, width + 1)
            XCTAssertLessThanOrEqual(fitting.height, size.height + 1)
            assertVerticalScrollDocumentsFit(controller.view, route: "recommendations")
            try savePreviewIfRequested(controller.view, name: "recommendations-\(Int(width))-\(Int(size.height))")
        }
    }

    @MainActor
    func testRecommendationTimerRechecksLiveRoutePreferencesAndLibraryBeforeAdvancing() async throws {
        let model = try makeFixture()
        let original = try XCTUnwrap(HomeArtworkScope(model: model))
        // Reuse the old subscription's scope without waiting for a real tick
        // or allowing a new layout to replace its captured inputs.
        func acceptsTick() -> Bool {
            HomeHeroCarousel.acceptsRotationTick(model: model, scope: original)
        }
        XCTAssertTrue(acceptsTick())
        model.detail = model.items[0]
        XCTAssertFalse(acceptsTick(), "A covered carousel must not start another drive")
        model.detail = nil
        model.page = "library"
        XCTAssertFalse(acceptsTick())
        model.page = "home"
        XCTAssertTrue(acceptsTick())

        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        XCTAssertFalse(acceptsTick())
        preferences.autoRotateHomeRecommendations = true
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        XCTAssertTrue(acceptsTick())

        model.selectedLibraryID = "series"
        XCTAssertFalse(acceptsTick(), "An old tick cannot navigate the replacement library")
        let current = try XCTUnwrap(HomeArtworkScope(model: model))
        XCTAssertTrue(HomeHeroCarousel.acceptsRotationTick(model: model, scope: current))
        await model.shutdown()
    }

    @MainActor
    func testRecommendationIndicatorHandlesPointerKeyboardAndAccessibility() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let model = try makeFixture()
        let size = NSSize(width: 666, height: 440)
        for count in [0, 1, 10] {
            var movies = Array(model.items.prefix(count))
            if count > 1 { movies[count - 1].name = String(repeating: "需要换行的长标题", count: 4) }
            var frames: [String: CGRect] = [:]
            var actions: [String: CGRect] = [:]
            var opened: [String] = []
            let root = HomeHeroCarousel(model: model, items: movies, libraryName: "轮播测试", isVisible: true)
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .dark)
                .coordinateSpace(name: "home-scroll-viewport")
                .environment(\._accessibilityReduceMotion, true)
                .environment(\.detailInteractionActions, DetailInteractionActions(open: { movie, _, _ in
                    opened.append(movie.id)
                }))
                .onControlFramesChange { frames = $0 }
                .resolveDetailSourceFrames()
                .onPreferenceChange(DetailSourceFrameKey.self) { actions = $0 }
            let controller = NSHostingController(rootView: root)
            controller.sizingOptions = []
            let window = CarouselScrollTestWindow(contentRect: NSRect(origin: .zero, size: size),
                                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            window.setContentSize(size)
            // Dispatch gestures on an ordered but invisible test window only.
            window.setFrameOrigin(NSPoint(x: -100_000, y: -100_000))
            window.alphaValue = 0
            window.orderFront(nil)
            defer { window.contentViewController = nil; window.close() }
            try await settle(controller.view)
            guard count > 1 else {
                XCTAssertNil(frames["home-featured-position"])
                XCTAssertNil(frames["home-featured-previous"])
                XCTAssertNil(frames["home-featured-next"])
                if count == 1 {
                    window.selectNextKeyView(nil)
                    try await settle(controller.view)
                    let cue = try XCTUnwrap(frames["home-featured-keyboard-position"])
                    XCTAssertLessThan(cue.width, 20)
                    XCTAssertGreaterThan(cue.minY, try XCTUnwrap(frames["home-hero-title"]).maxY)
                    XCTAssertNil(frames["home-featured-position"], "A lone title has no slider")
                    XCTAssertNil(frames["home-featured-keyboard-focus"])
                    let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                        characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
                    window.sendEvent(key)
                    try await settle(controller.view)
                    XCTAssertEqual(opened, [movies[0].id])
                }
                continue
            }
            let indicator = try XCTUnwrap(frames["home-featured-position"])
            func positionControl() throws -> NSObject {
                try XCTUnwrap(nodes(in: controller.view).first {
                    ($0 as AnyObject).accessibilityIdentifier?() == "home-featured-position"
                })
            }
            let position = try positionControl()
            XCTAssertEqual((position as AnyObject).accessibilityRole?(), .slider)
            XCTAssertEqual((position as AnyObject).accessibilityValueDescription?(), "第 1 部，共 10 部")
            XCTAssertTrue((position as AnyObject).accessibilityPerformIncrement?() == true)
            try await settle(controller.view)
            XCTAssertNotNil(actions[DetailSourceKey(kind: "hero-detail", itemID: movies[1].id).id])
            XCTAssertTrue((try positionControl() as AnyObject).accessibilityPerformDecrement?() == true)
            try await settle(controller.view)
            XCTAssertNotNil(actions[DetailSourceKey(kind: "hero-detail", itemID: movies[0].id).id])

            func click(at x: CGFloat, y: CGFloat) throws {
                let location = controller.view.convert(NSPoint(x: x, y: y), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                        eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
                    window.sendEvent(event)
                }
            }
            // Every slot, including the gap between markers, shields the cover.
            let slot = indicator.width / CGFloat(count)
            for (x, target) in [(1.2 * slot, 1), (2.8 * slot, 2), (1.0, 0), (5.1 * slot, 5), (indicator.width - 1, 9)] {
                try click(at: indicator.minX + x, y: indicator.midY)
                try await settle(controller.view)
                XCTAssertNotNil(actions[DetailSourceKey(kind: "hero-detail", itemID: movies[target].id).id])
                XCTAssertTrue(opened.isEmpty)
                XCTAssertEqual((try positionControl() as AnyObject).accessibilityValueDescription?(),
                               "第 \(target + 1) 部，共 10 部")
                XCTAssertEqual(frames["home-featured-position"], indicator)
            }
            let coverTitle = try XCTUnwrap(frames["home-hero-title"])
            try click(at: coverTitle.midX, y: coverTitle.midY)
            try await settle(controller.view)
            XCTAssertEqual(opened, [movies[9].id])
            window.selectNextKeyView(nil)
            try await settle(controller.view)
            func press(_ characters: String, keyCode: UInt16) throws {
                let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
                window.sendEvent(key)
            }
            try press("\u{F703}", keyCode: 124)
            try await settle(controller.view)
            XCTAssertNotNil(actions[DetailSourceKey(kind: "hero-detail", itemID: movies[0].id).id])
            let cue = try XCTUnwrap(frames["home-featured-keyboard-position"])
            let title = try XCTUnwrap(frames["home-hero-title"])
            XCTAssertNil(frames["home-featured-keyboard-focus"], "Focus must never frame the title")
            XCTAssertTrue(indicator.contains(cue))
            XCTAssertFalse(title.intersects(cue))
            XCTAssertGreaterThan(cue.height, 5, "The active position indicates keyboard navigation")
            let snapshot = try XCTUnwrap(controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds))
            controller.view.cacheDisplay(in: controller.view.bounds, to: snapshot)
            let above = CGRect(x: title.minX + 4, y: title.minY - 7, width: title.width - 8, height: 6)
            let levels = try renderedLuminances(snapshot, in: above, viewSize: size)
            XCTAssertLessThan(levels[levels.count * 49 / 50] - levels[levels.count / 50], 0.03,
                              "A keyboard focus stroke must not be visible above the heading")
            try savePreviewIfRequested(controller.view, name: "recommendations-keyboard-focus")
            try press("\r", keyCode: 36)
            try await settle(controller.view)
            for (direction, target) in [("previous", 9), ("next", 0)] {
                let frame = try XCTUnwrap(frames["home-featured-" + direction])
                try click(at: frame.midX, y: frame.midY)
                try await settle(controller.view)
                XCTAssertEqual(try XCTUnwrap(frames["home-featured-" + direction]), frame,
                               "Switching between short and long titles must not move the click target")
                XCTAssertNotNil(actions[DetailSourceKey(kind: "hero-detail", itemID: movies[target].id).id])
                XCTAssertEqual((try positionControl() as AnyObject).accessibilityValueDescription?(),
                               "第 \(target + 1) 部，共 10 部")
            }
            XCTAssertEqual(opened, [movies[9].id, movies[0].id])
            XCTAssertNil(model.player)
        }
    }

    @MainActor
    func testRecommendationCoverOpensDetailWithoutStartingPlayback() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }

        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        fixture.server.setMovieResumePosition(1_200_000_000) // Two minutes into each recommendation.
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let host = makeHost(model: model, size: NSSize(width: 1220, height: 820))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        model.refresh()
        try await waitUntil("The home catalog must contain several navigable recommendations") {
            model.homeRecommendations.count > 1 && model.catalogComplete
        }
        try await settleNavigationChange(host.controller.view)
        let movie = try XCTUnwrap(model.homeRecommendations.first)
        XCTAssertGreaterThan(movie.userData.playbackPositionTicks, 0)
        let hero = try XCTUnwrap(heroInput(in: host.controller.view))
        let screenFrame = host.window.convertToScreen(hero.convert(hero.bounds, to: nil))
        let homeNodes = nodes(in: host.controller.view)
        let scroller = hero.enclosingScrollView?.verticalScroller
        let onCover = homeNodes.filter { element in
            // AppKit exposes the vertical scroller's page regions as AXButtons.
            // Their centres can fall inside the poster as its height changes.
            if let scroller, (element as AnyObject).accessibilityParent?() as? NSScroller === scroller { return false }
            guard let frame = (element as AnyObject).accessibilityFrame?(), !frame.isEmpty else { return false }
            return screenFrame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
        let buttons = onCover.filter { ($0 as AnyObject).accessibilityRole?() == .button }
            .filter { element in
                guard let frame = (element as AnyObject).accessibilityFrame?() else { return false }
                return frame.midY < screenFrame.maxY - SeatSidebarMetrics.titlebarHeight
            }
        let entries = buttons.filter { !["上一部推荐", "下一部推荐"].contains(name($0)) }
        XCTAssertEqual(entries.map(name), ["查看推荐 \(movie.name) 详情"], "Only the active cover should open detail")
        XCTAssertFalse(onCover.contains { name($0).contains("推荐第") || name($0).contains("继续播放") })
        let cover = try XCTUnwrap(entries.first)
        XCTAssertEqual((cover as AnyObject).accessibilityIdentifier?(), "home-featured-detail")
        XCTAssertTrue((cover as AnyObject).accessibilityHelp?()?.isEmpty ?? true)
        XCTAssertFalse(onCover.map(name).contains("查看详情"))
        XCTAssertEqual(homeNodes.filter {
            $0.responds(to: NSSelectorFromString("accessibilityIdentifier")) &&
            $0.value(forKey: "accessibilityIdentifier") as? String == "home-featured-carousel"
        }.count, 1, "The carousel's identifier must not replace its children's identifiers")
        let actions = (cover as AnyObject).accessibilityCustomActions?() ?? []
        XCTAssertEqual(Set(actions.map(\.name)), ["上一部推荐", "下一部推荐"],
                       "Manual navigation stays available to assistive technology when automatic rotation is off")
        XCTAssertTrue((cover as AnyObject).accessibilityPerformPress?() == true)
        try await waitUntil("The cover must open the same film's detail") { model.detail?.id == movie.id && !model.detailLoading }
        try await settleNavigationChange(host.controller.view)
        XCTAssertNil(model.player)
        XCTAssertNil(model.resumeLoadingID)
        let expectedResume = BrowsePresentation.playbackTitle(movie)
        XCTAssertTrue(expectedResume.contains("02:00"), "The detail should show the saved two-minute position")
        let detailButtons = nodes(in: host.controller.view).filter { ($0 as AnyObject).accessibilityRole?() == .button }
        XCTAssertTrue(detailButtons.map(name).contains(expectedResume))
        model.goBackFromDetail()
        try await settleNavigationChange(host.controller.view)
        let returned = nodes(in: host.controller.view).filter { name($0) == "查看推荐 \(movie.name) 详情" }
        XCTAssertEqual(returned.count, 1)
        XCTAssertNil(model.player)
    }

    @MainActor
    func testNoticeReadersInvalidatedAfterSynchronousScrollLayout() async throws {
        @MainActor final class Reads {
            var before: [String?] = []
            var after: [String?] = []
        }
        let model = try makeFixture()
        let reads = Reads()
        // A scroll layout may consume the Combine notification immediately,
        // before the new notice has been stored. Reproduce that ordering
        // without depending on the run loop or the display refresh rate.
        let observer = model.objectWillChange.sink { [model] _ in
            withObservationTracking {
                reads.before.append(model.presentedError)
            } onChange: { [weak model] in
                MainActor.assumeIsolated {
                    guard let model else { return }
                    reads.after.append(model.presentedError)
                }
            }
        }
        defer { observer.cancel() }
        let message = "合成服务器暂时无法访问。"
        let replacement = "请检查网络后再试。"
        model.errorMessage = message
        model.errorMessage = replacement
        model.errorMessage = nil
        XCTAssertEqual(reads.before, [nil, message, replacement])
        XCTAssertEqual(reads.after, [message, replacement, nil])
    }

    @MainActor
    func testRecommendationHitAreaTracksFixedToolbarWhenScrolledAndWhenErrorBannerDisplacesIt() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        var sources: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1100, height: 700),
                            windowStyle: [.titled, .closable, .resizable, .fullSizeContentView],
                            rawSidebarReport: { frames = $0 }, sourceReport: { sources = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Recommendations must be present in the real scroll hierarchy") {
            model.catalogComplete && !model.homeRecommendations.isEmpty
        }
        try await settleNavigationChange(host.controller.view)
        let hero = try XCTUnwrap(heroInput(in: host.controller.view))
        let scroll = try XCTUnwrap(hero.enclosingScrollView)
        let item = try XCTUnwrap(model.homeRecommendations.first)
        let sourceKey = DetailSourceKey(kind: "hero-detail", itemID: item.id).id
        func viewport() -> CGRect { scroll.convert(scroll.bounds, to: host.controller.view) }
        let originalViewport = viewport()
        let originalOrigin = scroll.contentView.bounds.origin
        func bounds() throws -> (picture: CGRect, toolbar: CGRect, entry: CGRect) {
            let origin = try XCTUnwrap(frames["test-root"]).origin
            let picture = hero.convert(hero.bounds, to: host.controller.view).offsetBy(dx: origin.x, dy: origin.y)
            return (picture, try XCTUnwrap(frames["navigation-toolbar"]), try XCTUnwrap(sources[sourceKey]))
        }
        let initial = try bounds()
        XCTAssertLessThan(initial.picture.minY, initial.toolbar.maxY)
        XCTAssertGreaterThanOrEqual(initial.entry.minY, initial.toolbar.maxY - 1)

        scroll.contentView.scroll(to: CGPoint(x: 0, y: 180))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settleNavigationChange(host.controller.view)
        let scrolled = try bounds()
        XCTAssertLessThan(scrolled.picture.minY, initial.picture.minY - 150)
        XCTAssertEqual(scrolled.toolbar.maxY, initial.toolbar.maxY, accuracy: 1)
        XCTAssertEqual(scrolled.entry.minY, scrolled.toolbar.maxY, accuracy: 1,
                       "The fixed titlebar must not activate a cover that scrolled behind it")
        // The AppKit scroll probe rounds its origin and size to backing pixels,
        // while the measured SwiftUI picture may end at a fractional point.
        XCTAssertEqual(scrolled.entry.maxY, scrolled.picture.maxY, accuracy: 2)

        // Deliberately publish the notice in the same turn as returning to
        // the top. Settling in between hides a missed split-column update.
        scroll.contentView.scroll(to: originalOrigin)
        scroll.reflectScrolledClipView(scroll.contentView)
        model.errorMessage = "合成服务器暂时无法访问。"
        try await settleNavigationChange(host.controller.view)
        let displaced = try bounds()
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(hero.enclosingScrollView === scroll)
        XCTAssertEqual(scroll.contentView.bounds.minY, originalOrigin.y, accuracy: 1)
        XCTAssertGreaterThan(viewport().minY, originalViewport.minY + SeatSidebarMetrics.titlebarHeight)
        XCTAssertEqual(viewport().maxY, originalViewport.maxY, accuracy: 1)
        XCTAssertGreaterThan(displaced.picture.minY, displaced.toolbar.maxY)
        XCTAssertEqual(displaced.entry.minY, displaced.picture.minY, accuracy: 1,
                       "The banner below an error notice should be clickable from its first visible row")
        XCTAssertEqual(displaced.entry.maxY, displaced.picture.maxY, accuracy: 2)

        model.errorMessage = nil
        try await settleNavigationChange(host.controller.view)
        let restored = try bounds()
        XCTAssertEqual(viewport().minY, originalViewport.minY, accuracy: 1)
        XCTAssertEqual(viewport().height, originalViewport.height, accuracy: 1)
        XCTAssertEqual(restored.picture.minY, initial.picture.minY, accuracy: 1)
        XCTAssertEqual(restored.entry.minY, initial.entry.minY, accuracy: 1)
    }

    @MainActor
    func testRecommendationTrackpadSwipesRespectToolbarAndErrorBanner() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        let root = SeatRootView(model: model).onControlFramesChange { frames = $0 }
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        let window = CarouselScrollTestWindow(contentRect: NSRect(x: 0, y: 0, width: 1220, height: 650),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1220, height: 650))
        defer { window.contentViewController = nil; window.close() }
        model.refresh()
        try await waitUntil("The carousel needs more than one recommendation") {
            model.catalogComplete && model.homeRecommendations.count > 1
        }
        let view = controller.view
        try await settleNavigationChange(view)
        let probe = try XCTUnwrap(heroInput(in: view))
        let scroll = try XCTUnwrap(probe.enclosingScrollView)
        // Run the event gate against the mounted banner without posting a
        // desktop event or changing its current recommendation.
        let bridge = HomeCarouselScrollInput.Coordinator()
        var moves: [Int] = []
        bridge.configure(isEnabled: true, scope: "home", onNavigate: { moves.append($0) })
        bridge.attach(probe)
        defer { bridge.detach() }
        func swipe(_ point: CGPoint, x: CGFloat = -60, y: CGFloat = 0, phase: NSEvent.Phase = .began) -> Bool {
            bridge.consume(.init(deltaX: x, deltaY: y, precise: true, phase: phase, timestamp: 1),
                           eventWindow: window, locationInWindow: view.convert(point, to: nil))
        }
        let menu = try XCTUnwrap(frames["toolbar-tabs"])
        let library = try XCTUnwrap(frames["toolbar-library"])
        let bar = try XCTUnwrap(frames["navigation-toolbar"])
        let overMenu = CGPoint(x: menu.midX, y: menu.midY)
        let exposed = CGPoint(x: menu.midX, y: bar.maxY + 2)
        for offset in [CGFloat.zero, 180] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settleNavigationChange(view)
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1)
            XCTAssertTrue(probe.convert(probe.bounds, to: view).contains(overMenu))
            XCTAssertFalse(swipe(overMenu), "The segmented control covers the artwork")
            XCTAssertFalse(swipe(CGPoint(x: library.midX, y: library.midY)), "The sidebar picker is outside the artwork")
            XCTAssertFalse(swipe(CGPoint(x: library.midX, y: exposed.y)), "Sidebar swipes must not change recommendations")
            XCTAssertFalse(swipe(CGPoint(x: menu.maxX + 8, y: bar.midY)), "The blank title bar belongs to the window")
            XCTAssertFalse(swipe(exposed, phase: .changed), "A swipe that began on the toolbar cannot enter mid-gesture")
            XCTAssertFalse(swipe(exposed, x: 0, y: -60))
            XCTAssertTrue(swipe(exposed))
        }
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        model.errorMessage = "合成服务器暂时无法访问。"
        try await settleNavigationChange(view)
        let top = probe.convert(probe.bounds, to: view).minY
        XCTAssertGreaterThan(top, bar.maxY)
        XCTAssertTrue(swipe(CGPoint(x: menu.midX, y: top + 2)), "No extra dead strip below an error banner")
        XCTAssertEqual(moves, [1, 1, 1])
        await model.shutdown()
    }

    @MainActor
    func testHomeAtmosphereKeepsLoadedArtworkAcrossRoutesAndHiddenRecommendations() async throws {
        _ = NSApplication.shared
        for color in [NSColor.red, NSColor.blue, NSColor.white] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 180,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            color.setFill(); NSRect(x: 0, y: 0, width: 320, height: 180).fill()
            NSGraphicsContext.restoreGraphicsState()
            fixture.server.configureArtwork(try XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
            var reportedArtwork: HomeArtworkSnapshot?
            var sidebarFrames: [String: CGRect] = [:]
            let model = fixture.model
            let host = makeHost(model: model, size: NSSize(width: 1220, height: 820),
                                artworkReport: { reportedArtwork = $0 }, sidebarReport: { sidebarFrames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            // A visible host receives display updates while the first image arrives.
            host.window.setContentSize(NSSize(width: 1220, height: 820))
            host.window.orderFront(nil)
            try await settle(host.controller.view)
            let neutral = try sampleBackgroundColor(host.controller.view)
            model.refresh()
            try await waitForInitialSidebar(in: host.controller.view, model: model, artwork: { reportedArtwork }) { tint in
                if color == .red { return tint.redComponent > tint.blueComponent + 0.03 }
                if color == .blue { return tint.blueComponent > tint.redComponent + 0.03 }
                return tint.redComponent > 0.68
            }
            XCTAssertTrue(reportedArtwork?.matches(scope: HomeArtworkScope(model: model)) == true)
            func probe(in view: NSView) -> HomeCarouselScrollInput.Probe? {
                (view as? HomeCarouselScrollInput.Probe) ?? view.subviews.lazy.compactMap { probe(in: $0) }.first
            }
            let input = try XCTUnwrap(probe(in: host.controller.view))
            XCTAssertGreaterThan(input.bounds.width, 500)
            XCTAssertGreaterThan(input.bounds.height, 300, "The native input region must fill the actual hero")
            XCTAssertNil(input.hitTest(NSPoint(x: 30, y: 30)), "The bridge must not intercept native button clicks")
            let recommendationIDs = model.homeRecommendations.map(\.id)
            XCTAssertEqual(recommendationIDs.count, 10)
            let expectedPreloadedIDs = Set(Array(recommendationIDs.prefix(2)) + recommendationIDs.suffix(1))
            try await waitUntil("Only the current recommendation and its two neighbors should preload") {
                fixture.server.heroArtworkRequestsByItem.count == expectedPreloadedIDs.count
            }
            let preloadedRequests = fixture.server.heroArtworkRequestsByItem
            XCTAssertEqual(Set(preloadedRequests.keys), expectedPreloadedIDs)
            XCTAssertTrue(preloadedRequests.values.allSatisfy { $0 == 1 },
                          "Each hero image must be requested once; the ambient backdrop reuses it")
            let tinted = try sampleBackgroundColor(host.controller.view)
            if color == .red { XCTAssertGreaterThan(tinted.redComponent, tinted.blueComponent + 0.03) }
            else if color == .blue { XCTAssertGreaterThan(tinted.blueComponent, tinted.redComponent + 0.03) }
            else { XCTAssertGreaterThan(tinted.redComponent, neutral.redComponent + 0.01) }
            let size = host.controller.view.bounds.size
            func snapshot() throws -> NSBitmapImageRep {
                let bitmap = try XCTUnwrap(host.controller.view.bitmapImageRepForCachingDisplay(in: host.controller.view.bounds))
                host.controller.view.cacheDisplay(in: host.controller.view.bounds, to: bitmap)
                return bitmap
            }
            let expanded = try snapshot()
            let selectedConnection = try XCTUnwrap(model.connection)
            let darkInk = try XCTUnwrap(reportedArtwork).homeAppearance.isLight
            for key in ["media-header", "navigation-favorites", "navigation-home", "navigation-settings",
                        "server-\(selectedConnection.id.uuidString)", "source-header"] {
                let row = try XCTUnwrap(sidebarFrames[key])
                let text = CGRect(x: row.minX + 40, y: row.midY - 9, width: min(72, row.width - 60), height: 18)
                XCTAssertGreaterThan(try renderedContrast(expanded, in: text, viewSize: size, darkGlyphs: true), 4.5,
                                     "\(key) title must stay legible over \(color) artwork")
            }
            for key in ["sidebar-toggle", "toolbar-search", "toolbar-more"] {
                let control = try XCTUnwrap(sidebarFrames[key])
                let region = control.insetBy(dx: 9, dy: 8)
                XCTAssertGreaterThan(try renderedContrast(expanded, in: region, viewSize: size,
                                                            darkGlyphs: key == "sidebar-toggle" || darkInk), 4.5,
                                     "\(key) must stay legible over \(color) artwork")
            }
            if color == .white {
                for key in ["toolbar-library", "toolbar-search", "toolbar-more"] {
                    let control = try XCTUnwrap(sidebarFrames[key])
                    let fill = try renderedColor(expanded, at: CGPoint(x: control.midX, y: control.minY + 6), viewSize: size)
                    XCTAssertGreaterThan(fill.brightnessComponent, 0.65,
                                         "The system surface must not sit on a dark shadow over bright artwork")
                }
            }
            var collapsed = model.applicationPreferences
            collapsed.sidebarCollapsed = true
            XCTAssertTrue(model.updateApplicationPreferences(collapsed))
            try await settleNavigationChange(host.controller.view)
            let source = try XCTUnwrap(sidebarFrames["toolbar-source"])
            let sourceTitle = CGRect(x: source.minX + 14, y: source.midY - 8, width: min(75, source.width - 28), height: 16)
            XCTAssertGreaterThan(try renderedContrast(try snapshot(), in: sourceTitle, viewSize: size, darkGlyphs: darkInk), 4.5,
                                 "The current server name must stay legible over \(color) artwork")
            collapsed.sidebarCollapsed = false
            XCTAssertTrue(model.updateApplicationPreferences(collapsed))
            try await settleNavigationChange(host.controller.view)
            try savePreviewIfRequested(host.controller.view, name: color == .red ? "ambient-red" : color == .blue ? "ambient-blue" : "ambient-white")

            model.page = "library"
            try await settle(host.controller.view)
            let otherRoute = try sampleBackgroundColor(host.controller.view)
            assertSameColor(otherRoute, tinted, "The library keeps the color that was visible on home")
            model.page = "home"
            var preferences = model.applicationPreferences; preferences.showHomeRecommendations = false
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            try await waitUntil("Returning home finishes the silent refresh before the fixture closes") {
                model.homeContentReady
            }
            XCTAssertTrue(model.catalogComplete)
            try await settle(host.controller.view)
            XCTAssertNil(reportedArtwork)
            let hidden = try sampleBackgroundColor(host.controller.view)
            assertSameColor(hidden, tinted, "Hiding the banner clears its image while preserving the session color")
            XCTAssertEqual(fixture.server.heroArtworkRequestsByItem, preloadedRequests,
                           "Hiding the carousel or changing routes must not refetch preloaded images")
            XCTAssertEqual(fixture.server.unexpectedPaths, [])
            await model.shutdown()
        }
    }

    @MainActor
    func testHomeSidebarExtendsRecommendationColorThroughTheFooter() async throws {
        for light in [true, false] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let color = light ? NSColor(srgbRed: 0.45, green: 0.92, blue: 0.65, alpha: 1)
                              : NSColor(srgbRed: 0.63, green: 0.29, blue: 0.09, alpha: 1)
            fixture.server.configureArtwork(try solidArtwork(color))
            var frames: [String: CGRect] = [:]
            let size = NSSize(width: 1220, height: 820)
            let host = makeHost(model: fixture.model, size: size, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            fixture.model.refresh()
            try await waitUntil("The home recommendation supplies the sidebar palette") {
                guard fixture.model.windowPalette?.source == .recommendation, fixture.model.homeContentReady,
                      let tint = try? self.sampleBackgroundColor(view) else { return false }
                return light ? tint.greenComponent > 0.68 : tint.redComponent - tint.blueComponent > 0.10
            }
            try await settle(view)
            let pane = try XCTUnwrap(frames["sidebar-pane"])
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            // Stay within the outer margin, away from icons and selected rows.
            for y in [0.15, 0.5, 0.9] {
                let point = CGPoint(x: pane.maxX - 5, y: pane.minY + pane.height * y)
                let tint = try renderedColor(bitmap, at: point, viewSize: size)
                if light {
                    XCTAssertGreaterThan(tint.greenComponent, 0.68, "Light poster at \(y)")
                    XCTAssertGreaterThan(tint.greenComponent - tint.redComponent, 0.10, "Mint at \(y)")
                } else {
                    XCTAssertTrue((0.58...0.75).contains(tint.greenComponent), "Lift the brown for dark ink at \(y)")
                    XCTAssertGreaterThan(tint.redComponent - tint.blueComponent, 0.14, "Warm brown at \(y)")
                }
            }
            try savePreviewIfRequested(view, name: light ? "sidebar-mint" : "sidebar-brown")
        }
    }

    @MainActor
    func testHomeSidebarUsesLeadingArtworkUnderNativeTitlebar() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureArtwork(try twoToneDetailArtwork(portrait: false))
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        let initialSize = NSSize(width: 1607, height: 978)
        let host = makeHost(model: model, size: initialSize,
                            windowStyle: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.setContentSize(initialSize)
        let view = host.controller.view
        model.refresh()
        try await waitUntil("Wait for the visible recommendation and its window palette") {
            model.windowPalette?.source == .recommendation && model.homeContentReady
        }
        for (width, collapsed) in [(192, false), (192, true), (320, false)] {
            var preferences = model.applicationPreferences
            preferences.autoRotateHomeRecommendations = false
            preferences.sidebarWidth = Double(width)
            preferences.sidebarCollapsed = collapsed
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            try await settleNavigationChange(view)
            let size = view.bounds.size
            let paneWidth = try XCTUnwrap(frames["sidebar-pane"]).width
            XCTAssertEqual(paneWidth, collapsed ? 0 : CGFloat(width), accuracy: 1)
            let hero = try XCTUnwrap(heroInput(in: view))
            let picture = hero.convert(hero.bounds, to: view)
            XCTAssertEqual(picture.minX, paneWidth, accuracy: 1)
            XCTAssertEqual(picture.maxX, size.width, accuracy: 1)
            assertDetailHasBothHues(try detailEdgeColors(view, pane: picture, y: picture.midY))
            guard !collapsed else { continue }
            let titlebar = host.window.frame.height - host.window.contentLayoutRect.maxY
            XCTAssertGreaterThan(titlebar, 16, "A borderless window would not exercise the titlebar inset")
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let x = paneWidth - 6
            func sample(_ y: CGFloat) throws -> NSColor {
                try renderedColor(bitmap, at: CGPoint(x: x, y: y), viewSize: size)
            }
            // Check the top and bottom of the titlebar outside the native controls.
            let above = try sample(titlebar - 2)
            let below = try sample(titlebar + 2)
            assertSameColor(above, below, "No isolated titlebar strip at sidebar width \(width)")
            // The right-hand pink half belongs to the picture, never the sidebar.
            for y in [CGFloat(6), titlebar + 2, picture.midY, size.height - 10] {
                let tint = try sample(y)
                XCTAssertGreaterThan(tint.blueComponent - tint.redComponent, 0.13,
                                     "Expected the left blue field at x=\(x), y=\(y), got \(tint)")
            }
            try savePreviewIfRequested(view, name: "sidebar-leading-\(width)")
        }
    }

    @MainActor
    func testImmersiveHomeArtworkFillsTopAndPreservesSubjectAcrossWindowSizes() async throws {
        _ = NSApplication.shared
        for size in [NSSize(width: 930, height: 650), NSSize(width: 1440, height: 1000)] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            fixture.server.configureArtwork(try solidArtwork(.white))
            var artwork: HomeArtworkSnapshot?
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: fixture.model, size: size, artworkReport: { artwork = $0 }, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            fixture.model.refresh()
            try await waitUntil("The synthetic hero image must be loaded before measuring it") { artwork != nil }
            try await settle(host.controller.view)

            let input = try XCTUnwrap(heroInput(in: host.controller.view))
            let frame = input.convert(input.bounds, to: host.controller.view)
            XCTAssertEqual(frame.minY, 0, accuracy: 1,
                           "The image must start at the top of the content rather than below a separate toolbar")
            XCTAssertEqual(frame.maxX, size.width, accuracy: 1,
                           "The hero must extend to the right edge without an inset card border")
            XCTAssertGreaterThan(frame.width, size.width * 0.74)
            if size.width > 1400 {
                XCTAssertGreaterThan(frame.height, 640,
                                     "A wide home must use its available cinematic image area instead of the old 560pt cap")
            }
            let bitmap = try XCTUnwrap(host.controller.view.bitmapImageRepForCachingDisplay(in: host.controller.view.bounds))
            host.controller.view.cacheDisplay(in: host.controller.view.bounds, to: bitmap)
            // The white source makes excessive global dimming or early fading
            // observable. Sample clear picture regions, outside text and controls.
            let libraryMenu = try XCTUnwrap(frames["toolbar-library"])
            for (name, relative, minimum) in [
                ("upper picture", CGPoint(x: 0.55, y: max(76 / frame.height, 0.08)), 0.75),
                ("subject", CGPoint(x: 0.92, y: 0.52), 0.9),
                ("lower subject", CGPoint(x: 0.92, y: 0.72), 0.85)
            ] {
                var point = CGPoint(x: frame.minX + frame.width * relative.x,
                                    y: frame.minY + frame.height * relative.y)
                if libraryMenu.insetBy(dx: -4, dy: -4).contains(point) {
                    point.y = libraryMenu.maxY + 6
                }
                let color = try renderedColor(bitmap, at: point, viewSize: size)
                XCTAssertGreaterThan(min(color.redComponent, color.greenComponent, color.blueComponent), minimum,
                                     "The \(name) should retain the source picture's brightness")
            }
            assertVerticalScrollDocumentsFit(host.controller.view, route: "immersive home")
            try savePreviewIfRequested(host.controller.view, name: "immersive-white-\(Int(size.width))")

            let film = try XCTUnwrap(fixture.model.homeRecommendations.first)
            // The white recommendation and green detail image are separate requests.
            fixture.server.configureArtwork(try solidArtwork(.green), itemID: film.id, delay: 0)
            fixture.model.showDetail(film)
            try await waitUntil("The detail sidebar must use the film's green art over the mounted white home") {
                guard !fixture.model.detailLoading, let color = try? self.sampleBackgroundColor(host.controller.view) else { return false }
                return color.greenComponent > color.redComponent + 0.08
            }
            fixture.server.configureArtwork(try solidArtwork(.white), itemID: film.id, delay: 0)
            fixture.model.goBackFromDetail()
            try await settle(host.controller.view)
            let restored = try XCTUnwrap(heroInput(in: host.controller.view))
            XCTAssertEqual(restored.convert(restored.bounds, to: host.controller.view).minY, 0, accuracy: 1)
            try await waitUntil("The sidebar finishes dissolving to the white recommendation") {
                guard let tint = try? self.sampleBackgroundColor(host.controller.view) else { return false }
                return min(tint.redComponent, tint.greenComponent, tint.blueComponent) > 0.99
            }
            let homeColor = try sampleBackgroundColor(host.controller.view)
            XCTAssertGreaterThan(min(homeColor.redComponent, homeColor.greenComponent, homeColor.blueComponent), 0.9,
                                 "Returning from a non-banner entrance restores the visible poster, even for the same film")
            let sharedHeader = try sampleBackgroundColor(host.controller.view, x: frame.minX + frame.width * 0.78,
                                                        yFraction: 8 / size.height)
            XCTAssertEqual(sharedHeader.greenComponent, sharedHeader.redComponent, accuracy: 0.04,
                           "The returned home header should no longer expose the detail's green tint")
            let clearPicture = try sampleBackgroundColor(host.controller.view, x: frame.minX + frame.width * 0.92,
                                                        yFraction: (frame.minY + frame.height * 0.52) / size.height)
            XCTAssertGreaterThan(min(clearPicture.redComponent, clearPicture.greenComponent, clearPicture.blueComponent), 0.9,
                                 "The recommendation keeps its own clear white image below the shared header")
            func checkWhiteShelf() throws {
                let shelf = try sampleBackgroundColor(host.controller.view, x: frame.midX,
                                                      yFraction: (frame.maxY + 32) / size.height)
                XCTAssertGreaterThan(min(shelf.redComponent, shelf.greenComponent, shelf.blueComponent), 0.68,
                                     "The shelves follow the visible recommendation, independently of the retained header")
            }
            try checkWhiteShelf()
            var preferences = fixture.model.applicationPreferences
            preferences.showHomeRecommendations = false
            XCTAssertTrue(fixture.model.updateApplicationPreferences(preferences))
            try await waitUntil("Hidden recommendations clear their image preference") { artwork == nil }
            preferences.showHomeRecommendations = true
            XCTAssertTrue(fixture.model.updateApplicationPreferences(preferences))
            try await waitUntil("The remounted carousel republishes its own white artwork") {
                guard let artwork, let color = try? self.snapshotColor(artwork) else { return false }
                return min(color.redComponent, color.greenComponent, color.blueComponent) > 0.9
            }
            assertSameColor(try sampleBackgroundColor(host.controller.view), homeColor,
                            "Remounting the same recommendation leaves its sidebar unchanged")
            try await settle(host.controller.view)
            try checkWhiteShelf()
            XCTAssertEqual(fixture.server.unexpectedPaths, [])
        }
    }

    private func assertArtworkToolbarIcons(_ bitmap: NSBitmapImageRep, size: NSSize, frames: [String: CGRect],
                                           home: Bool, collapsed: Bool, light: Bool, context: String) throws {
        var keys = [home ? "toolbar-search" : "toolbar-refresh", "toolbar-more"]
        XCTAssertNil(frames[home ? "toolbar-refresh" : "toolbar-search"], context)
        if collapsed {
            keys.append("sidebar-toggle")
            if frames["toolbar-history"] != nil { keys.append("toolbar-history") }
        }
        for key in keys {
            let frame = try XCTUnwrap(frames[key], key)
            let icon = CGRect(x: frame.minX + 7, y: frame.midY - 11, width: 22, height: 22)
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: icon, viewSize: size, darkGlyphs: light), 3,
                                        "\(context) \(key) \(frame)")
        }
    }

    /// The same sky and two small landmarks are served at both requested widths.
    /// Uniform images miss the vertical jump introduced by a centered aspect fill.
    @MainActor
    func testSameBackdropKeepsTopAndCloudLandmarksWhenOpeningAndReturning() async throws {
        for (windowWidth, windowHeight, sourceWidth, collapsed) in [
            (1607, 978, 640, false), (1607, 978, 640, true),
            (930, 650, 640, false), (1607, 978, 860, false)
        ] {
            let size = NSSize(width: windowWidth, height: windowHeight)
            let scenario = "\(windowWidth)-\(sourceWidth)-\(collapsed)"
            let source = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: sourceWidth, pixelsHigh: 360,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: source)
            NSColor(srgbRed: 0.45, green: 0.78, blue: 1, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: sourceWidth, height: 360).fill()
            // A separate colour on the top edge distinguishes the sharp source
            // from the averaged window palette above the toolbar controls.
            NSColor.magenta.setFill()
            NSRect(x: sourceWidth / 5, y: 348, width: sourceWidth / 5, height: 12).fill()
            NSColor.red.setFill()
            NSRect(x: sourceWidth * 61 / 100 - 7, y: 330, width: 14, height: 14).fill()
            NSColor.green.setFill()
            NSRect(x: sourceWidth * 72 / 100 - 8, y: 269, width: 16, height: 16).fill()
            NSGraphicsContext.restoreGraphicsState()
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            var preferences = model.applicationPreferences
            preferences.autoRotateHomeRecommendations = false
            preferences.sidebarCollapsed = collapsed
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            fixture.server.configureArtwork(try XCTUnwrap(source.representation(using: .png, properties: [:])))
            var artwork: HomeArtworkSnapshot?
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: model, size: size, artworkReport: { artwork = $0 }, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            model.refresh()
            try await waitUntil("Load the recommendation") { artwork != nil && model.homeContentReady }
            try await settle(view)
            let film = try XCTUnwrap(model.homeRecommendations.first { $0.id == artwork?.itemID })
            let input = try XCTUnwrap(heroInput(in: view))
            let frame = input.convert(input.bounds, to: view)
            XCTAssertEqual(size.height - frame.height, 28 + 22 + 16 + 254 * 9.0 / 32, accuracy: 1,
                           "The shelf heading and half a resume image fit below the banner")

            func landmarks(_ name: String) throws -> [CGRect] {
                try savePreviewIfRequested(view, name: "landmarks-\(scenario)-\(name)")
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try assertArtworkToolbarIcons(bitmap, size: size, frames: frames, home: model.detail == nil,
                                              collapsed: collapsed, light: true,
                                              context: "\(scenario) \(name)")
                for y: CGFloat in [2, 5, 7] {
                    let top = try renderedColor(bitmap, at: CGPoint(x: frame.minX + frame.width * 0.30, y: y),
                                                viewSize: size)
                    XCTAssertGreaterThan(min(top.redComponent, top.blueComponent) - top.greenComponent, 0.65,
                                         "\(scenario) \(name) must show the source at y=\(y) without a tinted strip")
                }
                let pixels = try sRGBPixels(bitmap)
                let sx = CGFloat(bitmap.pixelsWide) / size.width
                let sy = CGFloat(bitmap.pixelsHigh) / size.height
                var markers = [CGRect.null, CGRect.null]
                let area = CGRect(x: frame.midX, y: 0, width: frame.width * 0.5 - 20,
                                  height: 0.34 * frame.height).intersection(view.bounds)
                guard !area.isEmpty else { XCTFail("Missing scan area for \(scenario)"); return markers }
                for y in 0..<Int(area.maxY) {
                    for x in Int(area.minX)..<Int(area.maxX) {
                        let offset = (Int(CGFloat(y) * sy) * bitmap.pixelsWide + Int(CGFloat(x) * sx)) * 4
                        let r = pixels[offset], g = pixels[offset + 1], b = pixels[offset + 2]
                        guard b < 100, max(r, g) > 190, min(r, g) < 100 else { continue }
                        let i = r > g ? 0 : 1
                        markers[i] = markers[i].union(CGRect(x: x, y: y, width: 1, height: 1))
                    }
                }
                for marker in markers {
                    XCTAssertGreaterThan(marker.height, 10, "\(scenario) \(name) must preserve both coloured landmarks")
                }
                return markers
            }
            let home = try landmarks("home")
            if windowWidth == 1607, sourceWidth == 640, !home[0].isNull {
                // Both wide views could otherwise agree on the same wrong
                // crop. The red marker is 23 source pixels below the top.
                XCTAssertEqual(home[0].midY, frame.width * 23 / 640, accuracy: 2)
            }
            for visit in 1...(collapsed ? 2 : 1) {
                model.showDetail(film)
                try await waitUntil("Both resolutions are loaded") {
                    !model.detailLoading && frames["detail-cinematic-hero"] != nil
                        && fixture.server.artworkRequestCount(.backdrop, itemID: film.id) >= 2
                }
                try await settleNavigationChange(view)
                let detail = try landmarks("detail")
                model.goBackFromDetail()
                try await settleNavigationChange(view)
                let returned = try landmarks("return")
                for (initial, (opened, restored)) in zip(home, zip(detail, returned)) {
                    guard !initial.isNull, !opened.isNull, !restored.isNull else { continue }
                    XCTAssertEqual(initial.midX, opened.midX, accuracy: 2, "\(scenario), visit \(visit)")
                    XCTAssertEqual(initial.midY, opened.midY, accuracy: 2, "\(scenario), visit \(visit)")
                    XCTAssertEqual(initial.midX, restored.midX, accuracy: 2, "\(scenario), visit \(visit)")
                    XCTAssertEqual(initial.midY, restored.midY, accuracy: 2, "\(scenario), visit \(visit)")
                }
            }
            XCTAssertEqual(fixture.server.artworkRequestCount(.backdrop, itemID: film.id), 2,
                           "Reopening a warm image must not trigger a new request")
            XCTAssertEqual(fixture.server.unexpectedPaths, [])
        }
    }

    @MainActor
    func testRecommendationPressKeepsSharpArtworkThroughDelayedDetailAndUpgrade() async throws {
        for scenario in [Handoff.upgrade, .unavailable, .removed, .forbidden] {
            try await checkRecommendationHandoff(scenario)
        }
    }

    @MainActor
    func testRecommendationPressPreservesBrightSidebarThroughDetailAndReturn() async throws {
        try await checkRecommendationHandoff(.brightSidebar)
    }

    @MainActor
    func testRecommendationPressKeepsUpgradedBackdropOverFallbackThumb() async throws {
        try await checkRecommendationHandoff(.upgradeFromThumb)
    }

    @MainActor
    func testRecommendationPressClearsSidebarWhenOnlySourceIsRevoked() async throws {
        for scenario in [Handoff.removed, .forbidden] {
            try await checkRecommendationHandoff(scenario, hasPoster: false)
        }
    }

    @MainActor
    func testDeniedBackdropDuringHeroEntranceDoesNotDuplicateTheCompactHeading() async throws {
        try await checkRecommendationHandoff(.forbidden, denyDuringEntrance: true)
    }

    @MainActor
    func testDeniedRecommendationCannotRedisplayTheSamePrimaryFromThePortraitCache() async throws {
        for sharedSource in [true, false] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            model.libraries = [MediaLibrary(id: "movies", name: "Fixture")]
            model.selectedLibraryID = "movies"
            let id = sharedSource ? "wide-primary" : "independent-primary"
            var row = detailArtworkMovie(id: id, hasBackdrop: !sharedSource, hasPoster: true)
            row["PrimaryImageAspectRatio"] = 1.78
            let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
            let client = try model.client(for: XCTUnwrap(model.connection))
            fixture.server.configureArtwork(try solidArtwork(.blue))
            let posterKey = MediaPoster.requestKey(model: model, item: item, role: .poster, requestWidth: 600)
            let bannerKey = MediaPoster.requestKey(model: model, item: item, role: .landscape,
                                                   requestWidth: 1600, libraryID: model.homeDisplayLibraryID)
            // The Recent card and the mounted banner have already received live responses.
            let cache = PosterCache.shared
            let warm = try await cache.requestEntry(key: posterKey, sources: item.artworkSources(for: .poster),
                                                    client: client, role: .poster, requestWidth: 600)
            let wide = try await cache.requestEntry(key: bannerKey, sources: item.artworkSources(for: .landscape),
                                                    client: client, role: .landscape, requestWidth: 1600)
            let portrait = try XCTUnwrap(warm), banner = try XCTUnwrap(wide)
            XCTAssertEqual(banner.source == portrait.source, sharedSource)
            let preview = try XCTUnwrap(banner.heroSnapshot(scope: HomeArtworkScope(model: model), itemID: id,
                                                           requestKey: bannerKey, accessRevision: model.windowArtworkRevision))
            let gate = DispatchQueue(label: "held-upgrade")
            gate.suspend()
            var released = false
            defer { if !released { gate.resume() } }
            let denied = expectation(description: "Upgrade returned 403")
            BrowseLayoutURLProtocol.handler = { request in
                if request.url?.path == "/Users/fixture-user/Items/" + id { return .init(body: row) }
                var reply = fixture.server.reply(to: request)
                if request.url?.query?.contains("MaxWidth=2560") == true {
                    reply.status = 403
                    reply.imageData = nil
                    reply.deliveryQueue = gate
                    reply.didComplete = { denied.fulfill() }
                } else if sharedSource && request.url?.path.hasSuffix("/Images/Primary") == true {
                    reply.status = 403
                    reply.imageData = nil
                }
                return reply
            }
            model.showDetail(item, fromHero: true)
            enum Frame: Equatable { case preview, waiting, empty, cachedPortrait, unexpected }
            func frame(_ artwork: DetailArtwork) -> Frame {
                if artwork.landscape === banner.image && artwork.poster == nil && artwork.appearance.hasArtwork { return .preview }
                guard artwork.landscape == nil, !artwork.landscapePending else { return .unexpected }
                if artwork.poster === portrait.image && artwork.appearance.hasArtwork { return .cachedPortrait }
                guard artwork.poster == nil, !artwork.appearance.hasArtwork else { return .unexpected }
                return artwork.posterPending ? .waiting : .empty
            }
            var frames: [Frame] = []
            let host = NSHostingController(rootView: DetailArtworkHost(model: model, item: item, preview: preview,
                policyOverride: HomeAtmospherePolicy(reduceTransparency: false, increasedContrast: false, reduceMotion: true)) { artwork in
                Color.clear.onChange(of: frame(artwork), initial: true) { _, state in frames.append(state) }
            })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            host.view.frame.size = NSSize(width: 320, height: 180)
            defer { window.contentViewController = nil; window.close() }
            try await waitUntil("The exact hero is mounted while its upgrade is pending") {
                host.view.layoutSubtreeIfNeeded()
                return !model.detailLoading && !frames.isEmpty &&
                    fixture.server.artworkRequestCount(banner.source.type, itemID: id, width: 2560) == 1
            }
            XCTAssertEqual(frames, [.preview])
            XCTAssertEqual(model.detail?.id, id)
            XCTAssertNil(model.errorMessage)
            let hit = try await cache.requestEntry(key: posterKey, sources: item.artworkSources(for: .poster),
                                                   client: client, role: .poster, requestWidth: 600)
            XCTAssertTrue(hit === portrait, "The stale image must actually be cached before the denial")
            XCTAssertEqual(fixture.server.artworkRequestCount(.primary, itemID: id, width: 600), 1)
            gate.resume(); released = true
            await fulfillment(of: [denied], timeout: 5)
            try await waitUntil("The compact header must finish resolving its portrait") {
                frames.last == .empty || frames.last == .cachedPortrait || frames.last == .unexpected
            }
            try await settle(host.view)
            XCTAssertFalse(frames.contains(.unexpected))
            XCTAssertEqual(frames.last, sharedSource ? .empty : .cachedPortrait)
            XCTAssertEqual(frames.contains(.cachedPortrait), !sharedSource, "A denied image cannot flash back even briefly")
            XCTAssertEqual(fixture.server.artworkRequestCount(.primary, itemID: id, width: 600), 1)
            XCTAssertEqual(model.detail?.id, id, "An image rejection does not dismiss the film")
            XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
            await model.shutdown()
        }
    }

    private enum Handoff: String { case upgrade, upgradeFromThumb, brightSidebar, unavailable, removed, forbidden }

    @MainActor
    private func checkRecommendationHandoff(_ scenario: Handoff, hasPoster: Bool = true,
                                             denyDuringEntrance: Bool = false) async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }

        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        // A Recent card for this same movie would warm the 600 px portrait before opening detail.
        preferences.showRecentlyAdded = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let id = scenario.rawValue
        func portraitRequests() -> Int {
            fixture.server.artworkRequestCount(.primary, itemID: id, width: 600)
        }
        // The removed case retains an unused fallback but withdraws the actual
        // image. Matching the item or any overlapping candidate is unsafe.
        var movie = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: hasPoster)
        if hasPoster && [.removed, .unavailable, .upgradeFromThumb].contains(scenario) {
            movie["ImageTags"] = ["Primary": "poster", "Thumb": "thumb"]
        }
        var full = movie
        if scenario == .removed { full.removeValue(forKey: "BackdropImageTags") }
        // A thin red line on blue or cyan disappears in the blurred field and loses
        // contrast in the 160px palette thumbnail. Only the hero preserves it.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 360,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let bright = scenario == .brightSidebar
        (bright ? NSColor.cyan : NSColor.blue).setFill()
        NSRect(x: 0, y: 0, width: 640, height: 360).fill()
        NSColor.red.setFill()
        NSRect(x: 318, y: 220, width: 4, height: 100).fill()
        NSGraphicsContext.restoreGraphicsState()
        // An unconfigured 1600px Backdrop returns 404 and selects the Thumb.
        // The independently supplied 2560px response then upgrades it.
        fixture.server.configureArtwork(try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                        itemID: id, delay: 0, type: scenario == .upgradeFromThumb ? .thumb : .backdrop)
        if hasPoster {
            fixture.server.configureArtwork(try solidArtwork(.white), itemID: id, delay: 0, type: .primary)
        }
        if scenario == .unavailable {
            // A cold detail could use this Thumb, but it is a different image
            // and should not displace a matching higher priority Backdrop.
            fixture.server.configureArtwork(try solidArtwork(.green), itemID: id, delay: 0, type: .thumb)
        }
        // The cyan upgrade removes only the marker. Keep the leading edge
        // identical so a navigation scrim cannot masquerade as a colour change.
        let highResolution = try solidArtwork(bright ? .cyan : .green)
        let delivered = scenario == .removed ? nil : expectation(description: "2560 response delivered")
        let metadata = DispatchQueue(label: "detail.readback"), image = DispatchQueue(label: "detail.upgrade")
        metadata.suspend(); image.suspend()
        var waitingForMetadata = true, waitingForImage = true
        defer {
            if waitingForMetadata { metadata.resume() }
            if waitingForImage { image.resume() }
        }
        BrowseLayoutURLProtocol.handler = { request in
            switch request.url?.path {
            case "/Users/fixture-user/Items": return .init(body: ["Items": [movie], "TotalRecordCount": 1])
            case "/Users/fixture-user/Items/" + id: return .init(body: full, deliveryQueue: metadata)
            default:
                var reply = fixture.server.reply(to: request)
                if let url = request.url, url.path.hasPrefix("/Items/" + id + "/Images/Backdrop"),
                   URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(
                    URLQueryItem(name: "MaxWidth", value: "2560")) == true {
                    reply.deliveryQueue = image
                    switch scenario {
                    case .unavailable: reply.status = 404
                    case .forbidden: reply.status = 403
                    case .upgrade, .upgradeFromThumb, .brightSidebar, .removed: reply.status = 200
                    }
                    reply.imageData = reply.status == 200 ? highResolution : nil
                    reply.didComplete = { delivered?.fulfill() }
                }
                return reply
            }
        }
        let presentation = DetailPresentation()
        var artwork: HomeArtworkSnapshot?
        var frames: [String: CGRect] = [:]
        var watchCompactReturn = false
        var movedFromCompact = false
        let size = NSSize(width: 1220, height: 820)
        let host = makeHost(model: model, size: size, detailPresentation: presentation,
                            artworkReport: { artwork = $0 }, sidebarReport: { latest in
                                frames = latest
                                if watchCompactReturn && latest["moving-hero-title"] != nil { movedFromCompact = true }
                            }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.setContentSize(size)
        host.window.orderFront(nil)
        model.refresh()
        try await waitUntil("The banner must be visible before pressing it") { artwork?.itemID == id }
        try await settleNavigationChange(view)
        let input = try XCTUnwrap(heroInput(in: view))
        let x = input.convert(input.bounds, to: view).midX
        func marker() throws -> CGFloat {
            view.layoutSubtreeIfNeeded()
            let color = try sampleBackgroundColor(view, x: x, yFraction: 0.18)
            return color.redComponent - color.greenComponent
        }
        func press(_ title: String) throws {
            let control = try XCTUnwrap(nodes(in: view).first { name($0) == title }, title)
            XCTAssertTrue((control as AnyObject).accessibilityPerformPress?() == true)
        }
        var sidebarBaseline: [CGFloat: NSColor] = [:]
        func checkSidebar(_ stage: String) throws {
            guard bright else { return }
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            for y: CGFloat in [0.02, 0.45, 0.9] {
                let tint = try renderedColor(bitmap, at: CGPoint(x: 4, y: y * view.bounds.height), viewSize: view.bounds.size)
                if let initial = sidebarBaseline[y] {
                    assertSameColor(tint, initial, "Bright cyan sidebar at \(stage), height \(y)")
                } else {
                    // A display profile can shift pure cyan by a few RGB steps.
                    // Compare each later frame to this window's initial draw.
                    XCTAssertLessThan(tint.redComponent, 0.02)
                    XCTAssertGreaterThan(min(tint.greenComponent, tint.blueComponent), 0.98)
                    sidebarBaseline[y] = tint
                }
            }
            let row = try XCTUnwrap(frames["navigation-continuing"])
            let label = CGRect(x: row.minX + 40, y: row.midY - 9, width: 44, height: 18)
            XCTAssertGreaterThan(try renderedContrast(bitmap, in: label, viewSize: view.bounds.size, darkGlyphs: true),
                                 4.5, "Sidebar needs dark, legible labels at \(stage)")
        }
        XCTAssertGreaterThan(try marker(), 0.90, "Sharp source marker on home")
        try checkSidebar("home")
        XCTAssertEqual(portraitRequests(), 0, "The portrait must start cold")
        try press("查看推荐 色彩验收 详情")
        try await waitUntil("Detail loads independently of both delayed responses") {
            model.detail?.id == id && fixture.server.artworkRequestCount(.backdrop, itemID: id) == 2
        }
        XCTAssertTrue(model.detailLoading)
        let openingItem = try XCTUnwrap(model.detail)
        let portraitKey = MediaPoster.requestKey(model: model, item: openingItem, role: .poster, requestWidth: 600)
        XCTAssertEqual(openingItem.artworkSources(for: .poster).isEmpty, !hasPoster)
        XCTAssertEqual(portraitRequests(), 0, "The mounted banner already supplies a usable backdrop")
        XCTAssertTrue(presentation.motion.stationary, "The recommendation uses a shared, stationary entrance")
        XCTAssertEqual(presentation.motion.scale, 1)
        XCTAssertEqual(presentation.motion.offset, .zero, "Do not move an already aligned hero")
        if denyDuringEntrance {
            try await waitUntil("Observe a shared title before revoking the backdrop") {
                frames["moving-hero-title"] != nil && frames["detail-hero-info"] != nil
            }
            image.resume(); waitingForImage = false
            if let delivered { await fulfillment(of: [delivered], timeout: 5) }
            try await waitUntil("Only the compact heading should remain") {
                view.layoutSubtreeIfNeeded()
                return frames["detail-hero-info"] == nil && frames["detail-hero-title"] != nil
            }
            XCTAssertNil(frames["moving-hero-title"], "A compact heading has no matching motion destination")
            metadata.resume(); waitingForMetadata = false
            try await waitUntil("Finish the denied entrance") { !presentation.isTransitioning && !model.detailLoading }
            XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
            await model.shutdown()
            return
        }
        XCTAssertGreaterThan(try marker(), 0.80, "First layout after pressing the banner")
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertGreaterThan(try marker(), 0.80, "The two layers must not fade out together")
        try checkSidebar("entering")
        try await waitUntil("The transition must finish even before metadata") { !presentation.isTransitioning }
        try await settle(view)
        XCTAssertEqual(model.windowPalette?.source, .detail)
        XCTAssertEqual(model.windowPalette?.itemID, id)
        XCTAssertGreaterThan(try marker(), 0.90, "Neither the poster nor a blurred palette may replace the image")
        try checkSidebar("detail before metadata")
        XCTAssertEqual(portraitRequests(), 0, "Neither metadata nor the HD upgrade has completed yet")
        metadata.resume(); waitingForMetadata = false
        try await waitUntil("Only the high resolution image is still pending") { !model.detailLoading }
        try await settle(view)
        if scenario == .removed {
            XCTAssertNil(model.detail?.artworkSources(for: .detailBackdrop).first { $0.type == .backdrop })
            XCTAssertLessThan(abs(try marker()), 0.1, "Readback removed the actual banner source")
        } else {
            XCTAssertGreaterThan(try marker(), 0.90, "Metadata readback must preserve the image")
        }
        try checkSidebar("detail waiting for the upgrade")
        image.resume(); waitingForImage = false
        if let delivered { await fulfillment(of: [delivered], timeout: 5) }
        if scenario == .upgrade {
            // Sample a small plain blue patch near the marker. The delayed
            // 2560 response is pure green, so a cut skips all mixed frames.
            let patch = CGRect(x: x + 12, y: view.bounds.height * 0.18, width: 4, height: 4)
            let buffer = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: patch))
            // Below the sharp image and to the right of the copy, only
            // the blurred field can produce a mixed blue-to-green pixel.
            let pane = try XCTUnwrap(frames["content"])
            let fieldPatch = CGRect(x: pane.maxX - 64, y: pane.minY + FilmHeroLayout(viewport: pane.size).detailHeight + 32,
                                    width: 4, height: 4).integral
            let fieldBuffer = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: fieldPatch))
            var fieldBlended = false, fieldGreen: CGFloat = 0
            let deadline = ContinuousClock.now + .seconds(1)
            let title = try XCTUnwrap(frames["detail-hero-title"]).integral
            let heading = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: title))
            var blended = false, maximumGreen: CGFloat = 0, minimumContrast = Double.infinity
            repeat {
                view.cacheDisplay(in: patch, to: buffer)
                let tint = try renderedColor(buffer, at: CGPoint(x: 2, y: 2), viewSize: patch.size)
                let green = tint.greenComponent, blue = tint.blueComponent
                XCTAssertGreaterThan(green + blue, 0.85, "Both images faded out during the upgrade")
                XCTAssertGreaterThanOrEqual(green, maximumGreen - 0.04, "An old preview flashed back")
                maximumGreen = max(maximumGreen, green)
                view.cacheDisplay(in: fieldPatch, to: fieldBuffer)
                let field = try renderedColor(fieldBuffer, at: CGPoint(x: 2, y: 2), viewSize: fieldPatch.size)
                XCTAssertGreaterThan(field.greenComponent + field.blueComponent, 0.85, "The lower field flashed dark")
                XCTAssertGreaterThanOrEqual(field.greenComponent, fieldGreen - 0.04, "The lower field flashed back")
                fieldGreen = max(fieldGreen, field.greenComponent)
                if min(field.greenComponent, field.blueComponent) > 0.18 { fieldBlended = true }
                // A dark preview and a bright upgrade need opposite ink.
                // Sample both the heading and its backing on every frame.
                view.cacheDisplay(in: title, to: heading)
                let levels = try renderedLuminances(heading, in: CGRect(origin: .zero, size: title.size), viewSize: title.size)
                let ratio = (levels[levels.count * 49 / 50] + 0.05) / (levels[levels.count / 50] + 0.05)
                minimumContrast = min(minimumContrast, ratio)
                if min(green, blue) > 0.08 { blended = true }
                if green > 0.98 && field.greenComponent > 0.98 { break }
                try await Task.sleep(for: .milliseconds(16))
            } while ContinuousClock.now < deadline
            XCTAssertTrue(blended, "Upgrade must contain visible blue-to-green intermediate frames")
            XCTAssertGreaterThan(maximumGreen, 0.98)
            XCTAssertTrue(fieldBlended, "The blurred field must dissolve even when the title changes polarity")
            XCTAssertGreaterThan(fieldGreen, 0.98)
            XCTAssertGreaterThanOrEqual(minimumContrast, 4.5, "Keep the title legible during the entire upgrade")
        }
        try await settleNavigationChange(view)
        switch scenario {
        case .upgrade, .upgradeFromThumb, .brightSidebar:
            if scenario == .upgradeFromThumb {
                XCTAssertEqual(fixture.server.artworkRequestCount(.thumb, itemID: id), 1)
            }
            XCTAssertLessThan(try marker(), -0.90, "The 2560 response must replace the original")
            try await Task.sleep(for: .seconds(SeatMotion.posterDuration))
            try checkSidebar("settled high resolution")
            if !bright {
                let tint = try sampleBackgroundColor(view)
                XCTAssertGreaterThan(tint.greenComponent - tint.blueComponent, 0.80,
                                     "The replacement green field must supersede the blue preview")
            }
            try press("后退")
            try await waitUntil("The return starts before settling on the banner") {
                model.detail == nil && presentation.isTransitioning
            }
            XCTAssertTrue(presentation.motion.stationary, "An idle transition also has unit scale and zero offset")
            XCTAssertEqual(presentation.motion.scale, 1)
            XCTAssertEqual(presentation.motion.offset, .zero)
            try await waitUntil("Back returns to the same recommendation") {
                model.detail == nil && artwork?.itemID == id && !presentation.isTransitioning
            }
            XCTAssertEqual(presentation.motion, .idle)
            try await settleNavigationChange(view)
            XCTAssertGreaterThan(try marker(), 0.90, "The original banner must be restored before reopening")
            try checkSidebar("back")
            XCTAssertEqual(portraitRequests(), 0, "Back must not start a portrait task on the outgoing detail")
            if bright {
                try await chooseToolbarAction("前进", in: view)
                try await waitUntil("History restores the recommendation detail") {
                    model.detail?.id == id && !model.detailLoading && !presentation.isTransitioning
                }
                try await settleNavigationChange(view)
                XCTAssertLessThan(try marker(), -0.90)
                try checkSidebar("forward")
                try press("后退")
                try await waitUntil("Return to the banner for a new press") {
                    model.detail == nil && artwork?.itemID == id && !presentation.isTransitioning
                }
                try await settleNavigationChange(view)
            }
            try press("查看推荐 色彩验收 详情")
            if !bright {
                // A temporary blue preview can enqueue a full blue dissolve
                // before the cached green detail is republished. Both end
                // states look correct, so sample the sidebar in between.
                let patch = CGRect(x: 3, y: view.bounds.midY, width: 4, height: 4)
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: patch))
                let deadline = ContinuousClock.now + .seconds(SeatMotion.posterDuration + 0.3)
                var minimumGreen: CGFloat = 1
                repeat {
                    view.cacheDisplay(in: patch, to: bitmap)
                    let tint = try renderedColor(bitmap, at: CGPoint(x: 2, y: 2), viewSize: patch.size)
                    minimumGreen = min(minimumGreen, tint.greenComponent - tint.blueComponent)
                    try await Task.sleep(for: .milliseconds(20))
                } while ContinuousClock.now < deadline
                XCTAssertGreaterThan(minimumGreen, 0.80, "Reopening must not replay the superseded blue preview")
            }
            try await waitUntil("Reopen from memory") {
                model.detail?.id == id && !model.detailLoading && !presentation.isTransitioning
            }
            try await settleNavigationChange(view)
            XCTAssertLessThan(try marker(), -0.90)
            try checkSidebar("reopened from cache")
        case .unavailable:
            XCTAssertGreaterThan(try marker(), 0.90, "A failed upgrade must leave the valid original intact")
            XCTAssertEqual(fixture.server.artworkRequestCount(.thumb, itemID: id), 0)
            XCTAssertEqual(model.windowPalette?.source, .detail)
            XCTAssertEqual(model.windowPalette?.itemID, id)
            model.libraries = []
            try await settleNavigationChange(view)
            XCTAssertNil(model.detail)
            XCTAssertLessThan(abs(try marker()), 0.1, "Loss of library access must clear the image")
        case .removed:
            XCTAssertLessThan(abs(try marker()), 0.1, "Late high resolution data must not resurrect a removed image")
        case .forbidden:
            XCTAssertLessThan(abs(try marker()), 0.1, "Access denied must revoke the preview instead of leaving it on screen")
        }
        if hasPoster && (scenario == .removed || scenario == .forbidden) {
            let current = try XCTUnwrap(model.detail)
            XCTAssertEqual(MediaPoster.requestKey(model: model, item: current, role: .poster, requestWidth: 600),
                           portraitKey, "Only the backdrop changed")
            try await waitUntil("Compact detail loads the unchanged portrait and replaces the old sidebar") {
                portraitRequests() == 1 && model.windowPalette?.source == .detail &&
                    model.windowPalette?.itemID == id && model.windowPalette?.sidebarField == nil
            }
        } else {
            XCTAssertEqual(portraitRequests(), 0, "Do not load a hidden or undeclared portrait")
        }
        if !hasPoster {
            XCTAssertNil(model.windowPalette?.itemID, "A withdrawn or forbidden image has no valid replacement")
            let tint = try sampleBackgroundColor(view)
            XCTAssertLessThan(tint.blueComponent - tint.redComponent, 0.1, "The old blue sidebar must be gone")
        }
        XCTAssertEqual(fixture.server.artworkRequestCount(.backdrop, itemID: id), 2)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
        if scenario == .forbidden || scenario == .removed {
            XCTAssertNil(frames["detail-hero-info"])
            watchCompactReturn = true
            try press("后退")
            try await waitUntil("Return without a shared cinematic source") {
                model.detail == nil && !presentation.isTransitioning
            }
            XCTAssertFalse(movedFromCompact)
        }
    }

    @MainActor
    func testDetailProtectsCopyLocallyWithoutDarkeningTheWholeArtwork() async throws {
        for light in [true, false] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            model.selectedLibraryID = "movies"
            let id = "contrast-\(light)"
            let source = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 360,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: source)
            (light ? NSColor.white : NSColor.black).setFill()
            NSRect(x: 0, y: 0, width: 640, height: 360).fill()
            // Opposite-tone patches behind the actual toolbar title and film title.
            (light ? NSColor.black : NSColor.white).setFill()
            NSRect(x: 0, y: 330, width: 230, height: 30).fill()
            NSRect(x: 560, y: 330, width: 80, height: 30).fill()
            NSRect(x: 0, y: 68, width: 150, height: 80).fill()
            NSGraphicsContext.restoreGraphicsState()
            var row = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            row["Overview"] = String(repeating: "在山里的朋友一起踏上旅程。", count: 24)
            let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
            fixture.server.configureArtwork(try XCTUnwrap(source.representation(using: .png, properties: [:])), itemID: id, delay: 0)
            let detail = row
            BrowseLayoutURLProtocol.handler = { request in
                if request.url?.path == "/Users/fixture-user/Items/" + id { return .init(body: detail) }
                return fixture.server.reply(to: request)
            }
            var frames: [String: CGRect] = [:]
            let size = NSSize(width: 1607, height: 978)
            let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            model.navigate(to: "recent")
            model.showDetail(item)
            try await waitUntil("Load the high-contrast film") {
                !model.detailLoading && fixture.server.artworkRequestCount(.backdrop, itemID: id) > 0
                    && frames["detail-hero-title"] != nil
            }
            try await settleNavigationChange(view)
            try savePreviewIfRequested(view, name: id)
            let pane = try XCTUnwrap(frames["content"])
            let title = try XCTUnwrap(frames["detail-hero-title"])
            let toolbar = try XCTUnwrap(frames["toolbar-title"])
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            XCTAssertNil(frames["detail-hero-logo"], "A film without a logo must keep readable text")
            // These solid patches invert the picture behind both toolbar ends.
            try assertArtworkToolbarIcons(bitmap, size: size, frames: frames, home: false, collapsed: false, light: !light, context: id)
            // Both points are in the same solid patch above the title. A
            // rectangular tint beyond the glyphs would veil only the first.
            let overTitle = try renderedColor(bitmap, at: CGPoint(x: toolbar.midX, y: toolbar.minY - 4), viewSize: size)
            let nearby = try renderedColor(bitmap, at: CGPoint(x: toolbar.maxX + 20, y: toolbar.minY - 4), viewSize: size)
            XCTAssertEqual(overTitle.brightnessComponent, nearby.brightnessComponent, accuracy: 0.08)
            // Dense titles should not merge into a bar above or below the
            // line. At least half the artwork in each adjacent row stays clear.
            for y in [toolbar.minY - 1, toolbar.maxY] {
                let strip = CGRect(x: toolbar.minX, y: y, width: toolbar.width, height: 1)
                let levels = try renderedLuminances(bitmap, in: strip, viewSize: size)
                XCTAssertEqual(levels[levels.count / 2], light ? 0 : 1, accuracy: 0.1,
                               "Keep the local artwork visible around the title, y \(y)")
            }
            for region in [title, toolbar] {
                XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: region, viewSize: size, darkGlyphs: light),
                                            4.5, "Preserve legibility over the local opposite tone: \(region)")
            }
            for fraction in [0.57, 0.67, 0.78] {
                let point = CGPoint(x: pane.maxX - 110, y: pane.height * fraction)
                let color = try renderedColor(bitmap, at: point, viewSize: size)
                if light {
                    XCTAssertGreaterThan(min(color.redComponent, color.greenComponent, color.blueComponent), 0.85,
                                         "A light picture must stay light away from the text at \(point)")
                } else {
                    XCTAssertLessThan(max(color.redComponent, color.greenComponent, color.blueComponent), 0.15,
                                      "A dark picture must stay dark away from the text at \(point)")
                }
            }
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = true
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            try await settleNavigationChange(view)
            try savePreviewIfRequested(view, name: id + "-collapsed")
            XCTAssertNotNil(frames["toolbar-history"])
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try assertArtworkToolbarIcons(bitmap, size: size, frames: frames, home: false, collapsed: true, light: !light, context: id)
            XCTAssertEqual(fixture.server.unexpectedPaths, [])
        }
    }

    @MainActor
    func testReadableDetailToolbarArtworkKeepsItsColorBetweenTheLetters() async throws {
        for light in [true, false] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            model.selectedLibraryID = "movies"
            let id = "naturally-readable-\(light)"
            let color = light ? NSColor(srgbRed: 0.49, green: 0.74, blue: 0.41, alpha: 1)
                              : NSColor(srgbRed: 0.36, green: 0.38, blue: 0.45, alpha: 1)
            // A tree or window elsewhere in the top row should not trigger a
            // full halo when the actual title is already on a legible patch.
            let artwork = try solidArtwork(color, topBand: light ? .black : .white, topBandX: 112..<156)
            fixture.server.configureArtwork(artwork, itemID: id, delay: 0)
            let row = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            BrowseLayoutURLProtocol.handler = { request in
                if request.url?.path == "/Users/fixture-user/Items/" + id { return .init(body: row) }
                return fixture.server.reply(to: request)
            }
            let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
            var frames: [String: CGRect] = [:]
            let size = NSSize(width: 1120, height: 690)
            let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            model.showDetail(item)
            try await waitUntil("Load an already legible backdrop") {
                model.windowPalette?.itemID == id && frames["detail-cinematic-hero"] != nil && !model.detailLoading
            }
            try await settleNavigationChange(view)
            try savePreviewIfRequested(view, name: id)
            let title = try XCTUnwrap(frames["toolbar-title"])
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let adjacent = try renderedLuminances(bitmap, in: title.offsetBy(dx: title.width + 12, dy: 0), viewSize: size)
            let levels = try renderedLuminances(bitmap, in: title, viewSize: size)
            let gap = levels[light ? levels.count * 19 / 20 : levels.count / 20]
            XCTAssertEqual(gap, adjacent[adjacent.count / 2], accuracy: 0.03, "Avoid a bright or dark strip behind the title")
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: title, viewSize: size, darkGlyphs: light), 4.5)
            await model.shutdown()
        }
    }

    @MainActor
    func testDetailToolbarTracksVisibleArtworkWhenTheSameFilmLosesItsBackdrop() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.selectedLibraryID = "movies"
        let id = "same-film"
        fixture.server.configureArtwork(try solidArtwork(.white), itemID: id, delay: 0)
        let size = NSSize(width: 1120, height: 690)
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        for hasBackdrop in [true, false] {
            let row = detailArtworkMovie(id: id, hasBackdrop: hasBackdrop, hasPoster: false)
            BrowseLayoutURLProtocol.handler = { request in
                if request.url?.path == "/Users/fixture-user/Items/" + id { return .init(body: row) }
                return fixture.server.reply(to: request)
            }
            let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
            model.showDetail(item)
            try await waitUntil("Refresh the same film with a changed image declaration") {
                !model.detailLoading && model.detail?.id == id && model.windowPalette?.itemID == id
                    && (frames["detail-cinematic-hero"] != nil) == hasBackdrop
            }
            try await settleNavigationChange(view)
            try savePreviewIfRequested(view, name: "same-film-\(hasBackdrop)")
            let title = try XCTUnwrap(frames["toolbar-title"])
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: title, viewSize: size, darkGlyphs: hasBackdrop),
                                        4.5, "The retained window palette must not paint a stale title backing (backdrop: \(hasBackdrop))")
            // Render at one device pixel per point even when the test host is
            // on a Retina screen. Dense glyphs cover more of the title here.
            let standard = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width),
                pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            standard.size = size
            view.cacheDisplay(in: view.bounds, to: standard)
            XCTAssertGreaterThanOrEqual(try renderedContrast(standard, in: title, viewSize: size, darkGlyphs: hasBackdrop),
                                        4.5, "The toolbar title must stay readable at 1× (backdrop: \(hasBackdrop))")
        }
    }

    @MainActor
    func testHomeMissingArtworkPreservesHeaderButClearsShelves() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let pending = DispatchQueue(label: "hold-missing-home-artwork")
        pending.suspend()
        var released = false
        defer { if !released { pending.resume() } }
        func serve(_ id: String) {
            let item = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            BrowseLayoutURLProtocol.handler = { request in
                if request.url?.path == "/Users/fixture-user/Items" {
                    return .init(body: ["Items": [item], "TotalRecordCount": 1])
                }
                var reply = fixture.server.reply(to: request)
                if request.url?.path.hasPrefix("/Items/missing/Images/") == true {
                    reply.deliveryQueue = pending
                }
                return reply
            }
        }
        fixture.server.configureArtwork(try solidArtwork(.white), itemID: "white", delay: 0)
        serve("white")
        let size = NSSize(width: 930, height: 1000)
        let host = makeHost(model: model, size: size)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        model.refresh()
        // A published palette can precede the AppKit split view's next draw.
        // Establish the actual colours before suspending the next request.
        try await waitUntil("White home is visible in both the header and sidebar") {
            guard model.homeContentReady, model.windowPalette?.itemID == "white",
                  let header = try? self.sampleBackgroundColor(view, x: 740, yFraction: 0.008),
                  let sidebar = try? self.sampleBackgroundColor(view, yFraction: 0.9) else { return false }
            return header.redComponent > 0.6 && sidebar.redComponent > 0.68
        }
        try await settle(view)
        let header = try sampleBackgroundColor(view, x: 740, yFraction: 0.008)
        let sidebar = try sampleBackgroundColor(view, yFraction: 0.9)
        XCTAssertGreaterThan(header.redComponent, 0.94, "The loaded image must reach the window edge without a tinted band")
        XCTAssertGreaterThan(sidebar.redComponent, 0.68)
        // The retained window palette has its own reading gradient. It is
        // only seen here when the next slide has no picture to cover it.
        let field = try XCTUnwrap(model.windowColorField)
        let fallback = NSHostingView(rootView: HomeAtmosphereBackground(blurredBackground: field))
        fallback.frame = view.bounds
        view.addSubview(fallback)
        fallback.layoutSubtreeIfNeeded()
        let expected = try sampleBackgroundColor(fallback, x: 740, yFraction: 0.008)
        fallback.removeFromSuperview()
        XCTAssertGreaterThan(expected.redComponent, 0.6)
        serve("missing")
        model.refreshFromToolbar()
        try await waitUntil("New hero is visible but its image request is suspended") {
            !model.isToolbarRefreshing && model.homeRecommendations.first?.id == "missing"
                && fixture.server.heroArtworkRequestsByItem["missing"] == 1
        }
        for stage in ["pending", "404"] {
            if stage == "404" {
                pending.resume()
                released = true
                try await waitUntil("Missing image returns 404") { fixture.server.completedHeroArtworkIDs.contains("missing") }
            }
            try await settle(view)
            let hero = try XCTUnwrap(heroInput(in: view))
            let frame = hero.convert(hero.bounds, to: view)
            let upper = try sampleBackgroundColor(view, x: frame.midX, yFraction: (frame.maxY - 3) / size.height)
            let lower = try sampleBackgroundColor(view, x: frame.midX, yFraction: (frame.maxY + 3) / size.height)
            XCTAssertLessThan(lower.redComponent, 0.25, stage)
            XCTAssertEqual(upper.redComponent, lower.redComponent, accuracy: 0.06, stage)
            XCTAssertEqual(upper.greenComponent, lower.greenComponent, accuracy: 0.06, stage)
            XCTAssertEqual(upper.blueComponent, lower.blueComponent, accuracy: 0.06, stage)
            XCTAssertTrue(model.windowColorField === field)
            assertSameColor(try sampleBackgroundColor(view, x: 740, yFraction: 0.008), expected, stage)
            assertSameColor(try sampleBackgroundColor(view, yFraction: 0.9), sidebar, stage)
            try savePreviewIfRequested(view, name: "home-retained-header-" + stage)
        }
    }

    @MainActor
    func testErrorBannerRemainsLegibleOverRetainedBrightArtwork() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureArtwork(try solidArtwork(.white))
        let model = fixture.model
        let size = NSSize(width: 930, height: 740)
        let host = makeHost(model: model, size: size)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        model.refresh()
        try await waitUntil("A white recommendation has tinted the window") {
            model.homeContentReady && model.windowPalette != nil
        }
        // A transient network failure leaves the existing library accessible.
        let message = "网络暂时不可用，请稍后重试。"
        model.errorMessage = message
        try await settleNavigationChange(view)
        XCTAssertNotNil(model.windowPalette)
        try savePreviewIfRequested(view, name: "home-bright-error")
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let controls = nodes(in: view)
        for label in [message, "重新登录", "重试", "关闭提示"] {
            let regions = controls.compactMap { node -> CGRect? in
                guard name(node) == label || (node as AnyObject).accessibilityHelp?() == label,
                      let screen = (node as AnyObject).accessibilityFrame?() else { return nil }
                return view.convert(host.window.convertFromScreen(screen), from: nil)
            }
            let region = try XCTUnwrap(regions.first {
                view.bounds.contains($0) && !$0.isEmpty && $0.minY >= SeatSidebarMetrics.titlebarHeight && $0.maxY < 130
            }, label)
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: region, viewSize: size),
                                        label == "关闭提示" ? 3 : 4.5, label)
        }
    }

    @MainActor
    func testMissingArtworkLabelsMeetContrastInBothOrientations() async throws {
        let item = try XCTUnwrap(makeFixture().items.first)
        for role in [MediaArtworkRole.poster, .landscape] {
            let size = role == .poster ? NSSize(width: 152, height: 216) : NSSize(width: 254, height: 143)
            let content = MediaPosterContent(image: nil, pending: false, item: item, role: role)
                .preferredColorScheme(.dark)
            let controller = NSHostingController(rootView: content)
            controller.sizingOptions = []
            let frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            defer { window.contentViewController = nil; window.close() }
            let view = controller.view
            view.frame = frame
            try await settle(view)
            try savePreviewIfRequested(view, name: "missing-\(role.rawValue)")
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            // Sample only the caption below the film symbol, never the symbol itself.
            let caption = NSRect(x: frame.midX - 34, y: frame.midY + 14, width: 68, height: 16)
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: caption, viewSize: size),
                                        4.5, role == .poster ? "暂无海报" : "暂无横版海报")
        }
    }

    @MainActor
    func testHiddenHomeRecommendationsProtectLibraryActions() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureArtwork(try solidArtwork(.white))
        let model = fixture.model
        let size = NSSize(width: 930, height: 1080)
        let host = makeHost(model: model, size: size)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        model.refresh()
        try await waitUntil("Load white recommendations") { model.homeContentReady && model.windowPalette != nil }
        var preferences = model.applicationPreferences
        preferences.showHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        try await settleNavigationChange(view)
        XCTAssertNil(heroInput(in: view))
        XCTAssertNotNil(model.windowPalette)
        try savePreviewIfRequested(view, name: "home-hidden-white")
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        for label in ["浏览片库", "查看本库全部"] {
            // The sidebar also has a Browse Library button. Filter in the
            // host view's coordinates before choosing the header action.
            let actions = nodes(in: view).compactMap { element -> CGRect? in
                guard (element as AnyObject).accessibilityRole?() == .button, name(element) == label,
                      let screen = (element as AnyObject).accessibilityFrame?() else { return nil }
                return view.convert(host.window.convertFromScreen(screen), from: nil)
            }
            let visible = try XCTUnwrap(actions.first {
                view.bounds.contains($0) && $0.minX > view.bounds.midX && !$0.isEmpty
            }, label)
            // Same height, immediately left of the action. A per-label black
            // plate gives good text contrast but leaves a visible seam here.
            let gutter = NSRect(x: visible.minX - 16, y: visible.minY, width: 6, height: visible.height)
            let inside = try renderedLuminances(bitmap, in: visible, viewSize: size)
            let outside = try renderedLuminances(bitmap, in: gutter, viewSize: size)
            // CJK strokes can cover over half a tight accessibility frame. Use
            // the darker quartile inside the button, so a black plate directly
            // behind its bright text is still caught by the gutter comparison.
            let backing = inside[inside.count / 4]
            let glyph = inside[Int(Double(inside.count - 1) * 0.98)]
            XCTAssertGreaterThanOrEqual((glyph + 0.05) / (backing + 0.05), 4.5, label)
            XCTAssertEqual(backing, outside[outside.count / 2], accuracy: 0.025, label)
        }
    }

    @MainActor
    private func advanceHero(in view: NSView, step: Int) async throws {
        func nextAction() -> NSAccessibilityCustomAction? {
            nodes(in: view).flatMap { ($0 as AnyObject).accessibilityCustomActions?() ?? [] }
                .first { $0.name == (step > 0 ? "下一部推荐" : "上一部推荐") }
        }
        try await waitUntil("The settled carousel must re-enable its AX actions") { nextAction() != nil }
        let next = try XCTUnwrap(nextAction())
        if let handler = next.handler {
            XCTAssertTrue(handler())
        } else {
            let target = try XCTUnwrap(next.target)
            let selector = try XCTUnwrap(next.selector)
            XCTAssertTrue(NSApplication.shared.sendAction(selector, to: target, from: next))
        }
    }

    @MainActor
    func testHomeSidebarDissolvesBetweenContrastingPosters() async throws {
        try await checkSidebarDissolve(.preloaded)
    }

    @MainActor
    func testHomeSidebarDissolvesWhenArtworkArrivesAfterSlide() async throws {
        try await checkSidebarDissolve(.delayed)
    }

    @MainActor
    func testHomeSidebarDissolvesFromRetainedDetailColour() async throws {
        try await checkSidebarDissolve(.retainedDetail)
    }

    @MainActor
    func testHomeSidebarDissolvesFromBrightDetail() async throws {
        try await checkSidebarDissolve(.brightDetail)
    }

    @MainActor
    func testHomeSidebarDissolvesFromMissingInitialPoster() async throws {
        try await checkSidebarDissolve(.missingInitial)
    }

    @MainActor
    func testHomeReversalReturnsToTheOriginalSidebarWithoutFinishingTheCancelledSlide() async throws {
        try await checkSidebarDissolve(.preloaded, reverse: true)
        try await checkSidebarDissolve(.missingInitial, reverse: true)
        try await checkSidebarDissolve(.brightDetail, reverse: true)
    }

    @MainActor
    func testHomeSidebarDissolvesBackToTheSameVisibleBannerWithoutAnotherSwipe() async throws {
        try await checkSidebarDissolve(.returnFromDetail)
        try await checkSidebarDissolve(.returnFromBrightDetail)
    }

    private enum SidebarDissolveCase {
        case preloaded, delayed, retainedDetail, brightDetail, missingInitial, returnFromDetail, returnFromBrightDetail
    }

    @MainActor
    private func checkSidebarDissolve(_ scenario: SidebarDissolveCase, reverse: Bool = false) async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }

        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        model.refresh()
        try await waitUntil("Select the two test colours in recommendation order") {
            model.catalogComplete && model.homeRecommendations.count >= 3
        }
        let ids = model.homeRecommendations.prefix(3).map(\.id)
        guard ids.count == 3 else { return }
        let returning = scenario == .returnFromDetail || scenario == .returnFromBrightDetail
        let brightDetail = scenario == .brightDetail || scenario == .returnFromBrightDetail
        let fromDetail = returning || scenario == .retainedDetail || scenario == .brightDetail
        let missingInitial = scenario == .missingInitial || (fromDetail && !returning)
        if !missingInitial {
            fixture.server.configureArtwork(try solidArtwork(.white), itemID: ids[0], delay: 0)
        }
        let nextColour: NSColor = fromDetail || missingInitial ? .white : .blue
        fixture.server.configureArtwork(try solidArtwork(nextColour), itemID: ids[1], delay: 0)
        let queue = DispatchQueue(label: "sidebar.next-artwork")
        var held = scenario == .delayed
        defer { if held { queue.resume() } }
        if held {
            queue.suspend()
            BrowseLayoutURLProtocol.handler = { request in
                var reply = fixture.server.reply(to: request)
                if request.url?.path.hasPrefix("/Items/" + ids[1] + "/Images/Backdrop") == true {
                    reply.deliveryQueue = queue
                }
                return reply
            }
        }

        var frames: [String: CGRect] = [:]
        var windowImage: String?
        let size = NSSize(width: 1220, height: 820)
        let host = makeHost(model: model, size: size,
                            artworkReport: { windowImage = $0?.itemID },
                            sidebarReport: { frames = $0 }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.setContentSize(size)
        host.window.orderFront(nil)
        XCTAssertEqual(host.window.contentRect(forFrameRect: host.window.frame).width, size.width, accuracy: 1)
        try await waitUntil("A is visible and B is either preloaded or held at the server") {
            if missingInitial {
                // An unconfigured backdrop returns 404. B is available but offscreen.
                return fixture.server.completedHeroArtworkIDs.isSuperset(of: ids.prefix(2))
                    && self.heroInput(in: view) != nil
            }
            return windowImage == ids[0] && model.windowPalette?.itemID == ids[0] &&
                (scenario == .delayed ? fixture.server.heroArtworkRequestsByItem[ids[1]] != nil
                                      : fixture.server.completedHeroArtworkIDs.contains(ids[1]))
        }
        try await settleNavigationChange(view)
        if missingInitial {
            XCTAssertNil(windowImage)
            XCTAssertNil(model.windowPalette, "A preloaded neighbour must leave the initial sidebar neutral")
        }
        if fromDetail {
            // A ready home poster must take over on return. Missing artwork
            // leaves the detail tint until the first swipe to a ready poster.
            let scope = try XCTUnwrap(HomeArtworkScope(model: model))
            let field = try XCTUnwrap(NSImage(data: solidArtwork(brightDetail ? .white : .black)))
            model.detail = model.homeRecommendations[2]
            try await waitUntil("The detail must hide the home artwork before the palette changes") {
                windowImage == nil && frames["detail-primary-play"] != nil
            }
            model.acceptWindowPalette(.init(scope: scope, accessRevision: model.windowArtworkRevision,
                                            itemID: ids[2], field: field))
            try await settleNavigationChange(view)
            if !returning {
                model.detail = nil
                try await settleNavigationChange(view)
                XCTAssertNil(windowImage)
            }
            XCTAssertEqual(model.windowPalette?.source, .detail)
        }
        // The blank outer inset is free of glyphs, selection fills and the divider.
        let edge = try XCTUnwrap(frames["sidebar-pane"])
        var patch = CGRect(x: edge.maxX - 7, y: edge.midY, width: 4, height: 4)
        var labelContrast: [Double] = []
        let betweenPosters = scenario == .preloaded || scenario == .delayed
        if brightDetail || betweenPosters {
            // Include the unselected row near the top and the adjacent empty inset in one draw.
            let row = try XCTUnwrap(frames["navigation-continuing"])
            let y = view.isFlipped ? row.midY : view.bounds.maxY - row.midY
            patch = CGRect(x: row.minX + 40, y: y - 9, width: edge.maxX - row.minX - 43, height: 18)
        }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: patch))
        func sample() throws -> CGFloat {
            view.cacheDisplay(in: patch, to: bitmap)
            let point = CGPoint(x: patch.width - 2, y: patch.height / 2)
            if brightDetail || betweenPosters {
                let label = CGRect(x: 0, y: 0, width: 44, height: 18)
                let levels = try renderedLuminances(bitmap, in: label, viewSize: patch.size)
                // Sample the same frame immediately to the right of the four
                // characters. Their antialiasing changes with the ink colour.
                let gutter = CGRect(x: 60, y: 0, width: 10, height: 18)
                let backing = try renderedLuminances(bitmap, in: gutter, viewSize: patch.size)
                let fill = backing[backing.count / 2] + 0.05
                let light = (levels[levels.count * 49 / 50] + 0.05) / fill
                let dark = fill / (levels[levels.count / 50] + 0.05)
                labelContrast.append(light > dark ? light : -dark)
            }
            return try renderedColor(bitmap, at: point, viewSize: patch.size).redComponent
        }
        // Include the palette handoff after the animation and allow for image delivery.
        let observationTime = SeatMotion.posterDuration + 0.3
        if reverse {
            let initial = try sample()
            let end: CGFloat = betweenPosters ? 0.58 : 1
            let span = abs(end - initial)
            XCTAssertGreaterThan(span, 0.35)
            try await advanceHero(in: view, step: 1)
            try await waitUntil("Reverse only once the new field is visibly arriving") {
                guard let color = try? sample() else { return false }
                return abs(color - initial) > span * 0.12
            }
            let slider = try XCTUnwrap(nodes(in: view).first {
                ($0 as AnyObject).accessibilityIdentifier?() == "home-featured-position"
            })
            XCTAssertTrue((slider as AnyObject).accessibilityPerformDecrement?() == true)
            let deadline = ProcessInfo.processInfo.systemUptime + observationTime
            var excursion: CGFloat = 0
            var committedCancelledPoster = false
            repeat {
                excursion = max(excursion, abs(try sample() - initial))
                committedCancelledPoster = committedCancelledPoster || windowImage == ids[1]
                try await Task.sleep(for: .milliseconds(10))
            } while ProcessInfo.processInfo.systemUptime < deadline
            XCTAssertFalse(committedCancelledPoster, "\(scenario)")
            XCTAssertLessThan(excursion, span * 0.92, "The cancelled field should never fully cover \(scenario)")
            XCTAssertEqual(try sample(), initial, accuracy: 0.035, "\(scenario)")
            XCTAssertEqual(windowImage, missingInitial ? nil : ids[0])
            XCTAssertEqual(model.windowPalette?.itemID, fromDetail ? ids[2] : windowImage)
            return
        }
        for step in (scenario == .preloaded ? [1, -1] : [1]) {
            let target = returning || step < 0 ? ids[0] : ids[1]
            let start = try sample()
            if returning {
                model.detail = nil
            } else {
                try await advanceHero(in: view, step: step)
                if !missingInitial {
                    try await waitUntil("The slide has begun") { windowImage == nil }
                }
            }
            if held {
                try await Task.sleep(for: .seconds(observationTime))
                XCTAssertEqual(try sample(), start, accuracy: 0.03, "Keep the last accepted colour until B loads")
                queue.resume()
                held = false
            }
            let now = { ProcessInfo.processInfo.systemUptime }
            let begin = now()
            var samples = [start]
            repeat {
                samples.append(try sample())
                try await Task.sleep(for: .milliseconds(10))
            } while now() - begin < observationTime
            XCTAssertEqual(windowImage, target)
            XCTAssertEqual(model.windowPalette?.itemID, target)
            XCTAssertEqual(model.windowPalette?.source, .recommendation)
            if betweenPosters {
                XCTAssertFalse(labelContrast.isEmpty)
                XCTAssertLessThanOrEqual(try XCTUnwrap(labelContrast.max()), -4.5,
                                         "Retain dark, readable glyphs during every captured frame")
            }
            if brightDetail {
                XCTAssertGreaterThan(try XCTUnwrap(labelContrast.first), 4.5, "Start with light text over the detail tint")
                XCTAssertLessThan(try XCTUnwrap(labelContrast.last), -4.5, "Finish with dark text over the white poster")
                // Allow a single sample at the crossover, not a sustained low-contrast interval.
                XCTAssertLessThanOrEqual(labelContrast.filter { abs($0) < 3.6 }.count, 1)
            }
            let end = try XCTUnwrap(samples.last)
            if betweenPosters {
                XCTAssertEqual(min(start, end), 0.58, accuracy: 0.035, "The blue poster should retain a cool tint")
                XCTAssertEqual(max(start, end), 1, accuracy: 0.035, "Do not gray out an already bright poster")
            }
            let minimumChange: CGFloat = betweenPosters ? 0.35 : 0.5
            guard (start - end) * CGFloat(nextColour == .white ? -1 : step) > minimumChange else {
                XCTFail("Expected a high-contrast sidebar transition, observed \(start) to \(end)")
                continue
            }
            let progress = samples.map { ($0 - start) / (end - start) }
            XCTAssertTrue(progress.contains { (0.2...0.8).contains($0) }, "The sidebar must show intermediate colours")
            let differences = zip(progress.dropFirst(), progress).map { $0 - $1 }
            XCTAssertGreaterThanOrEqual(differences.min() ?? 0, -0.05, "Do not flash the previous poster at handoff")
            XCTAssertLessThan(differences.max() ?? 0, 0.6, "A ready poster must not abruptly replace the previous field")
        }
        await model.shutdown()
    }

    @MainActor
    func testHomeShelfChangesOnlyWhenTheNextRecommendationHasArrived() async throws {
        try await checkHomeShelfTransitions(includingMissingArt: true)
    }

    @MainActor
    func testHomeShelfWashTracksBothDirectionsWithoutASecondFade() async throws {
        try await checkHomeShelfTransitions(includingMissingArt: false)
    }

    @MainActor
    func testHomeReversalKeepsTheMovingSeamOnScreenUntilTheOriginalPosterReturns() async throws {
        try await checkHomeShelfTransitions(includingMissingArt: false, reverse: true)
    }

    @MainActor
    private func checkHomeShelfTransitions(includingMissingArt: Bool, reverse: Bool = false) async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }

        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let items = ["a", "b", "c"].map { detailArtworkMovie(id: $0, hasBackdrop: true, hasPoster: false) }
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items" {
                return .init(body: ["Items": items, "TotalRecordCount": items.count])
            }
            return fixture.server.reply(to: request)
        }
        model.refresh()
        try await waitUntil("Select all three recommendations before loading their images") {
            model.homeRecommendations.count == 3 && model.catalogComplete
        }
        // The model shuffles recommendations. Assign colours in display order.
        // Blue and dark red use the same foreground, white uses the opposite.
        let ids = model.homeRecommendations.map(\.id)
        guard ids.count == 3 else { return }
        fixture.server.configureArtwork(try solidArtwork(.white), itemID: ids[0], delay: 0)
        fixture.server.configureArtwork(try solidArtwork(.blue), itemID: ids[1], delay: 0)
        if !includingMissingArt {
            let darkRed = NSColor(srgbRed: 0.58, green: 0, blue: 0, alpha: 1)
            fixture.server.configureArtwork(try solidArtwork(darkRed), itemID: ids[2], delay: 0)
        }
        var regions: [ShelfRefreshRegion] = []
        var windowImage: String?
        var positionFrame: CGRect?
        let size = NSSize(width: 930, height: 650)
        let host = makeHost(model: model, size: size, artworkReport: { windowImage = $0?.itemID },
                            sidebarReport: { positionFrame = $0["home-featured-position"] },
                            shelfReport: { regions = $0 }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        try await waitUntil("The current and adjacent artwork requests should have finished") {
            fixture.server.completedHeroArtworkIDs == Set(ids) && windowImage == ids[0]
        }
        try await settleNavigationChange(view)
        let hero = try XCTUnwrap(heroInput(in: view))
        let frame = hero.convert(hero.bounds, to: view)
        func headingFrame() throws -> CGRect {
            let backdrop = try XCTUnwrap(regions.first { $0.isBackdrop }).frame
            return try XCTUnwrap(regions.filter { !$0.isBackdrop && $0.frame.minY > backdrop.maxY }
                .min(by: { $0.frame.minY < $1.frame.minY })).frame
                .offsetBy(dx: frame.minX - backdrop.minX, dy: frame.minY - backdrop.minY)
        }
        let heading = try headingFrame()
        func shelf() throws -> NSColor {
            try sampleBackgroundColor(view, x: frame.midX, yFraction: heading.midY / size.height)
        }
        XCTAssertGreaterThan(try shelf().redComponent, 0.68)
        if reverse {
            // Measure the blue poster's coverage along a label-free strip of
            // the real mounted carousel. A queued reversal reaches 100% first.
            let strip = CGRect(x: frame.minX, y: frame.minY + frame.height * 0.26, width: frame.width, height: 4)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: strip))
            func coverage() -> Int {
                view.cacheDisplay(in: strip, to: bitmap)
                return (0..<100).filter { column in
                    let x = (2 * column + 1) * bitmap.pixelsWide / 200
                    guard let pixel = bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
                    else { return false }
                    return pixel.blueComponent > pixel.redComponent + 0.25
                }.count
            }
            XCTAssertLessThan(coverage(), 5)
            try await advanceHero(in: view, step: 1)
            try await waitUntil("The blue poster must enter before reversing") { coverage() >= 25 }
            let slider = try XCTUnwrap(nodes(in: view).first {
                ($0 as AnyObject).accessibilityIdentifier?() == "home-featured-position"
            })
            XCTAssertTrue((slider as AnyObject).accessibilityPerformDecrement?() == true)
            var samples: [Int] = []
            var exposedCancelledPoster = false
            try await waitUntil("The original artwork must settle again") {
                samples.append(coverage())
                exposedCancelledPoster = exposedCancelledPoster || windowImage == ids[1]
                return windowImage == ids[0]
            }
            let peak = try XCTUnwrap(samples.max())
            let reversal = try XCTUnwrap(samples.lastIndex(of: peak))
            XCTAssertFalse(exposedCancelledPoster)
            XCTAssertLessThan(peak, 95)
            XCTAssertTrue(samples.dropFirst(reversal + 1).contains { $0 >= 5 && $0 < peak - 5 },
                          "The seam must move back without a cut")
            XCTAssertLessThan(coverage(), 5)
            XCTAssertEqual(try headingFrame(), heading)
            XCTAssertGreaterThan(try shelf().redComponent, 0.68)
            return
        }
        // White → blue → missing, or white → red → blue → red → white.
        var index = 0
        for step in includingMissingArt ? [1, 1] : [-1, -1, 1, 1] {
            index = (index + step + ids.count) % ids.count
            let before = try shelf()
            try await advanceHero(in: view, step: step)
            // The window image preference turns nil as soon as the slide starts.
            // No fixed sleep or release-build animation duration is required.
            try await waitUntil("The old banner must relinquish the window during travel") { windowImage == nil }
            // Render only a narrow strip so a Retina window can sample several
            // frames while both works are visible. Both sides of the seam must
            // come from one frame, even if the machine is under load.
            let strip = CGRect(x: frame.minX, y: frame.maxY - 30, width: frame.width, height: 66)
            // Both outer samples are clear of the centered markers.
            let probeY = frame.maxY - 18
            let indicator = try XCTUnwrap(positionFrame)
            XCTAssertGreaterThan(indicator.minX, frame.minX + frame.width / 10)
            XCTAssertLessThan(indicator.maxX, frame.maxX - frame.width / 10)
            var splitFrame: NSBitmapImageRep?
            try await waitUntil("Both works must be visible together at \(index)") {
                if splitFrame != nil { return true }
                guard windowImage == nil, let bitmap = view.bitmapImageRepForCachingDisplay(in: strip) else { return false }
                view.cacheDisplay(in: strip, to: bitmap)
                // Locate the split slightly inside the two edge samples, away
                // from a partially blended pixel on the moving vertical edge.
                let inset = bitmap.pixelsWide / 10
                let y = Int((probeY - strip.minY) * CGFloat(bitmap.pixelsHigh) / strip.height)
                guard let left = bitmap.colorAt(x: inset, y: y)?.usingColorSpace(.sRGB),
                      let right = bitmap.colorAt(x: bitmap.pixelsWide - inset, y: y)?.usingColorSpace(.sRGB),
                      abs(left.redComponent - right.redComponent) > 0.4 || abs(left.blueComponent - right.blueComponent) > 0.4
                else { return false }
                splitFrame = bitmap
                return true
            }
            let bitmap = try XCTUnwrap(splitFrame)
            XCTAssertEqual(try headingFrame(), heading, "Slide the wash without moving the continuing row")
            try assertContinuousHomeWash(bitmap, size: strip.size, direction: step, before: before)
            if includingMissingArt && index == 2 {
                try await waitUntil("Settling on 404 clears the shelf") {
                    guard let color = try? shelf() else { return false }
                    return windowImage == nil && max(color.redComponent, color.blueComponent) < 0.22
                }
            } else {
                try await waitUntil("Publish the new window image when settled") { windowImage == ids[index] }
                let arrival = try shelf()
                switch index {
                case 0: XCTAssertGreaterThan(min(arrival.redComponent, arrival.blueComponent), 0.68)
                case 1: XCTAssertGreaterThan(arrival.blueComponent, arrival.redComponent + 0.15)
                default: XCTAssertGreaterThan(arrival.redComponent, arrival.blueComponent + 0.15)
                }
                try await settleNavigationChange(view)
                assertSameColor(try shelf(), arrival, "The shelf cannot start a second fade after the slide")
            }
        }
    }

    private func assertContinuousHomeWash(_ bitmap: NSBitmapImageRep, size: CGSize, direction: Int,
                                          before: NSColor) throws {
        let pixels = try sRGBPixels(bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / size.height
        let columns = [16, Int(size.width) - 16]
        func pixel(_ x: Int, _ y: Int) -> Int {
            let row = Int(CGFloat(30 + y) * scale)
            return (row * bitmap.pixelsWide + Int(CGFloat(x) * scale)) * 4
        }
        let left = pixel(columns[0], 34), right = pixel(columns[1], 34)
        for channel in 0..<3 {
            XCTAssertEqual(Int(pixels[left + channel]), Int(pixels[right + channel]), accuracy: 2,
                           "The two solid posters must blend into one shelf by the heading")
        }
        // Follow both outer margins from the bottom of the copy to the shelf
        // heading. No label, scroll bar or card intersects either column.
        for x in columns {
            let start = try renderedColor(bitmap, at: CGPoint(x: x, y: 2), viewSize: size)
            if (x == columns[0]) == (direction > 0) {
                assertSameColor(start, before, "The outgoing side retains its own wash")
            }
            var strongestChange = 0
            for channel in 0..<3 {
                let samples = (-28...34).map { Int(pixels[pixel(x, $0) + channel]) }
                // A full 255-level change across the gap must be spread over
                // both sides of the edge, never squeezed into a narrow band.
                let jumps = zip(samples, samples.dropFirst()).map { abs($0 - $1) }
                XCTAssertLessThanOrEqual(jumps.max() ?? 0, 10, "Abrupt 1 pt change at x=\(x), channel \(channel)")
                let span = abs(samples[0] - samples[62])
                strongestChange = max(strongestChange, span)
                if span > 64 {
                    XCTAssertGreaterThan(abs(samples[28] - samples[0]), span / 4, "Blend above the edge")
                    XCTAssertGreaterThan(abs(samples[28] - samples[62]), span / 4, "Blend below the edge")
                }
            }
            XCTAssertGreaterThan(strongestChange, 4, "The shelf must already be between the two poster colours")
        }
    }

    @MainActor
    func testHomeArtworkExtendsIntoContinuingWithAdaptiveContrast() async throws {
        for light in [true, false] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            fixture.server.configureResume(count: 4, delay: 0)
            fixture.server.configureArtwork(try solidArtwork(light ? .white : .black))
            var regions: [ShelfRefreshRegion] = []
            var artwork: HomeArtworkSnapshot?
            var frames: [String: CGRect] = [:]
            let size = NSSize(width: 930, height: 740)
            let host = makeHost(model: fixture.model, size: size, artworkReport: { artwork = $0 },
                                sidebarReport: { frames = $0 }, shelfReport: { regions = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            fixture.model.refresh()
            try await waitUntil("Load the hero and continuing row") { artwork != nil && fixture.model.homeContentReady }
            try await settle(view)
            try savePreviewIfRequested(view, name: light ? "home-light" : "home-dark")
            let hero = try XCTUnwrap(heroInput(in: view))
            let frame = hero.convert(hero.bounds, to: view)
            let backdrop = try XCTUnwrap(regions.first { $0.isBackdrop }).frame
            let heading = try XCTUnwrap(regions.filter { !$0.isBackdrop && $0.frame.minY > backdrop.maxY }
                .min(by: { $0.frame.minY < $1.frame.minY })).frame
                .offsetBy(dx: frame.minX - backdrop.minX, dy: frame.minY - backdrop.minY)
            XCTAssertGreaterThan(heading.width, 60)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let dots = try XCTUnwrap(frames["home-featured-position"])
            let active = NSRect(x: dots.minX, y: dots.minY, width: dots.width / 10, height: dots.height)
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: active, viewSize: size, darkGlyphs: light), 3,
                                        "The selected marker remains legible against either artwork tone")
            let sampleY = dots.minY + 6
            assertSameColor(try renderedColor(bitmap, at: CGPoint(x: dots.midX, y: sampleY), viewSize: size),
                            try renderedColor(bitmap, at: CGPoint(x: dots.maxX + 6, y: sampleY), viewSize: size),
                            "The artwork must show between markers without a dark backing")
            let fill = try renderedColor(bitmap, at: CGPoint(x: frame.midX, y: heading.midY), viewSize: size)
            if light {
                XCTAssertGreaterThan(min(fill.redComponent, fill.greenComponent, fill.blueComponent), 0.68,
                                     "White artwork must leave a light shelf, including outside the heading")
            } else {
                XCTAssertLessThan(max(fill.redComponent, fill.greenComponent, fill.blueComponent), 0.4)
            }
            // The semibold Chinese glyphs cover over half of the tight 72×21
            // frame. Include the blank rows immediately above and below so the
            // median samples the shelf, not the antialiased strokes.
            let headingAndFill = heading.insetBy(dx: 0, dy: -4)
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: headingAndFill, viewSize: size, darkGlyphs: light), 4.5)
            // On a compact sidebar the native folder replaces the text and arrow.
            let picker = try XCTUnwrap(frames["toolbar-library"])
            let folder = CGRect(x: picker.midX - 10, y: picker.midY - 9, width: 20, height: 18)
            XCTAssertEqual(picker.width, 42, accuracy: 0.5, "Use the compact folder in a 192 pt sidebar")
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: folder, viewSize: size, darkGlyphs: true), 4.5,
                                        "The compact library button must stay readable on the light sidebar")
            // Scroll the entire play cue into view before sampling its contrast.
            let scroll = try XCTUnwrap(hero.enclosingScrollView)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 100))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(view)
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let resume = try XCTUnwrap(regions.first { $0.cornerRadius == 10 && abs($0.frame.width - 254) < 1 })
            XCTAssertEqual(resume.visibleFrame.height, resume.frame.height, accuracy: 1)
            let center = NSRect(x: resume.frame.midX + frame.minX - backdrop.minX - 18,
                                y: resume.frame.midY + frame.minY - backdrop.minY - 18, width: 36, height: 36)
            let samples = try renderedLuminances(bitmap, in: center, viewSize: size)
            XCTAssertGreaterThan(samples[samples.count * 99 / 100] - samples[samples.count / 100], 0.15,
                                 "The home resume action must remain visible without hover on either tone")
        }
    }

    @MainActor
    func testLateTitleArtworkEasesTheSharedFieldWithoutFadingAnotherFilm() async throws {
        let size = CGSize(width: 280, height: 200)
        func appearance(_ color: NSColor) -> DetailArtworkAppearance {
            let image = NSImage(size: NSSize(width: 48, height: 24), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
            return .heroField(from: image)
        }
        func wash(_ appearance: DetailArtworkAppearance, reduced: Bool = false) -> some View {
            HomeArtworkWash(appearance: appearance, heroSize: CGSize(width: size.width, height: 140), canvasHeight: 140)
                .environment(\._accessibilityReduceMotion, reduced)
        }
        let bright = appearance(.white)
        let adjusted = bright.reading(ink: .init(isLight: true, fieldLimit: 0.05))
        let host = NSHostingController(rootView: wash(bright))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        let view = host.view
        view.frame.size = size
        window.orderFront(nil)
        try await settle(view)
        func channel(x: CGFloat = 18) throws -> CGFloat {
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try renderedColor(bitmap, at: CGPoint(x: x, y: 155), viewSize: size).redComponent
        }
        XCTAssertGreaterThan(try channel(), 0.95)
        host.rootView = wash(adjusted)
        var samples = [CGFloat]()
        let deadline = ContinuousClock.now + .milliseconds(350)
        repeat {
            try await Task.sleep(for: .milliseconds(14))
            samples.append(try channel())
        } while ContinuousClock.now < deadline
        XCTAssertTrue(samples.contains { (0.35...0.90).contains($0) }, "Expected an intermediate frame, got \(samples)")
        XCTAssertLessThan(try channel(), 0.30)
        XCTAssertGreaterThan(try channel(x: size.width - 5), 0.32,
                             "The unrelated right edge should only be graded for body text")
        host.rootView = wash(appearance(.white))
        try await settle(view)
        XCTAssertGreaterThan(try channel(), 0.95, "Unrelated art must not inherit an old field")
        host.rootView = wash(bright, reduced: true)
        try await settle(view)
        host.rootView = wash(adjusted, reduced: true)
        try await settle(view)
        XCTAssertLessThan(try channel(), 0.30, "Reduce Motion should apply the new treatment immediately")
    }

    @MainActor
    func testHomeResumeImagesKeepTheirWidthWhenTheShelfRoundsDownToWholePoints() async throws {
        // On a 1x screen the rail can be proposed 211 rather than 211.875
        // points. Only bottom padding can absorb that fraction, not the image.
        let model = try makeFixture()
        var regions: [ShelfRefreshRegion] = []
        let size = CGSize(width: 740, height: 422)
        let root = VStack(spacing: 0) {
            ShelfRefreshSkeleton(.continuingRail).frame(height: 211)
            MediaShelf(items: Array(model.items.prefix(3)), cardWidth: HomeHeroCarousel.continuingCardWidth,
                       continuing: true) { item in
                ContinueCard(model: model, item: item, kind: "home-continue")
            }.frame(height: 211)
        }
        .shelfRefreshViewport(size)
        .onPreferenceChange(ShelfRefreshRegionsKey.self) { regions = $0 }
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        host.view.frame = CGRect(origin: .zero, size: size)
        try await settle(host.view)
        let images = regions.filter { $0.frame.height > 100 && $0.frame.minX < 100 }
        XCTAssertEqual(images.count, 2, "\(regions.map(\.frame))")
        for image in images {
            XCTAssertEqual(image.frame.width, 254, accuracy: 0.5)
            XCTAssertEqual(image.frame.height, 254 * 9.0 / 16, accuracy: 0.5)
        }
        await model.shutdown()
    }

    @MainActor
    func testHomeViewportRevealsHalfAResumeImageAcrossWindowAndSidebarChanges() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let fixture = makeAPIFixture(longMovieCopy: true)
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureResume(count: 6, delay: 0)
        fixture.server.configureArtwork(try twoToneDetailArtwork(portrait: false))
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        preferences.sidebarWidth = 232
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        var regions: [ShelfRefreshRegion] = []
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1607, height: 978),
                            windowStyle: [.titled, .closable, .resizable, .fullSizeContentView],
                            sidebarReport: { frames = $0 }, shelfReport: { regions = $0 },
                            accessibility: (false, false))
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        model.refresh()
        try await waitUntil("Load both the recommendation and the first shelf") {
            model.homeContentReady && model.displayedContinuing.count == 6 && frames["home-featured-position"] != nil
        }
        let scroll = try XCTUnwrap(homeScroll(in: view))
        func firstImage() throws -> ShelfRefreshRegion {
            try XCTUnwrap(regions.first { $0.cornerRadius == 10 && abs($0.frame.width - 254) < 1 })
        }
        var copyOffsets: [String: CGFloat] = [:]
        // Default, the former text jump, one same-size sidebar toggle with
        // a displaced viewport, then the tall image seam and scroll return.
        for (width, height, collapsed) in [(1607.0, 978.0, false),
                                           (1100, 690, false), (1100, 710, false), (930, 650, true), (930, 650, false),
                                           (1040, 1250, false)] {
            preferences.sidebarCollapsed = collapsed
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            host.window.setContentSize(NSSize(width: width, height: height))
            try await settleNavigationChange(view)
            let context = "\(width)×\(height) collapsed=\(collapsed)"
            let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: view)
            // AppKit may constrain a requested window to the current display.
            XCTAssertEqual(viewport.height, view.bounds.height, accuracy: 1, context)
            XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1, context)
            XCTAssertEqual(try XCTUnwrap(frames["sidebar-pane"]).width == 0, collapsed, context)
            let image = try firstImage()
            XCTAssertEqual(image.frame.height, 254 * 9.0 / 16, accuracy: 1, context)
            XCTAssertEqual(image.visibleFrame.minY, image.frame.minY, accuracy: 1, context)
            XCTAssertEqual(image.visibleFrame.height, image.frame.height / 2, accuracy: 1.5, context)
            let elements = nodes(in: view)
            let heading = try XCTUnwrap(elements.first { name($0) == "继续观看" && ($0 as AnyObject).accessibilityRole?() != .button })
            let link = try XCTUnwrap(elements.first { name($0) == "查看全部续看" })
            let controls = try [heading, link].map { node in
                let rect = try XCTUnwrap((node as AnyObject).accessibilityFrame?())
                return view.convert(host.window.convertFromScreen(rect), from: nil)
            }
            for control in controls {
                XCTAssertTrue(viewport.contains(control) && !control.isEmpty, "\(context) \(control)")
                XCTAssertLessThan(control.maxY, viewport.minY + image.frame.minY)
            }
            XCTAssertEqual(controls[0].midY, controls[1].midY, accuracy: 2)
            if width == 1100 {
                XCTAssertEqual(viewport.height, height, accuracy: 1, context)
                for key in ["home-hero-title", "home-hero-metadata", "home-featured-position"] {
                    let offset = viewport.height - (try XCTUnwrap(frames[key])).maxY
                    if let original = copyOffsets[key] { XCTAssertEqual(offset, original, accuracy: 1, key) }
                    copyOffsets[key] = offset
                }
            }
            if height == 650 && !collapsed {
                model.errorMessage = "合成服务器暂时无法访问。"
                try await waitUntil("The notice must reduce the home viewport") {
                    view.layoutSubtreeIfNeeded()
                    return scroll.contentView.bounds.height < viewport.height
                }
                try await settle(view)
                XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1)
                XCTAssertLessThan(scroll.contentView.bounds.height, viewport.height)
                XCTAssertEqual(try firstImage().visibleFrame.height, image.visibleFrame.height, accuracy: 1)
                model.errorMessage = nil
                try await settle(view)
            }
        }
        // A tall window extends the colour field below the source photo.
        // Keep the navigation arrows on the picture, not halfway down the field.
        let picture = try XCTUnwrap(frames["home-hero-image"])
        let sharpHeight = picture.width * 9 / 16
        for key in ["home-featured-previous", "home-featured-next"] {
            XCTAssertEqual(try XCTUnwrap(frames[key]).midY, picture.minY + sharpHeight / 2, accuracy: 1)
        }
        let hero = try XCTUnwrap(heroInput(in: view))
        let pane = hero.convert(hero.bounds, to: view)
        let edge = pane.minY + sharpHeight
        let upper = try detailEdgeColors(view, pane: pane, y: edge - 2)
        let lower = try detailEdgeColors(view, pane: pane, y: edge + 2)
        assertDetailHasBothHues(lower)
        assertSameColor(upper.0, lower.0, "The left edge must blend into the colour field")
        assertSameColor(upper.1, lower.1, "The right edge must blend into the colour field")
        for offset in [CGFloat(170), 0] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(view)
            let image = try firstImage()
            XCTAssertEqual(image.visibleFrame.height, image.frame.height * (offset == 0 ? 0.5 : 1), accuracy: 1.5)
        }
        await model.shutdown()
    }

    @MainActor
    func testHomeBlurRetainsSpatialColorAcrossTheHeroSeam() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureResume(count: 6, delay: 0)
        fixture.server.configureArtwork(try twoToneDetailArtwork(portrait: false))
        var artwork: HomeArtworkSnapshot?
        var bounds = CGRect.zero
        var sources: [String: CGRect] = [:]
        let size = NSSize(width: 1607, height: 978)
        let host = makeHost(model: fixture.model, size: size, artworkReport: { artwork = $0 },
                            layoutReport: { bounds = $0 }, sourceReport: { sources = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        fixture.model.refresh()
        try await waitUntil("Load two-colour hero") { artwork != nil && fixture.model.homeContentReady }
        try await settle(view)
        try savePreviewIfRequested(view, name: "home-two-tone")
        let hero = try XCTUnwrap(heroInput(in: view))
        let frame = hero.convert(hero.bounds, to: view)
        XCTAssertLessThanOrEqual(frame.maxY + HomeHeroCarousel.shelfGap + HomeHeroCarousel.shelfHeadingHeight, size.height)
        XCTAssertEqual(frame.maxX, size.width, accuracy: 1, "The height cap must not introduce side gutters")
        let first = try XCTUnwrap(fixture.model.displayedContinuing.first)
        let caption = try XCTUnwrap(sources[DetailSourceKey(kind: "home-continue", itemID: first.id).id])
        XCTAssertEqual(caption.minY - bounds.maxY, caption.width * 9 / 32, accuracy: 1.5,
                       "Only the upper half of the image should be visible at the top")
        XCTAssertGreaterThan(caption.height, 55, "The title, progress and detail affordance should all fit")
        XCTAssertEqual(caption.height, HomeHeroCarousel.continuingCaptionHeight, accuracy: 1)
        XCTAssertGreaterThan(caption.maxY, bounds.maxY, "Do not compress the picture to fit a full resume card")
        let before = try detailEdgeColors(view, pane: frame, y: frame.maxY - 3)
        let after = try detailEdgeColors(view, pane: frame, y: frame.maxY + 3)
        for pair in [before, after, try detailEdgeColors(view, pane: frame, y: frame.maxY + 94)] {
            assertDetailHasBothHues(pair)
        }
        for (upper, lower) in [(before.0, after.0), (before.1, after.1)] {
            XCTAssertEqual(upper.redComponent, lower.redComponent, accuracy: 0.06)
            XCTAssertEqual(upper.greenComponent, lower.greenComponent, accuracy: 0.06)
            XCTAssertEqual(upper.blueComponent, lower.blueComponent, accuracy: 0.06)
        }
        let scroll = try XCTUnwrap(hero.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: caption.maxY - bounds.maxY + 32))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(view)
        XCTAssertTrue(bounds.contains(try XCTUnwrap(sources[DetailSourceKey(kind: "home-continue", itemID: first.id).id])))
    }

    @MainActor
    func testBrightHeroLongCopyRemainsLegibleAtCompactWidths() async throws {
        try await checkHeroLongCopy(widths: [666, 930, 1000], image: solidArtwork(.white),
                                    darkGlyphs: true, previewName: "bright-long-copy")
    }

    @MainActor
    func testHomeLongCopyStaysReadableOverOppositeTonePatches() async throws {
        // Place the opposite tone behind the end of the two-line synopsis. It
        // covers less than 12% of the artwork, leaving the overall theme intact.
        for light in [true, false] {
            let image = try solidArtwork(light ? .white : .black, oppositePatch: light ? .black : .white)
            try await checkHeroLongCopy(widths: [930], image: image, darkGlyphs: light,
                                        previewName: light ? "dark-patch" : "light-patch")
        }
    }

    @MainActor
    func testHomeArtworkUsesNeutralShelvesWhenTransparencyIsRestricted() async throws {
        for policy in [(true, false), (false, true)] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            fixture.server.configureArtwork(try solidArtwork(.white))
            let size = NSSize(width: 930, height: 740)
            let host = makeHost(model: fixture.model, size: size, accessibility: policy)
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            fixture.model.refresh()
            try await waitUntil("Load the actual foreground with opaque shelf settings") {
                guard let item = fixture.model.homeRecommendations.first else { return false }
                return fixture.server.completedHeroArtworkIDs.contains(item.id) && fixture.model.homeContentReady
            }
            try await settle(view)
            let hero = try XCTUnwrap(heroInput(in: view))
            let frame = hero.convert(hero.bounds, to: view)
            let shelf = try sampleBackgroundColor(view, x: frame.midX, yFraction: (frame.maxY + 32) / size.height)
            XCTAssertLessThan(max(shelf.redComponent, shelf.greenComponent, shelf.blueComponent), 0.25)
            XCTAssertNil(fixture.model.windowPalette)
        }
    }

    @MainActor
    private func checkHeroLongCopy(widths: [CGFloat], image: Data, darkGlyphs: Bool, previewName: String) async throws {
        _ = NSApplication.shared
        for width in widths {
            let fixture = makeAPIFixture(longMovieCopy: true)
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            fixture.server.configureArtwork(image)
            fixture.model.refresh()
            try await waitUntil("Long-copy fixture must have recommendations") { fixture.model.catalogComplete && !fixture.model.loading }
            var artwork: HomeArtworkSnapshot?
            let size = NSSize(width: width, height: 700)
            var measured = [ShelfRefreshRegion]()
            let root: AnyView
            if width == 666 {
                root = AnyView(ScrollView {
                    HomeHeroCarousel(model: fixture.model, items: fixture.model.homeRecommendations,
                                     libraryName: "合成电影库", isVisible: true)
                        .frame(height: HomeHeroCarousel.height(for: size))
                }.coordinateSpace(name: "home-scroll-viewport")
                    .shelfRefreshViewport(size).preferredColorScheme(.dark)
                    .onPreferenceChange(HomeArtworkPreferenceKey.self) { artwork = $0 })
            } else {
                root = AnyView(SeatRootView(model: fixture.model).preferredColorScheme(.dark)
                    .onPreferenceChange(HomeArtworkPreferenceKey.self) { artwork = $0 })
            }
            let controller = NSHostingController(rootView: root.onPreferenceChange(ShelfRefreshRegionsKey.self) { measured = $0 })
            controller.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            controller.view.frame = NSRect(origin: .zero, size: size)
            defer { window.contentViewController = nil; window.close() }
            try await waitUntil("Artwork must be loaded before measuring copy contrast") { artwork != nil }
            try await settle(controller.view)
            try savePreviewIfRequested(controller.view, name: "\(previewName)-\(Int(width))")
            let bitmap = try XCTUnwrap(controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds))
            controller.view.cacheDisplay(in: controller.view.bounds, to: bitmap)
            let hero = try XCTUnwrap(heroInput(in: controller.view))
            let frame = hero.convert(hero.bounds, to: controller.view)
            let isSmallType = frame.width < 760
            let textX = frame.minX + (isSmallType ? 24 : 40)
            let backdrop = try XCTUnwrap(measured.first(where: { $0.isBackdrop })).frame
            // Use the actual title and synopsis frames. This keeps the contrast
            // check tied to glyphs when the text wraps or the poster footer changes.
            let copyFrames = measured.filter { !$0.isBackdrop && backdrop.contains($0.frame) && $0.frame.width > 200 }
                .map { $0.frame.offsetBy(dx: frame.minX - backdrop.minX, dy: frame.minY - backdrop.minY) }
                .sorted { $0.minY < $1.minY }
            XCTAssertEqual(copyFrames.count, 2)
            let title = try XCTUnwrap(copyFrames.first)
            let overview = try XCTUnwrap(copyFrames.last)
            let regions: [(String, NSRect, Double)] = [
                ("metadata", NSRect(x: textX, y: title.maxY + 9, width: 120, height: 18), 4.5),
                ("title first line", NSRect(x: textX, y: title.minY + 2, width: 220, height: isSmallType ? 42 : 60), 3),
                ("synopsis right edge", NSRect(x: overview.maxX - 112, y: overview.minY, width: 100, height: 18), 4.5)
            ]
            for (name, region, minimum) in regions {
                XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: region, viewSize: size, darkGlyphs: darkGlyphs), minimum,
                                            "\(name) must remain legible on \(previewName) at width \(width)")
            }
            assertVerticalScrollDocumentsFit(controller.view, route: previewName)
            XCTAssertEqual(fixture.server.unexpectedPaths, [])
        }
    }

    @MainActor
    func testPreloadedAndOutgoingArtworkCannotOverrideCurrentTintOrRefetchWhenActivated() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let movies = MediaLibrary(id: "movies", name: "电影")
        fixture.model.libraries = [movies, MediaLibrary(id: "other", name: "其他")]
        fixture.model.selectedLibraryID = movies.id
        let items = try ["current", "neighbor"].map { id in
            try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: [
                "Id": id, "Name": id, "Type": "Movie", "BackdropImageTags": ["synthetic-\(id)"]
            ]))
        }
        fixture.server.configureArtwork(try solidArtwork(.red), itemID: "current", delay: 0.02)
        fixture.server.configureArtwork(try solidArtwork(.blue), itemID: "neighbor", delay: 0.15)
        let selection = BrowseArtworkSelection(currentID: "current")
        var artwork: HomeArtworkSnapshot?
        var reportIDs: [String] = []
        let root = BrowseArtworkPreloadFixture(model: fixture.model, items: items, selection: selection)
            .onPreferenceChange(HomeArtworkPreferenceKey.self) { value in
                artwork = value
                if let id = value?.itemID { reportIDs.append(id) }
            }
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer { window.contentViewController = nil; window.close() }
        try await waitUntil("The current slide should report before the delayed neighbor") { artwork?.itemID == "current" }
        try await waitUntil("The non-current neighbor should finish preloading") {
            fixture.server.completedHeroArtworkIDs.contains("neighbor")
        }
        try await settle(controller.view)
        XCTAssertEqual(artwork?.itemID, "current", "A late neighbor must not replace the current ambient artwork")
        XCTAssertEqual(Set(reportIDs), ["current"])
        let initialRequests = fixture.server.heroArtworkRequestsByItem
        XCTAssertEqual(initialRequests, ["current": 1, "neighbor": 1])

        let previousAccess = fixture.model.windowArtworkRevision
        fixture.model.libraries = [movies]
        XCTAssertNotEqual(fixture.model.windowArtworkRevision, previousAccess)
        selection.currentID = "neighbor"
        try await waitUntil("The mounted neighbor should contribute its already loaded artwork") { artwork?.itemID == "neighbor" }
        try await settle(controller.view)
        XCTAssertEqual(artwork?.accessRevision, fixture.model.windowArtworkRevision,
                       "Removing an unrelated library must not strand an authorized preloaded color")
        XCTAssertEqual(fixture.server.heroArtworkRequestsByItem, initialRequests,
                       "Changing only contribution must not clear the image or change its request key")
        XCTAssertTrue(try snapshotColor(XCTUnwrap(artwork)).blueComponent > 0.9)

        selection.currentID = "current"
        try await waitUntil("An outgoing mounted slide can become current again without reloading") { artwork?.itemID == "current" }
        try await settle(controller.view)
        XCTAssertEqual(fixture.server.heroArtworkRequestsByItem, initialRequests)
        XCTAssertTrue(try snapshotColor(XCTUnwrap(artwork)).redComponent > 0.9)
        fixture.model.libraries = []
        try await waitUntil("Revoking this library also withdraws its current artwork report") { artwork == nil }
        XCTAssertEqual(fixture.server.heroArtworkRequestsByItem, initialRequests)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    private func playbackMenu(in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton, popup.pullsDown && popup.toolTip == "更多播放操作" { return popup }
        return view.subviews.lazy.compactMap { self.playbackMenu(in: $0) }.first
    }

    @MainActor
    private func sourcePicker(in view: NSView) -> NSPopUpButton? {
        if let picker = view as? NSPopUpButton, picker.accessibilityIdentifier() == "toolbar-source" { return picker }
        return view.subviews.lazy.compactMap { self.sourcePicker(in: $0) }.first
    }

    @MainActor
    func testServerSelectorKeepsArtworkAppearanceWithIncreasedContrast() async throws {
        _ = NSApplication.shared
        let model = try makeFixture()
        for scheme in [ColorScheme.light, .dark] {
            // Inject the read-only system contrast preference into this isolated test host.
            let root = ToolbarSourcePicker(model: model, maxWidth: 180)
                .environment(\.colorScheme, scheme)
                .environment(\._colorSchemeContrast, .increased)
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: 200, height: 48)
            try await settle(host)
            let picker = try XCTUnwrap(sourcePicker(in: host))
            XCTAssertEqual(picker.appearance?.bestMatch(from: [.aqua, .darkAqua]),
                           scheme == .light ? .aqua : .darkAqua)
        }
    }

    @MainActor
    func testLightDetailToolbarUsesReadableNativeControlsAcrossTheWindow() async throws {
        let fixture = makeAPIFixture()
        let model = fixture.model
        scheduleToolbarShutdown(model, session: fixture.session)
        model.selectedLibraryID = "movies"
        var preferences = model.applicationPreferences
        preferences.sidebarCollapsed = true
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        var row = detailArtworkMovie(id: "toolbar-light", hasBackdrop: true, hasPoster: false)
        row["UserData"] = ["PlaybackPositionTicks": 1_200_000_000, "Played": false]
        let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        let activeServer = try XCTUnwrap(model.connection)
        var otherServer = activeServer
        otherServer.id = UUID()
        otherServer.name = "另一个 NAS"
        model.saved.connections.insert(otherServer, at: 0)
        fixture.server.configureArtwork(try solidArtwork(.white), itemID: item.id, delay: 0)
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items/" + item.id { return .init(body: row) }
            return fixture.server.reply(to: request)
        }
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1120, height: 690), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.navigate(to: "recent")
        model.showDetail(item)
        try await waitUntil("Load the bright art behind the actual title row") {
            !model.detailLoading && fixture.server.artworkRequestCount(.backdrop, itemID: item.id) > 0
        }
        let view = host.controller.view
        try await settle(view)
        let picker = try XCTUnwrap(sourcePicker(in: view))
        XCTAssertEqual(picker.accessibilityLabel(), "切换服务器")
        let more = try XCTUnwrap(playbackMenu(in: view))
        XCTAssertEqual(more.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua,
                       "The native playback menu needs the same light appearance as the artwork")
        XCTAssertEqual(picker.itemTitles.last, "添加服务器")
        XCTAssertEqual(Array(picker.itemTitles.dropLast(2)), [otherServer.name, activeServer.name])
        XCTAssertEqual(picker.selectedItem?.representedObject as? UUID, activeServer.id)
        let sourceFrame = try XCTUnwrap(frames["toolbar-source"])
        // AppKit publishes the pop-up's role and hit frame through its cell.
        let accessible = try XCTUnwrap(NSAccessibility.unignoredDescendant(of: picker) as? NSPopUpButtonCell)
        XCTAssertEqual(accessible.accessibilityRole(), .popUpButton)
        let axFrame = accessible.accessibilityFrame()
        XCTAssertGreaterThanOrEqual(axFrame.height, sourceFrame.height - 4)
        XCTAssertGreaterThanOrEqual(axFrame.width, sourceFrame.width - 4)
        let parent = try XCTUnwrap(picker.superview)
        for location in [CGPoint(x: 5, y: picker.bounds.midY), CGPoint(x: picker.bounds.maxX - 5, y: picker.bounds.midY),
                         CGPoint(x: picker.bounds.midX, y: 5), CGPoint(x: picker.bounds.midX, y: picker.bounds.maxY - 5)] {
            XCTAssertTrue(picker.hitTest(picker.convert(location, to: parent)) === picker)
        }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try savePreviewIfRequested(view, name: "native-detail-toolbar")
        // cacheDisplay omits WindowServer's adaptive glass glyphs. Check the
        // backgrounds against the actual artwork and the independently drawn menu text.
        let reference = try renderedColor(bitmap, at: CGPoint(x: view.bounds.midX, y: 19), viewSize: view.bounds.size)
        for key in ["sidebar-toggle", "toolbar-source", "toolbar-history", "toolbar-refresh", "toolbar-more"] {
            let frame = try XCTUnwrap(frames[key], key)
            XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 34)
            let fill = try renderedColor(bitmap, at: CGPoint(x: frame.midX, y: frame.minY + 5), viewSize: view.bounds.size)
            XCTAssertGreaterThan(fill.brightnessComponent, reference.brightnessComponent * 0.65,
                                 "\(key) must let the light artwork show through its native surface")
            if key == "toolbar-source" {
                XCTAssertGreaterThan(try renderedContrast(bitmap, in: frame.insetBy(dx: 12, dy: 9),
                                                          viewSize: view.bounds.size, darkGlyphs: true), 4.5)
            }
        }
        var added = otherServer
        added.id = UUID()
        added.name = "新增 NAS"
        model.saved.connections.append(added)
        model.saved.connections[0].name = "改名后的 NAS"
        model.saved.selectedID = otherServer.id
        try await settle(view)
        XCTAssertTrue(sourcePicker(in: view) === picker)
        XCTAssertEqual(Array(picker.itemTitles.dropLast(2)), ["改名后的 NAS", activeServer.name, added.name])
        XCTAssertEqual(picker.selectedItem?.representedObject as? UUID, otherServer.id)
        fixture.storage.rejectWrites = true
        picker.selectItem(at: 1)
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        XCTAssertEqual(model.saved.selectedID, otherServer.id)
        XCTAssertEqual(picker.selectedItem?.representedObject as? UUID, otherServer.id,
                       "An unsuccessful switch must restore the menu's actual selected server immediately")
        model.saved.connections.removeLast()
        try await settle(view)
        XCTAssertEqual(Array(picker.itemTitles.dropLast(2)), ["改名后的 NAS", activeServer.name])
    }

    @MainActor
    func testCinematicDetailKeepsBackdropLandmarksAndActionsVisibleAcrossWindowSizes() async throws {
        // The film has bright sky at the top and a thin red subject against a blue
        // middle. The low-resolution sampled color field cannot reproduce the subject.
        let width = 640, height = 360
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor(srgbRed: 0.08, green: 0.25, blue: 0.94, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor(srgbRed: 0.98, green: 0.17, blue: 0.10, alpha: 1).setFill()
        NSRect(x: 314, y: 0, width: 12, height: height).fill()
        NSColor(srgbRed: 1, green: 0.83, blue: 0.17, alpha: 1).setFill()
        NSRect(x: 0, y: 300, width: width, height: 60).fill()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: 140).fill()
        NSGraphicsContext.restoreGraphicsState()
        let back = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        for size in [NSSize(width: 760, height: 640), NSSize(width: 1500, height: 940)] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = true
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            model.selectedLibraryID = "movies"
            var row = detailArtworkMovie(id: "cinematic-\(Int(size.width))", hasBackdrop: true, hasPoster: false)
            row["Name"] = String(repeating: "山间奇遇", count: size.width < 800 ? 12 : 2)
            row["Overview"] = String(repeating: "在山间相遇的朋友一起踏上旅程。", count: 15)
            let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
            fixture.server.configureArtwork(back, itemID: item.id, delay: 0.15)
            let detailRow = row
            BrowseLayoutURLProtocol.handler = { request in
                if request.url?.path == "/Users/fixture-user/Items/" + item.id { return .init(body: detailRow) }
                return fixture.server.reply(to: request)
            }
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            model.showDetail(item)
            let view = host.controller.view
            try await waitUntil("Render the red stripe and blue field from the downloaded backdrop") {
                guard let hero = frames["detail-cinematic-hero"], !hero.isEmpty,
                      let snapshot = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
                view.cacheDisplay(in: view.bounds, to: snapshot)
                let y = hero.minY + hero.width * CGFloat(height) / CGFloat(width) * 0.23
                let stripe = CGPoint(x: hero.midX, y: y)
                let field = CGPoint(x: hero.midX + hero.width * 0.055, y: y)
                guard view.bounds.contains(stripe), view.bounds.contains(field),
                      let red = try? self.renderedColor(snapshot, at: stripe, viewSize: view.bounds.size),
                      let blue = try? self.renderedColor(snapshot, at: field, viewSize: view.bounds.size) else { return false }
                return red.redComponent - red.blueComponent > 0.35 && blue.blueComponent - blue.redComponent > 0.35
            }
            try await settle(view)
            let pane = try XCTUnwrap(frames["content"])
            let hero = try XCTUnwrap(frames["detail-cinematic-hero"])
            let title = try XCTUnwrap(frames["detail-hero-title"])
            let play = try XCTUnwrap(frames["detail-primary-play"])
            XCTAssertEqual(hero.minX, pane.minX, accuracy: 1)
            XCTAssertEqual(hero.maxX, pane.maxX, accuracy: 1)
            XCTAssertEqual(hero.minY, pane.minY, accuracy: 1, "The backdrop starts behind the toolbar")
            XCTAssertGreaterThan(hero.height, pane.height * 0.57)
            XCTAssertGreaterThan(title.minY, hero.minY + hero.height * 0.35, "Keep the subject clear of the copy")
            XCTAssertLessThanOrEqual(play.maxY, pane.maxY - 6, "Playback must be reachable on first open")
            XCTAssertTrue(hero.insetBy(dx: -1, dy: -1).contains(play))
            assertVerticalScrollDocumentsFit(view, route: "cinematic detail \(size)")
            let rendered = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rendered)
            func sample(x: CGFloat, y: CGFloat) throws -> NSColor {
                try renderedColor(rendered, at: CGPoint(x: x, y: y), viewSize: view.bounds.size)
            }
            let sky = try sample(x: pane.minX + pane.width * 0.77, y: hero.minY + 12)
            XCTAssertGreaterThan(sky.redComponent - sky.blueComponent, 0.4, "The top of the original image must reach the title bar")
            // The original image's red stripe and blue field extend down past
            // the first third of the header, including with a wrapped title.
            let subjectY = hero.minY + hero.height * 0.32
            let subject = try sample(x: hero.midX, y: subjectY)
            let surrounding = try sample(x: hero.midX + hero.width * 0.055, y: subjectY)
            XCTAssertGreaterThan(subject.redComponent - subject.blueComponent, 0.62, "Preserve the original thin red subject")
            XCTAssertGreaterThan(surrounding.blueComponent - surrounding.redComponent, 0.58, "Preserve the full-color blue field beside it")
            if size.width == 760 {
                // The white patch starts beside the first line of the wrapped
                // title. An abrupt end to the wash exposes a white sliver here.
                let edge = try sample(x: pane.maxX - 14, y: title.minY + 16)
                XCTAssertGreaterThan(edge.blueComponent - edge.redComponent, 0.25,
                                     "Continue the blue field through the narrow right margin")
            }
            let visibleTitle = title.intersection(view.bounds)
            XCTAssertEqual(visibleTitle, title)
            if !visibleTitle.isEmpty {
                XCTAssertGreaterThanOrEqual(try renderedContrast(rendered, in: visibleTitle, viewSize: view.bounds.size,
                                                                 darkGlyphs: true), 4.5,
                                            "Keep the lower title readable even over a white patch of artwork")
            }
            try savePreviewIfRequested(view, name: "cinematic-detail-\(Int(size.width))")
        }
    }

    @MainActor
    func testSlowLogosOnPreviousRecommendationsCannotStarveNewArtwork() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let fixture = makeAPIFixture()
        let queue = DispatchQueue(label: "blocked-logos")
        queue.suspend()
        let cancelled = expectation(description: "Cancel all four abandoned wordmarks")
        cancelled.expectedFulfillmentCount = 4
        let model = fixture.model
        defer {
            if let connection = model.connection { PosterCache.shared.remove(connectionID: connection.id) }
            queue.resume()
            fixture.session.invalidateAndCancel()
            BrowseLayoutURLProtocol.handler = nil
        }
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let items = (0..<7).map { index in
            var movie = detailArtworkMovie(id: "slow-\(index)", hasBackdrop: true, hasPoster: false)
            movie["ImageTags"] = ["Logo": "wordmark"]
            return movie
        }
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items" {
                return .init(body: ["Items": items, "TotalRecordCount": items.count])
            }
            return fixture.server.reply(to: request)
        }
        model.refresh()
        try await waitUntil("Select recommendations before loading their images") {
            model.homeRecommendations.count >= 6 && model.catalogComplete
        }
        let ids = model.homeRecommendations.map(\.id)
        guard ids.count >= 6 else { return }
        let blocked = Set(ids.prefix(4).map { "/Items/\($0)/Images/Logo" })
        BrowseLayoutURLProtocol.handler = { request in
            var reply = fixture.server.reply(to: request)
            if let path = request.url?.path, blocked.contains(path) {
                reply.deliveryQueue = queue
                reply.didCancel = { cancelled.fulfill() }
            }
            return reply
        }
        let backdrop = try solidArtwork(.blue)
        for id in ids { fixture.server.configureArtwork(backdrop, itemID: id, delay: 0) }
        var visible: String?
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650),
                            artworkReport: { visible = $0?.itemID }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        // Leave the first four logo responses suspended. Four abandoned titles could occupy
        // every network slot even though their slides are no longer visible.
        for id in ids.prefix(4) {
            try await waitUntil("Show the next recommendation and start its logo") {
                visible == id && fixture.server.artworkRequestCount(.logo, itemID: id) == 1
            }
            try await advanceHero(in: host.controller.view, step: 1)
        }
        try await waitUntil("The fifth slide must start its own title and preload the next image") {
            visible == ids[4] && fixture.server.artworkRequestCount(.logo, itemID: ids[4]) == 1
                && fixture.server.completedHeroArtworkIDs.contains(ids[5])
        }
        await fulfillment(of: [cancelled], timeout: 2)
    }

    @MainActor
    func testAdjacentRecommendationRetainsLogoAfterUnrelatedCacheEviction() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let fixture = makeAPIFixture()
        let model = fixture.model
        defer {
            if let connection = model.connection { PosterCache.shared.remove(connectionID: connection.id) }
            fixture.session.invalidateAndCancel()
            BrowseLayoutURLProtocol.handler = nil
        }
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let items = ["neighbor-a", "neighbor-b"].map { id in
            var movie = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            movie["ImageTags"] = ["Logo": id]
            return movie
        }
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items" {
                return .init(body: ["Items": items, "TotalRecordCount": items.count])
            }
            return fixture.server.reply(to: request)
        }
        model.refresh()
        try await waitUntil("Both slides must remain neighbors") {
            model.homeRecommendations.count == 2 && model.catalogComplete
        }
        let ids = model.homeRecommendations.map(\.id)
        let first = try XCTUnwrap(ids.first)
        let second = try XCTUnwrap(ids.last)
        XCTAssertNotEqual(first, second)
        let backdrop = try solidArtwork(.white)
        for id in ids {
            let logo = NSImage(size: NSSize(width: 240, height: 60), flipped: false) { rect in
                (id == first ? NSColor.magenta : NSColor.blue).setFill()
                rect.insetBy(dx: 36, dy: 10).fill()
                return true
            }
            fixture.server.configureArtwork(backdrop, itemID: id, delay: 0)
            fixture.server.configureArtwork(try XCTUnwrap(logo.tiffRepresentation), itemID: id, delay: 0, type: .logo)
        }
        var visible: String?
        var hasLogo = false
        var returning = false
        var showedFallback = false
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650),
                            artworkReport: { visible = $0?.itemID }, sidebarReport: { frames in
            hasLogo = frames["home-hero-logo"] != nil
            if returning && frames["home-hero-title"] != nil && !hasLogo { showedFallback = true }
        }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await waitUntil("Show the first logo before leaving its slide") { visible == first && hasLogo }
        try await advanceHero(in: view, step: 1)
        try await waitUntil("The second slide must own the current logo before eviction") {
            visible == second && hasLogo && fixture.server.artworkRequestCount(.logo, itemID: second) == 1
        }
        try await settle(view)
        // Removing an unrelated connection empties NSCache. Both slides are
        // still mounted and must retain their own authorized title artwork.
        model.navigate(to: "favorites")
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "favorites")
        PosterCache.shared.remove(connectionID: UUID())
        returning = true
        model.navigate(to: "home")
        try await settleNavigationChange(view)
        XCTAssertEqual(visible, second, "Opening a peer tab must not reset the active recommendation")
        XCTAssertTrue(hasLogo)
        XCTAssertEqual(fixture.server.artworkRequestCount(.logo, itemID: second), 1)
        XCTAssertEqual(fixture.server.heroArtworkRequestsByItem[second], 1)
        try await advanceHero(in: view, step: -1)
        try await waitUntil("Return to the first recommendation") { visible == first }
        try await settle(view)
        XCTAssertTrue(hasLogo)
        XCTAssertFalse(showedFallback, "A loaded neighbor must never flash back to a text title")
        XCTAssertEqual(fixture.server.artworkRequestCount(.logo, itemID: first), 1)
        XCTAssertEqual(fixture.server.heroArtworkRequestsByItem[first], 1)
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
        await model.shutdown()
    }

    @MainActor
    func testRecommendationSharesLegibleLogoAcrossColdAndCachedDetailEntry() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }
        func gray(_ value: CGFloat) -> NSColor {
            NSColor(srgbRed: value / 255, green: value / 255, blue: value / 255, alpha: 1)
        }
        let samples: [(background: NSColor, ink: NSColor, light: Bool)] = [
            (.white, .white, true), (.black, .black, false), (gray(161), gray(112), true),
            (NSColor(srgbRed: 0.76, green: 0.82, blue: 0.64, alpha: 1),
             NSColor(srgbRed: 0.97, green: 0.47, blue: 0.58, alpha: 1), true)
        ]
        for (index, sample) in samples.enumerated() {
            let light = sample.light
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            // Exercise both sides of the shared typography breakpoint. A
            // 760pt pane used to choose different fonts on these two pages.
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = !light
            preferences.autoRotateHomeRecommendations = false
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            let id = "title-contrast-\(index)"
            var movie = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            movie["ImageTags"] = ["Logo": id]
            let logo = NSImage(size: NSSize(width: 240, height: 60), flipped: false) { _ in
                sample.ink.setFill()
                for x in stride(from: 20, to: 220, by: 40) {
                    NSRect(x: x, y: 10, width: 14, height: 40).fill()
                }
                return true
            }
            fixture.server.configureArtwork(try solidArtwork(sample.background), itemID: id, delay: 0)
            fixture.server.configureArtwork(try XCTUnwrap(logo.tiffRepresentation), itemID: id, delay: 0, type: .logo)
            let queue = DispatchQueue(label: "delayed-recommendation-logo")
            queue.suspend()
            var waiting = true
            defer { if waiting { queue.resume() } }
            BrowseLayoutURLProtocol.handler = { request in
                switch request.url?.path {
                case "/Users/fixture-user/Items": return .init(body: ["Items": [movie], "TotalRecordCount": 1])
                case "/Users/fixture-user/Items/" + id: return .init(body: movie)
                default:
                    var reply = fixture.server.reply(to: request)
                    if request.url?.path == "/Items/\(id)/Images/Logo" { reply.deliveryQueue = queue }
                    return reply
                }
            }
            var frames: [String: CGRect] = [:]
            var artwork: HomeArtworkSnapshot?
            let presentation = DetailPresentation()
            let size = NSSize(width: light ? 1220 : 760, height: 820)
            let host = makeHost(model: model, size: size, detailPresentation: presentation,
                                artworkReport: { artwork = $0 }, sidebarReport: { frames = $0 }, animateCarousel: true)
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            host.window.orderFront(nil)
            func press(_ title: String) throws {
                let control = try XCTUnwrap(nodes(in: view).first { name($0) == title })
                XCTAssertTrue((control as AnyObject).accessibilityPerformPress?() == true)
            }
            var fallbackInk: Int?
            func checkTitle(_ page: String, loaded: Bool) throws {
                let region = try XCTUnwrap(frames[page + (loaded ? "-hero-logo" : "-hero-title")])
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let levels = try renderedLuminances(bitmap, in: region, viewSize: view.bounds.size)
                let low = levels[levels.count / 50], high = levels[levels.count * 49 / 50]
                XCTAssertGreaterThanOrEqual((high + 0.05) / (low + 0.05), 4.5,
                                            "Keep \(page) title legible against matching artwork, logo=\(loaded)")
                if loaded {
                    // The same broad field should show through the transparent
                    // logo margins and behind the supporting copy. A stroke or
                    // plate would alter those pixels at the edge of the ink.
                    let x = region.minX
                    let y = region.midY
                    func color(_ offset: CGFloat, at height: CGFloat) throws -> NSColor {
                        try renderedColor(bitmap, at: CGPoint(x: x + offset, y: height), viewSize: view.bounds.size)
                    }
                    let margin = try color(4, at: y)
                    let scale = region.height / 60
                    assertSameColor(try color(20 * scale - 2, at: y), margin, "No extra edge on the first stroke")
                    assertSameColor(try color(-8, at: y), margin, "Continue through the leading inset")
                    assertSameColor(try color(-8, at: region.maxY + 16), margin, "Protect the information area too")
                    let header = try XCTUnwrap(frames[page == "home" ? "home-hero-image" : "detail-cinematic-hero"])
                    assertSameColor(try color(-8, at: header.maxY - 3), margin,
                                    "Uniform art must have no stripe between the copy and the next section on \(page)")
                    if page == "home" {
                        let metadata = try XCTUnwrap(frames["home-hero-metadata"])
                        let prefersDarkInk = index == 1 || index == 2
                        XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: metadata,
                            viewSize: view.bounds.size, darkGlyphs: prefersDarkInk), 4.5)
                    }
                } else {
                    // Both titles have a minimum slot height. Compare actual
                    // glyph coverage so a smaller font cannot hide inside it.
                    let area = levels.filter { light ? $0 < 0.30 : $0 > 0.60 }.count
                    if let fallbackInk {
                        XCTAssertEqual(Double(area), Double(fallbackInk), accuracy: Double(fallbackInk) * 0.08,
                                       "Home and detail must draw the same fallback type size")
                    } else { fallbackInk = area }
                }
                let headings = nodes(in: view).filter {
                    name($0) == "色彩验收" && ($0 as AnyObject).accessibilityRole?()?.rawValue == "AXHeading"
                }
                XCTAssertEqual(headings.count, 1, "Expose exactly one accessible film heading on \(page)")
                XCTAssertNil(frames["home-featured-keyboard-focus"])
            }
            model.refresh()
            try await waitUntil("Display the recommended film") { artwork?.itemID == id }
            try await settleNavigationChange(view)
            XCTAssertEqual(fixture.server.artworkRequestCount(.logo, itemID: id), 1)
            try checkTitle("home", loaded: false)
            try press("查看推荐 色彩验收 详情")
            try await waitUntil("Open detail without a logo response") {
                model.detail?.id == id && !model.detailLoading && !presentation.isTransitioning
            }
            try await settleNavigationChange(view)
            try checkTitle("detail", loaded: false)
            let play = try XCTUnwrap(frames["detail-primary-play"])
            queue.resume()
            waiting = false
            try await waitUntil("Delayed title appears") { frames["detail-hero-logo"] != nil }
            try await settleNavigationChange(view)
            try checkTitle("detail", loaded: true)
            XCTAssertEqual(try XCTUnwrap(frames["detail-primary-play"]).minY, play.minY, accuracy: 1)
            try press("后退")
            try await waitUntil("Return to the same title") { model.detail == nil && !presentation.isTransitioning }
            try await settleNavigationChange(view)
            try checkTitle("home", loaded: true)
            // Removing a different account may evict the shared image cache.
            // The visible logo must still be available to the next detail.
            if index == 0 { PosterCache.shared.remove(connectionID: UUID()) }
            try press("查看推荐 色彩验收 详情")
            try await waitUntil("First detail heading after a cached press") { frames["detail-hero-title"] != nil }
            XCTAssertNotNil(frames["detail-hero-logo"], "A cached logo must not start as a different text heading")
            try await waitUntil("Finish the repeated entrance") { !presentation.isTransitioning }
            try await settle(view)
            try checkTitle("detail", loaded: true)
            XCTAssertEqual(fixture.server.artworkRequestCount(.logo, itemID: id), 1)
        }
    }

    @MainActor
    func testDetailUsesDeclaredTitleArtworkAndFallsBackToTheFilmName() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.selectedLibraryID = "movies"
        let wideArt = try solidArtwork(.blue)
        let titleImage = NSImage(size: NSSize(width: 300, height: 75), flipped: false) { _ in
            NSColor.green.setFill()
            NSRect(x: 10, y: 12, width: 105, height: 50).fill()
            NSRect(x: 170, y: 12, width: 105, height: 50).fill()
            return true
        }
        let titleArt = try XCTUnwrap(titleImage.tiffRepresentation)
        let available = "title-with-image", unavailable = "title-with-broken-image"
        var rows: [String: [String: Any]] = [:]
        for id in [available, unavailable] {
            var row = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            row["ImageTags"] = ["Logo": id]
            row["Name"] = String(repeating: "山间奇遇记", count: 9)
            rows[id] = row
            fixture.server.configureArtwork(wideArt, itemID: id, delay: 0)
        }
        fixture.server.configureArtwork(titleArt, itemID: available, delay: 0, type: .logo)
        let backdropDelivery = DispatchQueue(label: "delayed-detail-backdrop")
        let logoDelivery = DispatchQueue(label: "delayed-detail-title-art")
        backdropDelivery.suspend()
        logoDelivery.suspend()
        var releasedBackdrop = false, releasedLogo = false
        defer {
            if !releasedBackdrop { backdropDelivery.resume() }
            if !releasedLogo { logoDelivery.resume() }
        }
        let detailRows = rows
        BrowseLayoutURLProtocol.handler = { request in
            if let path = request.url?.path, path.hasPrefix("/Users/fixture-user/Items/"),
               let row = detailRows[String(path.split(separator: "/").last ?? "")] { return .init(body: row) }
            var reply = fixture.server.reply(to: request)
            if request.url?.path.hasPrefix("/Items/\(available)/Images/Backdrop") == true { reply.deliveryQueue = backdropDelivery }
            if request.url?.path == "/Items/\(available)/Images/Logo" { reply.deliveryQueue = logoDelivery }
            return reply
        }
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 760, height: 640), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        for id in [available, unavailable] {
            let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: XCTUnwrap(rows[id])))
            model.showDetail(item)
            var pendingHero: CGRect?, pendingPlay: CGRect?
            if id == available {
                try await waitUntil("Open the film while its backdrop is still in flight") {
                    !model.detailLoading && fixture.server.artworkRequestCount(.backdrop, itemID: id) == 1
                }
                try await settle(host.controller.view)
                pendingHero = try XCTUnwrap(frames["detail-cinematic-hero"], "Reserve the film's image area before download")
                pendingPlay = try XCTUnwrap(frames["detail-primary-play"])
                backdropDelivery.resume()
                releasedBackdrop = true
            }
            try await waitUntil("The film with a declared logo requests it once the backdrop is ready") {
                !model.detailLoading && fixture.server.artworkRequestCount(.logo, itemID: id) == 1
            }
            if id == available {
                try await settle(host.controller.view)
                XCTAssertNil(frames["detail-hero-logo"])
                let before = try XCTUnwrap(frames["detail-cinematic-hero"])
                let play = try XCTUnwrap(frames["detail-primary-play"])
                XCTAssertEqual(before.height, try XCTUnwrap(pendingHero).height, accuracy: 1, "Backdrop arrival must not move the following sections")
                XCTAssertEqual(play.minY, try XCTUnwrap(pendingPlay).minY, accuracy: 1, "Keep the playback target stationary when artwork appears")
                let reserved = try XCTUnwrap(frames["detail-hero-title"])
                let view = host.controller.view
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let region = reserved.intersection(view.bounds).insetBy(dx: 2, dy: 2)
                let light = try renderedLuminances(bitmap, in: region, viewSize: view.bounds.size)
                XCTAssertGreaterThan(try XCTUnwrap(light.last), 0.80,
                                     "The title stays readable while the server has not responded")
                logoDelivery.resume()
                releasedLogo = true
                try await waitUntil("Show the downloaded title artwork") { frames["detail-hero-logo"] != nil }
                try await settleNavigationChange(host.controller.view)
                let after = try XCTUnwrap(frames["detail-cinematic-hero"])
                let updatedPlay = try XCTUnwrap(frames["detail-primary-play"])
                XCTAssertEqual(after.height, before.height, accuracy: 1, "Arrival of an optional image must not move following sections")
                XCTAssertEqual(updatedPlay.minY, play.minY, accuracy: 1, "Keep the playback target stationary while loading title art")
            }
            try await settle(host.controller.view)
            XCTAssertNotNil(frames["detail-cinematic-hero"])
            XCTAssertNotNil(frames["detail-hero-title"], "The heading survives a broken image response")
            XCTAssertEqual(frames["detail-hero-logo"] != nil, id == available)
            XCTAssertNotNil(frames["detail-primary-play"])
            if id == available {
                let logo = try XCTUnwrap(frames["detail-hero-logo"])
                let view = host.controller.view
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let ink = try renderedColor(bitmap, at: CGPoint(x: logo.minX + 30, y: logo.midY), viewSize: view.bounds.size)
                XCTAssertGreaterThan(ink.greenComponent - ink.redComponent, 0.52, "Display the server's actual title artwork")
            } else {
                let view = host.controller.view
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let region = try XCTUnwrap(frames["detail-hero-title"]).intersection(view.bounds)
                XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: region, viewSize: view.bounds.size), 4.5,
                                            "A 404 must leave the real title legible")
            }
        }
    }

    @MainActor
    func testDetailArtworkFillsScrollingPaneAndPrefersWideImage() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.selectedLibraryID = "movies"
        let row = detailArtworkMovie(id: "both-images", hasBackdrop: true, hasPoster: true)
        let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        fixture.server.configureArtwork(try twoToneDetailArtwork(portrait: false), itemID: item.id, delay: 0.04)
        fixture.server.configureArtwork(try solidArtwork(.green), itemID: item.id, delay: 0, type: .primary)
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items/" + item.id { return .init(body: row) }
            return fixture.server.reply(to: request)
        }
        var frames: [String: CGRect] = [:], regions: [ShelfRefreshRegion] = []
        var scrolledDetail: String?
        // Sample the real stream card over the artwork after opening this film's technical information.
        let memory = BrowseScrollMemory()
        memory.setResourcesExpanded(true, for: "\(try XCTUnwrap(model.connection).id.uuidString)|\(item.id)")
        let host = makeHost(model: model, size: NSSize(width: 1000, height: 680), memory: memory,
                            sidebarReport: { frames = $0 }, shelfReport: { regions = $0 },
                            scrolledDetailReport: { scrolledDetail = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        let existingScrolls = Set(scrollViews(in: view).map(ObjectIdentifier.init))
        model.showDetail(item)
        try await waitUntil("Both declared detail images are requested") {
            !model.detailLoading && fixture.server.artworkRequestCount(.backdrop, itemID: item.id) > 0 &&
                fixture.server.artworkRequestCount(.primary, itemID: item.id) > 0
        }
        try await settle(view)
        let pane = try XCTUnwrap(frames["content"])
        let scroll = try XCTUnwrap(detailScroll(in: view, excluding: existingScrolls))
        XCTAssertNil(scrolledDetail, "The pinned toolbar starts over the artwork")
        let bottom = try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(bottom, 80, "The sample must let the top poster scroll out of the viewport")
        let upstairs = try detailEdgeColors(view, pane: pane, y: 100)
        let hero = try XCTUnwrap(frames["detail-cinematic-hero"])
        let backgroundY = pane.maxY - 75
        XCTAssertGreaterThan(backgroundY, hero.maxY, "Sample the fixed backdrop below the scrolling text gradient")
        let downstairs = try detailEdgeColors(view, pane: pane, y: backgroundY)
        assertDetailHasBothHues(upstairs)
        assertDetailHasBothHues(downstairs)
        let title = try XCTUnwrap(frames["toolbar-title"])
        let toolbar = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: toolbar)
        XCTAssertGreaterThanOrEqual(try renderedContrast(toolbar, in: title, viewSize: view.bounds.size, darkGlyphs: true), 4.5,
                                    "The title above light artwork needs dark ink even though the window chrome is dark")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(view)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, bottom, accuracy: 1)
        XCTAssertEqual(scrolledDetail, item.id, "Only the scrolled film should protect the pinned toolbar")
        let scrolled = try detailEdgeColors(view, pane: pane, y: backgroundY)
        assertDetailHasBothHues(scrolled)
        assertSameColor(scrolled.0, downstairs.0, "The left edge belongs to the detail viewport")
        assertSameColor(scrolled.1, downstairs.1, "The right edge belongs to the detail viewport")
        let stream = try XCTUnwrap(regions.first { $0.isBackdrop && $0.frame.width == 250 && $0.visibleFrame == $0.frame })
        let inside = CGPoint(x: pane.minX + stream.frame.minX + 6, y: pane.minY + stream.frame.midY)
        let outside = CGPoint(x: inside.x - 14, y: inside.y)
        let sidebar = CGPoint(x: 4, y: inside.y)
        func panelSamples() throws -> [NSColor] {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try [inside, outside, sidebar].map { try renderedColor(bitmap, at: $0, viewSize: view.bounds.size) }
        }
        let before = try panelSamples()
        XCTAssertGreaterThan(before[0].blueComponent - before[0].redComponent, 0.15,
                             "The actual stream panel must already transmit the blue side of the poster")
        let refreshDelivery = DispatchQueue(label: "scrolled-detail-refresh")
        refreshDelivery.suspend()
        var released = false
        defer { if !released { refreshDelivery.resume() } }
        let connectedHandler = try XCTUnwrap(BrowseLayoutURLProtocol.handler)
        BrowseLayoutURLProtocol.handler = { request in
            var reply = connectedHandler(request)
            reply.deliveryQueue = refreshDelivery
            return reply
        }
        model.refreshFromToolbar()
        try await waitUntil("Freeze the scrolled detail card with its current artwork") { frames["toolbar-refresh-skeleton"] != nil }
        try await settle(view)
        let during = try panelSamples()
        XCTAssertEqual(try XCTUnwrap(frames["detail-cinematic-hero"]).height, hero.height, accuracy: 1,
                       "Refreshing a movie without declared versions must preserve the playback note's space")
        assertSameColor(during[0], before[0], "The stream card's interior must keep its translucent light fill while refreshing")
        assertSameColor(during[1], before[1], "Refreshing must preserve the artwork just outside the stream card")
        assertSameColor(during[2], before[2], "Detail refresh must preserve the sidebar's current poster color")
        XCTAssertEqual(scroll.contentView.bounds.origin.y, bottom, accuracy: 1)
        XCTAssertEqual(frames["content"], pane)
        refreshDelivery.resume()
        released = true
        try await waitUntil("The toolbar refresh must finish") { !model.isToolbarRefreshing }
        XCTAssertEqual(fixture.server.artworkRequestCount(.backdrop, itemID: item.id), 1)
        XCTAssertEqual(fixture.server.artworkRequestCount(.primary, itemID: item.id), 1)
        XCTAssertEqual(fixture.server.artworkRequestCount(.primary, itemID: item.id, width: 600), 1,
                       "Ordinary detail still starts its portrait while the backdrop is pending")
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
        // The refresh bridge restores the recorded scrolled position as data
        // finishes arriving. Settle that restoration before simulating the return.
        try await settleNavigationChange(view)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, bottom, accuracy: 1)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitUntil("Observe the scroll back to the top") { scrolledDetail == nil }
        XCTAssertNil(scrolledDetail, "Scrolling back restores the edge-to-edge artwork")
    }

    @MainActor
    func testDetailSidebarKeepsPosterAtTheTopAndCanvasAtTheBottomAcrossCollapseAndScroll() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.selectedLibraryID = "movies"
        let row = detailArtworkMovie(id: "sidebar-bands", hasBackdrop: true, hasPoster: true)
        let film = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        let bands = NSImage(size: NSSize(width: 320, height: 180), flipped: false) { bounds in
            NSColor.red.setFill()
            bounds.fill()
            NSColor.blue.setFill()
            NSRect(x: 0, y: 0, width: bounds.width, height: bounds.midY).fill()
            return true
        }
        fixture.server.configureArtwork(try XCTUnwrap(bands.tiffRepresentation), itemID: film.id, delay: 0)
        fixture.server.configureArtwork(try solidArtwork(.green), itemID: film.id, delay: 0, type: .primary)
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items/" + film.id { return .init(body: row) }
            return fixture.server.reply(to: request)
        }
        var frames: [String: CGRect] = [:]
        let size = NSSize(width: 1120, height: 740)
        let host = makeHost(model: model, size: size,
                            windowStyle: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        // Attaching the hosting controller can shrink an offscreen NSWindow to
        // its fitting size. Size the window itself to exercise its real top inset.
        host.window.setContentSize(size)
        let view = host.controller.view
        try await settle(view)
        let existingScrolls = Set(scrollViews(in: view).map(ObjectIdentifier.init))
        func paintedBands() throws -> (NSColor, NSColor, NSColor) {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            // Outer edge, clear of text, selection indicators and the fixed toolbar.
            let top = try renderedColor(bitmap, at: CGPoint(x: 4, y: size.height * 0.17), viewSize: size)
            let middle = try renderedColor(bitmap, at: CGPoint(x: 4, y: size.height * 0.57), viewSize: size)
            let bottom = try renderedColor(bitmap, at: CGPoint(x: 4, y: size.height * 0.93), viewSize: size)
            return (top, middle, bottom)
        }
        let neutralBottom = try paintedBands().2
        model.showDetail(film)
        try await waitUntil("The upper red area and the lower blue area of the poster both reach the sidebar") {
            guard let (top, middle, _) = try? paintedBands() else { return false }
            return top.redComponent > top.blueComponent + 0.10 && middle.blueComponent > middle.redComponent + 0.04
        }
        let initial = try paintedBands()
        assertSameColor(initial.2, neutralBottom, "The bottom of the sidebar reaches its original canvas")
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let sidebarWidth = try XCTUnwrap(frames["sidebar-pane"]).width
        let titlebarHeight = host.window.frame.height - host.window.contentLayoutRect.maxY
        XCTAssertGreaterThan(titlebarHeight, 16, "Exercise the native title bar's top safe area")
        for y in [titlebarHeight * 0.6, titlebarHeight + 4] {
            // Right of the traffic lights and sidebar toggle, above the first list row.
            let edge = try renderedColor(bitmap, at: CGPoint(x: sidebarWidth - 22, y: y), viewSize: size)
            XCTAssertGreaterThan(edge.redComponent - edge.blueComponent, 0.1,
                                 "The upper artwork must continue across the native safe-area edge at y=\(y), got \(edge)")
        }
        for key in ["navigation-home", "navigation-settings"] {
            let row = try XCTUnwrap(frames[key])
            let label = CGRect(x: row.minX + 40, y: row.midY - 9, width: 44, height: 18)
            XCTAssertGreaterThan(try renderedContrast(bitmap, in: label, viewSize: size), 4.5, key)
        }
        let scroll = try XCTUnwrap(detailScroll(in: view, excluding: existingScrolls))
        let bottom = try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(bottom, 50)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(view)
        let scrolled = try paintedBands()
        assertSameColor(scrolled.0, initial.0, "Artwork at the top of the sidebar is anchored to the window")
        assertSameColor(scrolled.1, initial.1, "The blue area stays at the same window height")
        assertSameColor(scrolled.2, neutralBottom, "Scrolling detail leaves the bottom neutral")
        var preferences = model.applicationPreferences
        preferences.sidebarCollapsed = true
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        try await settleNavigationChange(view)
        XCTAssertEqual(try XCTUnwrap(frames["sidebar-pane"]).width, 0, accuracy: 0.5)
        preferences.sidebarCollapsed = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        try await settleNavigationChange(view)
        let reopened = try paintedBands()
        assertSameColor(reopened.0, initial.0, "Reopening the sidebar restores the upper poster gradient")
        assertSameColor(reopened.1, initial.1, "Reopening the sidebar restores the lower poster gradient")
        assertSameColor(reopened.2, neutralBottom, "The restored gradient ends at the same canvas")
        XCTAssertEqual(fixture.server.artworkRequestCount(.backdrop, itemID: film.id), 1)
        XCTAssertEqual(fixture.server.artworkRequestCount(.primary, itemID: film.id), 1)
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
    }

    @MainActor
    func testPosterFallbackAndAbandonedBackdropPreserveLastOpenedPalette() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.selectedLibraryID = "movies"
        // Only the portrait's pixels have the blue/pink signature. The delayed
        // green belongs to a separate, abandoned detail request.
        let portraitID = "portrait-only", missingWideID = "missing-wide", slowID = "late-wide", emptyID = "no-images"
        let rows = [
            portraitID: detailArtworkMovie(id: portraitID, hasBackdrop: false, hasPoster: true),
            missingWideID: detailArtworkMovie(id: missingWideID, hasBackdrop: true, hasPoster: true),
            slowID: detailArtworkMovie(id: slowID, hasBackdrop: true, hasPoster: false),
            emptyID: detailArtworkMovie(id: emptyID, hasBackdrop: false, hasPoster: false)
        ]
        func movie(_ id: String) throws -> MediaItem {
            try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: XCTUnwrap(rows[id])))
        }
        let poster = try twoToneDetailArtwork(portrait: true)
        fixture.server.configureArtwork(poster, itemID: portraitID, delay: 0, type: .primary)
        fixture.server.configureArtwork(poster, itemID: missingWideID, delay: 0, type: .primary)
        fixture.server.configureArtwork(try solidArtwork(.green), itemID: slowID, delay: 0)
        let pending = DispatchQueue(label: "pending-detail-backdrop")
        pending.suspend()
        var released = false
        defer { if !released { pending.resume() } }
        BrowseLayoutURLProtocol.handler = { request in
            if let url = request.url, url.path.hasPrefix("/Users/fixture-user/Items/"), let row = rows[url.lastPathComponent] {
                return .init(body: row)
            }
            var reply = fixture.server.reply(to: request)
            if request.url?.path.contains("/Items/" + slowID + "/Images/") == true { reply.deliveryQueue = pending }
            return reply
        }
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 960, height: 620), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.showDetail(try movie(emptyID))
        try await settle(host.controller.view)
        XCTAssertNil(frames["detail-cinematic-hero"])
        let pane = try XCTUnwrap(frames["content"])
        let sidebarEdge = pane.minX - 6
        let neutralSidebar = try sampleBackgroundColor(host.controller.view, x: sidebarEdge)
        model.showDetail(try movie(portraitID))
        try await waitUntil("The declared portrait is requested") { fixture.server.artworkRequestCount(.primary, itemID: portraitID) > 0 }
        try await settle(host.controller.view)
        XCTAssertNil(frames["detail-cinematic-hero"], "Portrait-only art must not be stretched into a landscape")
        XCTAssertNotNil(frames["detail-primary-play"])
        assertDetailHasBothHues(try detailEdgeColors(host.controller.view, pane: pane, y: pane.height - 75))
        let portraitSidebar = try sampleBackgroundColor(host.controller.view, x: sidebarEdge)
        XCTAssertGreaterThan(portraitSidebar.blueComponent - neutralSidebar.blueComponent, 0.04)
        XCTAssertGreaterThan(portraitSidebar.blueComponent - portraitSidebar.redComponent, 0.08,
                             "The left edge of a portrait should color the sidebar when there is no backdrop")
        XCTAssertEqual(fixture.server.artworkRequestCount(.primary, itemID: portraitID), 1)
        XCTAssertEqual(fixture.server.artworkRequestCount(.backdrop, itemID: portraitID), 0)
        model.showDetail(try movie(missingWideID))
        try await waitUntil("The server-declared missing wide image and the valid portrait are both requested") {
            fixture.server.artworkRequestCount(.backdrop, itemID: missingWideID) == 1 &&
                fixture.server.artworkRequestCount(.primary, itemID: missingWideID) == 1
        }
        try await settle(host.controller.view)
        XCTAssertNil(frames["detail-cinematic-hero"], "A missing declared backdrop leaves a compact poster header")
        assertDetailHasBothHues(try detailEdgeColors(host.controller.view, pane: pane, y: pane.height - 75))
        assertSameColor(try sampleBackgroundColor(host.controller.view, x: sidebarEdge), portraitSidebar,
                        "A declared backdrop returning 404 must use the same portrait colors")
        model.showDetail(try movie(slowID))
        try await waitUntil("Start the delayed detail artwork") { fixture.server.artworkRequestCount(.backdrop, itemID: slowID) > 0 }
        try await settle(host.controller.view)
        assertSameColor(try sampleBackgroundColor(host.controller.view, x: sidebarEdge), portraitSidebar,
                        "The previous portrait must stay visible while the next image is pending")
        model.showDetail(try movie(emptyID))
        pending.resume()
        released = true
        try await settle(host.controller.view)
        let restored = try detailEdgeColors(host.controller.view, pane: pane, y: pane.height * 0.33)
        let bottom = try detailEdgeColors(host.controller.view, pane: pane, y: pane.height - 75)
        assertSameColor(bottom.0, bottom.1, "Both sides return to the shared page canvas below the faded poster")
        XCTAssertNil(frames["detail-cinematic-hero"])
        XCTAssertGreaterThan(restored.0.blueComponent - restored.0.redComponent, 0.05,
                             "An empty film must preserve the prior blue on the left")
        XCTAssertGreaterThan(restored.1.redComponent - restored.1.greenComponent, 0.05,
                             "The abandoned green request must not replace the prior pink on the right")
        assertSameColor(try sampleBackgroundColor(host.controller.view, x: sidebarEdge), portraitSidebar,
                        "The sidebar keeps the opened portrait through an empty film and a late backdrop")
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
    }

    @MainActor
    func testOpenedFilmPaletteFollowsSearchAndLibraryUntilAnotherFilmLoads() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.showHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        model.refresh()
        try await waitUntil("The movie library is ready") { model.catalogComplete && !model.loading }
        let first = try XCTUnwrap(model.items.first)
        let second = try XCTUnwrap(model.items.dropFirst().first)
        fixture.server.configureArtwork(try solidArtwork(.red), itemID: first.id, delay: 0)
        fixture.server.configureArtwork(try solidArtwork(.blue), itemID: second.id, delay: 0)
        let pending = DispatchQueue(label: "second-opened-film")
        pending.suspend()
        var released = false
        defer { if !released { pending.resume() } }
        let requested = expectation(description: "Second film requests its full detail image")
        BrowseLayoutURLProtocol.handler = { request in
            var reply = fixture.server.reply(to: request)
            if let url = request.url, url.path.hasPrefix("/Items/" + second.id + "/Images/Backdrop"),
               URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(
                URLQueryItem(name: "MaxWidth", value: String(MediaArtworkRole.detailBackdrop.maximumWidth))) == true {
                reply.deliveryQueue = pending
                requested.fulfill()
            }
            return reply
        }
        model.searchTerm = first.name
        model.navigate(to: "searchServer")
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1000, height: 640), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settleNavigationChange(view)
        let content = try XCTUnwrap(frames["content"])
        func surfaces() throws -> (sidebar: NSColor, body: NSColor) {
            (try sampleBackgroundColor(view), try sampleBackgroundColor(view, x: content.minX + 3))
        }
        func contentGradient() throws -> [NSColor] {
            // This strip sits inside the detail pane, clear of cards, titles and sidebar chrome.
            try [0.15, 0.45, 0.94].map {
                try sampleBackgroundColor(view, x: content.minX + 3, yFraction: $0)
            }
        }
        func assertPalette(blue: Bool, _ state: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let colors = try surfaces()
            for (area, color) in [("sidebar", colors.sidebar), ("content", colors.body)] {
                let difference = color.redComponent - color.blueComponent
                XCTAssertGreaterThan(blue ? -difference : difference, 0.08, "\(state), \(area): \(color)", file: file, line: line)
            }
        }
        let neutral = try surfaces()
        let originalCanvas = try contentGradient()[2]
        model.showDetail(first)
        try await waitUntil("The first opened film colors the window red") {
            guard let sidebar = try? self.sampleBackgroundColor(view) else { return false }
            return sidebar.redComponent > sidebar.blueComponent + 0.08
        }
        let redSidebar = try sampleBackgroundColor(view)
        model.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.page, "searchServer")
        try assertPalette(blue: false, "Back in search")
        let searchGradient = try contentGradient()
        XCTAssertGreaterThan(searchGradient[0].redComponent, searchGradient[1].redComponent + 0.10)
        XCTAssertGreaterThan(searchGradient[1].redComponent, searchGradient[2].redComponent + 0.10)
        assertSameColor(searchGradient[2], originalCanvas, "Search fades the ambient image into its neutral canvas")
        assertSameColor(try surfaces().sidebar, redSidebar, "Going back to search preserves the exact sidebar field")
        model.navigate(to: "library")
        try await settleNavigationChange(view)
        try assertPalette(blue: false, "Browsing another grid")
        for (library, search) in zip(try contentGradient(), searchGradient) {
            assertSameColor(library, search, "Search and library paint the same background at the same window coordinates")
        }
        let card = detailArtworkMovie(id: "green-thumbnail", hasBackdrop: false, hasPoster: true)
        let thumbnail = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: card))
        fixture.server.configureArtwork(try solidArtwork(.green), itemID: thumbnail.id, delay: 0, type: .primary)
        model.items = [thumbnail, first, second]
        try await waitUntil("A different film's green grid image is requested without opening its detail") {
            fixture.server.artworkRequestCount(.primary, itemID: thumbnail.id) > 0
        }
        try await settle(view)
        try assertPalette(blue: false, "After the library paints an unopened green poster")
        fixture.server.configureResume(count: 0, delay: 0.7)
        model.refreshFromToolbar()
        try await settle(view)
        XCTAssertTrue(model.isToolbarRefreshing)
        try assertPalette(blue: false, "While the library refresh skeleton is visible")
        try await waitUntil("The library refresh is complete") { !model.isToolbarRefreshing }
        model.showDetail(second)
        await fulfillment(of: [requested], timeout: 5)
        try await settle(view)
        try assertPalette(blue: false, "While the second film's only artwork is pending")
        pending.resume()
        released = true
        try await waitUntil("The second film's blue image has reached the sidebar") {
            guard let sidebar = try? self.sampleBackgroundColor(view) else { return false }
            return sidebar.blueComponent > sidebar.redComponent + 0.08
        }
        model.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "library")
        try assertPalette(blue: true, "After the second film replaces red")
        model.navigate(to: "searchServer")
        try await settleNavigationChange(view)
        try assertPalette(blue: true, "Returning to search again")
        let allowed = model.libraries
        XCTAssertFalse(allowed.isEmpty)
        model.navigate(to: "library")
        model.libraries = []
        try await settleNavigationChange(view)
        model.libraries = allowed
        try await settleNavigationChange(view)
        assertSameColor(try surfaces().sidebar, neutral.sidebar, "Restoring library access must not resurrect revoked colors")
        model.showDetail(first)
        try await waitUntil("A fresh authorized visit colors the sidebar again") {
            guard let sidebar = try? self.sampleBackgroundColor(view) else { return false }
            return sidebar.redComponent > sidebar.blueComponent + 0.08
        }
        model.goBackFromDetail()
        try await settle(view)
        model.saved.connections[0].userID = "replacement"
        try await settleNavigationChange(view)
        let afterAccountChange = try surfaces()
        assertSameColor(afterAccountChange.sidebar, neutral.sidebar, "The replacement account starts with a neutral sidebar")
        assertSameColor(afterAccountChange.body, neutral.body, "The replacement account starts with a neutral main pane")
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
    }

    @MainActor
    func testRepeatedHomeArtworkDeduplicatesOnlyTheCurrentBanner() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.refresh()
        try await waitUntil("The authorized home catalog is ready") { model.homeRecommendations.count >= 2 }
        let scope = try XCTUnwrap(HomeArtworkScope(model: model))
        var home = model.homeRecommendations[0]
        home.backdropImageTags = ["displayed-backdrop"]
        home.imageTags["Thumb"] = "unused-first-tag"
        func report(_ candidate: MediaItem, color: NSColor) throws -> HomeArtworkSnapshot {
            let key = MediaPoster.requestKey(model: model, item: candidate, role: .landscape,
                                             requestWidth: 1600, libraryID: scope.libraryID)
            return try XCTUnwrap(HomeArtworkSnapshot.make(scope: scope, itemID: candidate.id, requestKey: key,
                loadedKey: key, image: NSImage(data: solidArtwork(color)), accessRevision: model.windowArtworkRevision))
        }
        let original = try report(home, color: .red)
        model.acceptHomeWindowPalette(original)
        home.imageTags["Thumb"] = "unused-second-tag"
        let sameBackdrop = try report(home, color: .red)
        XCTAssertNotEqual(sameBackdrop.requestKey, original.requestKey)
        model.acceptHomeWindowPalette(sameBackdrop)
        XCTAssertTrue(model.windowColorField === original.blurredBackground, "Changing the unused Thumb leaves the displayed Backdrop identical")

        let detail = model.homeRecommendations[1]
        model.detail = detail
        let detailColor = try report(detail, color: .blue).blurredBackground
        model.acceptWindowPalette(.init(scope: scope, accessRevision: model.windowArtworkRevision,
                                        itemID: detail.id, field: detailColor))
        model.acceptHomeWindowPalette(sameBackdrop)
        XCTAssertTrue(model.windowColorField === detailColor, "A hidden recommendation cannot reclaim the detail")
        model.detail = nil
        model.acceptHomeWindowPalette(sameBackdrop)
        XCTAssertTrue(model.windowColorField === sameBackdrop.blurredBackground, "The visible banner must reclaim the window on return")

        let newBackdrop = try report(home, color: .green)
        XCTAssertEqual(newBackdrop.requestKey, sameBackdrop.requestKey)
        model.acceptHomeWindowPalette(newBackdrop)
        XCTAssertTrue(model.windowColorField === newBackdrop.blurredBackground, "A genuinely different decoded Backdrop supersedes the previous color")
        await model.shutdown()
    }

    @MainActor
    func testHomeSidebarIgnoresOffscreenRecommendationUntilScrolledIntoView() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        fixture.server.configureResume(count: 4, delay: 0)
        func serve(_ id: String, _ color: NSColor) throws {
            fixture.server.configureArtwork(try solidArtwork(color), itemID: id, delay: 0)
            let item = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            BrowseLayoutURLProtocol.handler = { request in
                if request.url?.path == "/Users/fixture-user/Items" {
                    return .init(body: ["Items": [item], "TotalRecordCount": 1])
                }
                return fixture.server.reply(to: request)
            }
        }
        try serve("visible-white", .white)
        var banner: HomeArtworkSnapshot?
        let host = makeHost(model: model, size: CGSize(width: 930, height: 580), artworkReport: { banner = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        model.refresh()
        try await waitUntil("White is visible and accepted") {
            guard model.homeContentReady, model.windowPalette?.itemID == "visible-white",
                  let color = try? self.sampleBackgroundColor(view) else { return false }
            return color.redComponent > 0.68
        }
        let white = try sampleBackgroundColor(view)
        let hero = try XCTUnwrap(heroInput(in: view))
        let scroll = try XCTUnwrap(hero.enclosingScrollView)
        func scrollTo(_ y: CGFloat) {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        }
        scrollTo(hero.bounds.height + 16)
        try await waitUntil("The recommendation is above the viewport") { banner == nil }
        try serve("offscreen-blue", .blue)
        model.refreshFromToolbar()
        try await waitUntil("The replacement downloaded while the carousel was offscreen") {
            !model.isToolbarRefreshing && fixture.server.completedHeroArtworkIDs.contains("offscreen-blue")
        }
        try await settleNavigationChange(view)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, hero.bounds.height)
        XCTAssertNil(banner)
        XCTAssertEqual(model.windowPalette?.itemID, "visible-white")
        assertSameColor(try sampleBackgroundColor(view), white, "An offscreen image cannot repaint the sidebar")
        model.navigate(to: "searchServer")
        try await settleNavigationChange(view)
        assertSameColor(try sampleBackgroundColor(view), white, "Search retains the last visible image")
        model.navigateBack()
        try await settleNavigationChange(view)
        scrollTo(0)
        try await waitUntil("The visible blue banner can now recolour the sidebar") {
            guard banner?.itemID == "offscreen-blue", model.windowPalette?.itemID == banner?.itemID,
                  let color = try? self.sampleBackgroundColor(view) else { return false }
            return color.blueComponent > color.redComponent + 0.15
        }
    }

    @MainActor
    func testRefreshingHomeWaitsForTheRecommendationToBecomeVisibleBeforeTakingItsColor() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let red = detailArtworkMovie(id: "before-refresh", hasBackdrop: true, hasPoster: false)
        let blue = detailArtworkMovie(id: "during-refresh", hasBackdrop: true, hasPoster: false)
        let green = detailArtworkMovie(id: "opened-film", hasBackdrop: true, hasPoster: false)
        fixture.server.configureArtwork(try solidArtwork(.green), itemID: "opened-film", delay: 0)
        fixture.server.configureArtwork(try solidArtwork(.red), itemID: "before-refresh", delay: 0)
        fixture.server.configureArtwork(try solidArtwork(.blue), itemID: "during-refresh", delay: 0)
        func catalog(_ item: [String: Any]) -> BrowseLayoutURLProtocol.Reply {
            .init(body: ["Items": [item], "TotalRecordCount": 1])
        }
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items" { return catalog(red) }
            if request.url?.path == "/Users/fixture-user/Items/opened-film" { return .init(body: green) }
            return fixture.server.reply(to: request)
        }
        var banner: HomeArtworkSnapshot?
        let host = makeHost(model: model, size: CGSize(width: 1000, height: 640), artworkReport: { banner = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        model.refresh()
        try await waitUntil("The red banner is visible") {
            guard model.homeContentReady, model.windowPalette?.itemID == "before-refresh",
                  let tint = try? self.sampleBackgroundColor(view) else { return false }
            return tint.redComponent > tint.blueComponent + 0.03
        }
        let redColor = try sampleBackgroundColor(view)
        model.navigate(to: "searchServer")
        try await settleNavigationChange(view)
        assertSameColor(try sampleBackgroundColor(view), redColor, "Search starts with the visible red recommendation")
        let greenFilm = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: green))
        model.showDetail(greenFilm)
        try await waitUntil("The opened film replaces the home color with green") {
            model.windowPalette?.itemID == greenFilm.id
        }
        let filmColor = try sampleBackgroundColor(view)
        XCTAssertGreaterThan(filmColor.greenComponent, filmColor.redComponent + 0.08)
        model.navigateBack()
        try await settleNavigationChange(view)
        assertSameColor(try sampleBackgroundColor(view), filmColor, "Returning to search retains the opened film")
        model.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "home")
        XCTAssertEqual(banner?.itemID, "before-refresh")
        try await waitUntil("The visible red banner reclaims the sidebar after search") {
            guard let tint = try? self.sampleBackgroundColor(view) else { return false }
            return abs(tint.redComponent - redColor.redComponent) < 0.01
        }
        assertSameColor(try sampleBackgroundColor(view), redColor, "Returning to the same visible banner reclaims its red color")
        let redField = try XCTUnwrap(model.windowColorField)

        let resume = DispatchQueue(label: "hold-home-refresh-cover")
        resume.suspend()
        var released = false
        defer { if !released { resume.resume() } }
        let downloaded = expectation(description: "The replacement artwork arrives behind the refresh cover")
        fixture.server.configureResume(count: 0, delay: 0, deliveryQueue: resume)
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items" { return catalog(blue) }
            var reply = fixture.server.reply(to: request)
            if request.url?.path.hasPrefix("/Items/during-refresh/Images/Backdrop") == true {
                reply.didComplete = { downloaded.fulfill() }
            }
            return reply
        }
        model.refreshFromToolbar()
        await fulfillment(of: [downloaded], timeout: 5)
        try await settle(view)
        XCTAssertTrue(model.isToolbarRefreshing)
        XCTAssertNil(banner, "A covered recommendation must not publish artwork")
        XCTAssertTrue(model.windowColorField === redField)
        assertSameColor(try sampleBackgroundColor(view), redColor, "The refresh cover retains the last visible banner's red")
        resume.resume()
        released = true
        try await waitUntil("Ending the cover exposes the already loaded blue recommendation") {
            !model.isToolbarRefreshing && banner?.itemID == "during-refresh" && model.windowPalette?.itemID == "during-refresh"
        }
        model.navigate(to: "library")
        try await settleNavigationChange(view)
        // Navigation settles before the 620 ms poster dissolve finishes. At
        // this point both channels must already be moving away from red,
        // even when the new pale blue has not yet become dominant.
        let moving = try sampleBackgroundColor(view)
        XCTAssertLessThan(moving.redComponent, redColor.redComponent - 0.05)
        XCTAssertGreaterThan(moving.blueComponent, redColor.blueComponent + 0.05)
        try await assertBlueLibrarySidebar(view, model: model, itemID: "during-refresh")
        await model.shutdown()
    }

    @MainActor
    func testHomePaletteAcceptsTheNextVisibleRecommendationAndRejectsStaleAccess() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.refresh()
        try await waitUntil("The home recommendations belong to the current catalog") { model.homeRecommendations.count >= 3 }
        let scope = try XCTUnwrap(HomeArtworkScope(model: model))
        func snapshot(_ item: MediaItem, _ color: NSColor, tag: String = "original") throws -> HomeArtworkSnapshot {
            let key = "\(item.id)|\(tag)"
            return try XCTUnwrap(HomeArtworkSnapshot.make(scope: scope, itemID: item.id, requestKey: key,
                loadedKey: key, image: NSImage(data: solidArtwork(color)), accessRevision: model.windowArtworkRevision))
        }
        let recommendations = model.homeRecommendations
        let first = try snapshot(recommendations[0], .red)
        let lastVisible = try snapshot(recommendations[1], .green)
        let delayed = try snapshot(recommendations[2], .blue)
        model.acceptHomeWindowPalette(first)
        XCTAssertTrue(model.windowColorField === first.blurredBackground)
        model.acceptHomeWindowPalette(lastVisible)
        XCTAssertTrue(model.windowColorField === lastVisible.blurredBackground)
        model.navigate(to: "searchServer")
        model.acceptHomeWindowPalette(delayed)
        XCTAssertTrue(model.windowColorField === lastVisible.blurredBackground, "An offscreen carousel response cannot recolor search")
        model.navigateBack()
        XCTAssertEqual(model.page, "home")
        try await waitUntil("The live home catalog is authorized before simulating revocation") {
            model.homeContentReady && model.catalogComplete
        }
        let repeated = try snapshot(recommendations[1], .green)
        model.acceptHomeWindowPalette(repeated)
        XCTAssertTrue(model.windowColorField === lastVisible.blurredBackground, "Republishing the same artwork keeps the previous field")
        model.detail = recommendations[0]
        model.acceptWindowPalette(.init(scope: scope, accessRevision: model.windowArtworkRevision,
                                        itemID: recommendations[0].id, field: first.blurredBackground))
        model.detail = nil
        model.acceptHomeWindowPalette(repeated)
        XCTAssertTrue(model.windowColorField === repeated.blurredBackground, "Returning to the same recommendation restores its color")

        var motion = HomeCarouselMotion()
        motion.reset(to: lastVisible.itemID)
        motion.request(id: delayed.itemID, direction: 1, animated: false)
        XCTAssertTrue(model.windowColorField === repeated.blurredBackground, "Switching to a recommendation with no ready artwork keeps the last visible color")
        motion.request(id: lastVisible.itemID, direction: -1, animated: false)
        var reselected = repeated
        reselected.selectionID = try XCTUnwrap(motion.selectionID)
        model.acceptHomeWindowPalette(reselected)
        XCTAssertTrue(model.windowColorField === reselected.blurredBackground, "A deliberate reselection of a cached recommendation updates the window")
        model.acceptHomeWindowPalette(delayed)
        XCTAssertTrue(model.windowColorField === delayed.blurredBackground, "A newly visible recommendation replaces the carried green color")
        let replacement = try snapshot(recommendations[2], .red, tag: "replacement")
        model.acceptHomeWindowPalette(replacement)
        XCTAssertTrue(model.windowColorField === replacement.blurredBackground, "A new image for the same title can update the color")
        let allowed = model.libraries
        model.libraries = []
        XCTAssertNil(model.windowColorField)
        model.libraries = allowed
        model.acceptHomeWindowPalette(delayed)
        XCTAssertNil(model.windowColorField, "Renewing access cannot revive a recommendation from before revocation")
        let renewed = try snapshot(recommendations[2], .blue)
        model.acceptHomeWindowPalette(renewed)
        XCTAssertTrue(model.windowColorField === renewed.blurredBackground, "A fresh authorized image can seed a new color")
        model.navigate(to: "searchServer")
        for mode in [(true, false), (false, true)] {
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: model, size: NSSize(width: 1000, height: 640),
                                sidebarReport: { frames = $0 }, accessibility: mode)
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            try await settleNavigationChange(view)
            let contentX = try XCTUnwrap(frames["content"]).minX + 3
            let sidebar = try sampleBackgroundColor(view)
            let content = try sampleBackgroundColor(view, x: contentX)
            XCTAssertLessThan(abs(sidebar.blueComponent - sidebar.redComponent), 0.08,
                              "The accessible sidebar must stay neutral even with a retained blue home color")
            XCTAssertLessThan(abs(content.blueComponent - content.redComponent), 0.08,
                              "The accessible search background must stay neutral too")
            XCTAssertTrue(model.windowColorField === renewed.blurredBackground)
        }
        await model.shutdown()
    }

    @MainActor
    func testDelayedInitialRecommendationReclaimsPaletteOnlyWhenVisible() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let a = "delayed-first-banner", b = "detail-before-first-banner", c = "replacement-banner"
        let film = detailArtworkMovie(id: b, hasBackdrop: true, hasPoster: false)
        for (id, color) in [(a, NSColor.red), (b, .green), (c, .blue)] {
            fixture.server.configureArtwork(try solidArtwork(color), itemID: id, delay: 0)
        }
        let firstResponse = DispatchQueue(label: "first-banner-image")
        let nextResponse = DispatchQueue(label: "next-banner-image")
        firstResponse.suspend()
        nextResponse.suspend()
        var firstReleased = false, nextReleased = false
        defer {
            if !firstReleased { firstResponse.resume() }
            if !nextReleased { nextResponse.resume() }
        }
        func serveRecommendation(_ id: String, imageQueue: DispatchQueue) {
            let item = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            BrowseLayoutURLProtocol.handler = { request in
                let path = request.url?.path
                if path == "/Users/fixture-user/Items" { return .init(body: ["Items": [item], "TotalRecordCount": 1]) }
                if path == "/Users/fixture-user/Items/" + b { return .init(body: film) }
                var reply = fixture.server.reply(to: request)
                if path?.hasPrefix("/Items/" + id + "/Images/Backdrop") == true { reply.deliveryQueue = imageQueue }
                return reply
            }
        }
        serveRecommendation(a, imageQueue: firstResponse)
        let host = makeHost(model: model, size: NSSize(width: 1000, height: 640))
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        model.refresh()
        try await waitUntil("A is presented on home while its image is still loading") {
            model.homeContentReady && model.homeRecommendations.first?.id == a && fixture.server.heroArtworkRequestsByItem[a] == 1
        }
        try await settle(view)
        XCTAssertNil(model.windowPalette)
        model.navigate(to: "searchServer")
        try await settleNavigationChange(view)
        model.showDetail(try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: film)))
        try await waitUntil("B provides the first usable window background") { model.windowPalette?.itemID == b }
        firstResponse.resume()
        firstReleased = true
        try await waitUntil("A finishes downloading while the detail for B is open") {
            fixture.server.completedHeroArtworkIDs.contains(a)
        }
        let backdropB = try XCTUnwrap(model.windowColorField)
        model.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "searchServer")
        XCTAssertTrue(model.windowColorField === backdropB)
        model.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "home")
        XCTAssertEqual(model.homeRecommendations.first?.id, a)
        XCTAssertEqual(model.windowPalette?.itemID, a, "A can take over only once the loaded poster becomes visible")
        let backdropA = try XCTUnwrap(model.windowColorField)
        XCTAssertFalse(backdropA === backdropB)

        serveRecommendation(c, imageQueue: nextResponse)
        model.refreshFromToolbar()
        try await waitUntil("Home switches to C before the replacement image is ready") {
            !model.isToolbarRefreshing && model.homeRecommendations.first?.id == c && fixture.server.heroArtworkRequestsByItem[c] == 1
        }
        XCTAssertTrue(model.windowColorField === backdropA, "C is selected but has no prepared background yet")
        nextResponse.resume()
        nextReleased = true
        try await waitUntil("The new recommendation replaces A with its prepared background") {
            model.windowPalette?.itemID == c
        }
        model.navigate(to: "library")
        try await settleNavigationChange(view)
        try await assertBlueLibrarySidebar(view, model: model, itemID: c)
        await model.shutdown()
    }

    @MainActor
    private func assertBlueLibrarySidebar(_ view: NSView, model: ApplicationModel, itemID: String) async throws {
        // A 280 ms navigation settle can land in the middle of a poster fade.
        // Require the actual blue endpoint and the exact source on the library.
        try await waitUntil("The library finishes inheriting the visible blue poster") {
            guard model.page == "library", model.windowPalette?.itemID == itemID,
                  let tint = try? self.sampleBackgroundColor(view) else { return false }
            return tint.blueComponent > tint.redComponent + 0.39
        }
        let carried = try sampleBackgroundColor(view)
        XCTAssertEqual(carried.redComponent, 0.58, accuracy: 0.035)
        XCTAssertEqual(carried.blueComponent, 1, accuracy: 0.035)
    }

    @MainActor
    func testHeroPreviewTransfersOwnershipWithoutRedrawingUntilThePixelsChange() async throws {
        @MainActor final class Changes {
            var owners = 0
            var redraws = 0
        }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.refresh()
        try await waitUntil("A current recommendation is available") {
            model.homeContentReady && !model.homeRecommendations.isEmpty
        }
        let item = try XCTUnwrap(model.homeRecommendations.first)
        let scope = try XCTUnwrap(HomeArtworkScope(model: model))
        let source = try XCTUnwrap(item.artworkSources(for: .detailBackdrop).first)
        let image = try XCTUnwrap(NSImage(data: solidArtwork(.blue)))
        let entry = PosterCache.Entry(image: image, source: source)
        let snapshot = try XCTUnwrap(entry.heroSnapshot(scope: scope, itemID: item.id,
            requestKey: "visible", accessRevision: model.windowArtworkRevision))
        withExtendedLifetime(entry) { model.acceptHomeWindowPalette(snapshot) }
        let home = try XCTUnwrap(model.windowPalette)
        XCTAssertEqual(home.source, .recommendation)
        XCTAssertNotNil(home.sidebarField)
        XCTAssertEqual(home.sidebarSource, source)
        model.showDetail(item, fromHero: true)
        let changes = Changes()
        withObservationTracking {
            XCTAssertEqual(model.windowPalette, home)
        } onChange: {
            MainActor.assumeIsolated { changes.owners += 1 }
        }
        withObservationTracking {
            XCTAssertEqual(model.visibleWindowPalette, home)
        } onChange: {
            MainActor.assumeIsolated { changes.redraws += 1 }
        }
        let stale = WindowArtworkPalette(scope: scope, accessRevision: UUID(), itemID: item.id,
            field: home.field, sidebarField: home.sidebarField, sidebarSource: source, isPreview: true)
        model.acceptWindowPalette(stale)
        XCTAssertEqual(model.windowPalette, home)
        XCTAssertEqual(changes.owners, 0)
        var preview = home
        preview.source = .detail
        preview.isPreview = true
        model.acceptWindowPalette(preview)
        XCTAssertEqual(model.windowPalette, preview)
        XCTAssertEqual(changes.owners, 1)
        XCTAssertEqual(changes.redraws, 0)

        // The same item, source and request key can still yield new pixels.
        let upgraded = try XCTUnwrap(HomeArtworkSnapshot.make(scope: scope, itemID: item.id,
            requestKey: "visible", loadedKey: "visible", image: NSImage(data: solidArtwork(.red)),
            accessRevision: model.windowArtworkRevision))
        let hd = WindowArtworkPalette(scope: scope, accessRevision: model.windowArtworkRevision,
            itemID: item.id, field: upgraded.blurredBackground, sidebarField: upgraded.sidebarField,
            sidebarSource: source)
        model.acceptWindowPalette(hd)
        XCTAssertEqual(changes.redraws, 1)
        XCTAssertEqual(model.visibleWindowPalette, hd)
        model.withdrawBackdropPalette(itemID: item.id, source: source)
        XCTAssertNil(model.visibleWindowPalette)
        await model.shutdown()
    }

    @MainActor
    func testWindowPaletteIsCurrentDuringSynchronousSidebarRedraw() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.refresh()
        try await waitUntil("A current recommendation is available") { !model.homeRecommendations.isEmpty }
        let item = try XCTUnwrap(model.homeRecommendations.first)
        let scope = try XCTUnwrap(HomeArtworkScope(model: model))
        let snapshot = try XCTUnwrap(HomeArtworkSnapshot.make(scope: scope, itemID: item.id,
            requestKey: "visible", loadedKey: "visible", image: NSImage(data: solidArtwork(.blue)),
            accessRevision: model.windowArtworkRevision))

        // SwiftUI can read the window again inside the change notification,
        // before an ordinary willSet publisher has actually stored its image.
        let expected = snapshot.itemID
        let redraw = expectation(description: "The sidebar has its own observation")
        withObservationTracking {
            XCTAssertNil(model.windowPalette)
        } onChange: {
            MainActor.assumeIsolated {
                XCTAssertEqual(model.windowPalette?.itemID, expected)
                XCTAssertNotNil(model.windowPalette?.sidebarField)
                redraw.fulfill()
            }
        }
        var broadcasts = 0
        let observer = model.objectWillChange.sink { _ in broadcasts += 1 }
        model.acceptHomeWindowPalette(snapshot)
        observer.cancel()
        XCTAssertEqual(broadcasts, 0, "A palette update must not invalidate all media rows")
        await fulfillment(of: [redraw], timeout: 1)
        await model.shutdown()
    }

    @MainActor
    func testColdLaunchUsesNewHomeArtworkInsteadOfTheLastOpenedFilm() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        var preferences = fixture.model.applicationPreferences
        preferences.showHomeRecommendations = false
        XCTAssertTrue(fixture.model.updateApplicationPreferences(preferences))
        fixture.model.refresh()
        try await waitUntil("The first session has the authorized catalog") { fixture.model.catalogComplete }
        let film = try XCTUnwrap(fixture.model.items.first)
        fixture.server.configureArtwork(try solidArtwork(.red), itemID: film.id, delay: 0)
        let size = NSSize(width: 1000, height: 640)
        let expected: NSColor
        do {
            let host = makeHost(model: fixture.model, size: size)
            defer { host.window.contentViewController = nil; host.window.close() }
            fixture.model.showDetail(film)
            try await waitUntil("The opened film colors the first window") {
                guard let color = try? self.sampleBackgroundColor(host.controller.view) else { return false }
                return color.redComponent > color.blueComponent + 0.08
            }
            expected = try sampleBackgroundColor(host.controller.view)
            fixture.model.navigate(to: "library")
            try await settleNavigationChange(host.controller.view)
            assertSameColor(try sampleBackgroundColor(host.controller.view), expected, "The first library retains the film")
        }
        preferences.showHomeRecommendations = true
        XCTAssertTrue(fixture.model.updateApplicationPreferences(preferences))
        await fixture.model.shutdown()

        // Hold the new session's only recommendation response until its window
        // and catalog are both ready, so the first-frame check is deterministic.
        let newID = "new-home-banner"
        let newFilm = detailArtworkMovie(id: newID, hasBackdrop: true, hasPoster: false)
        fixture.server.configureArtwork(try solidArtwork(.blue), itemID: newID, delay: 0)
        let nextID = "new-detail"
        let listing = detailArtworkMovie(id: nextID, hasBackdrop: false, hasPoster: false)
        let nextDetail = detailArtworkMovie(id: nextID, hasBackdrop: true, hasPoster: false)
        fixture.server.configureArtwork(try solidArtwork(.green), itemID: nextID, delay: 0)
        let pending = DispatchQueue(label: "new-home-banner")
        pending.suspend()
        var released = false
        defer { if !released { pending.resume() } }
        let detailResponse = DispatchQueue(label: "new-detail-image")
        detailResponse.suspend()
        var detailReleased = false
        defer { if !detailReleased { detailResponse.resume() } }
        let detailRequested = expectation(description: "The newly opened film requests its green backdrop")
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items" {
                return .init(body: ["Items": [newFilm, listing], "TotalRecordCount": 2])
            }
            if request.url?.path == "/Users/fixture-user/Items/" + nextID { return .init(body: nextDetail) }
            var reply = fixture.server.reply(to: request)
            if request.url?.path.hasPrefix("/Items/" + newID + "/Images/Backdrop") == true {
                reply.deliveryQueue = pending
            } else if request.url?.path.hasPrefix("/Items/" + nextID + "/Images/Backdrop") == true {
                detailRequested.fulfill()
                reply.deliveryQueue = detailResponse
            }
            return reply
        }

        let cold = makeBrowseModel(storage: fixture.storage, session: fixture.session)
        var banner: HomeArtworkSnapshot?
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: cold, size: size, artworkReport: { banner = $0 }, sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        let neutral = try sampleBackgroundColor(view)
        XCTAssertLessThan(abs(neutral.redComponent - neutral.blueComponent), 0.08)
        cold.refresh()
        try await waitUntil("The new home is waiting for its own blue artwork") {
            cold.catalogComplete && fixture.server.heroArtworkRequestsByItem[newID] != nil
        }
        try await settle(view)
        XCTAssertNil(cold.detail)
        XCTAssertEqual(cold.page, "home")
        XCTAssertNil(banner)
        assertSameColor(try sampleBackgroundColor(view), neutral, "The pending banner must not reveal the previous red")
        pending.resume()
        released = true
        try await waitForInitialSidebar(in: view, model: cold, expectedID: newID, artwork: { banner }) { tint in
            tint.blueComponent > tint.redComponent + 0.03
        }
        XCTAssertGreaterThan(try XCTUnwrap(frames["content"]).minX, 0)
        let blue = try sampleBackgroundColor(view)
        XCTAssertGreaterThan(blue.blueComponent - blue.redComponent, 0.03, "The reopened sidebar follows its new blue banner")
        XCTAssertNotNil(cold.windowColorField)
        XCTAssertNil(cold.detail)
        cold.navigate(to: "searchServer")
        try await settleNavigationChange(view)
        let pane = try XCTUnwrap(frames["content"])
        let contentX = pane.minX + 3
        let blueBody = try sampleBackgroundColor(view, x: contentX)
        let bodyY = pane.maxY - 12
        let blueMargin = try detailEdgeColors(view, pane: pane, y: bodyY).0
        XCTAssertGreaterThan(blueBody.blueComponent - blueBody.redComponent, 0.03)
        assertSameColor(try sampleBackgroundColor(view), blue, "The first search inherits the new home banner")
        cold.navigate(to: "library")
        try await settleNavigationChange(view)
        assertSameColor(try sampleBackgroundColor(view), blue, "The library retains the blue sidebar")
        assertSameColor(try sampleBackgroundColor(view, x: contentX), blueBody, "The library retains the blue content")

        cold.showDetail(try XCTUnwrap(cold.items.first { $0.id == nextID }))
        await fulfillment(of: [detailRequested], timeout: 5)
        try await settle(view)
        assertSameColor(try sampleBackgroundColor(view), blue, "Pending detail artwork retains the home sidebar")
        XCTAssertGreaterThan(bodyY, try XCTUnwrap(frames["detail-cinematic-hero"]).maxY)
        assertSameColor(try detailEdgeColors(view, pane: pane, y: bodyY).0, blueMargin,
                        "The exposed background below the detail header keeps the exact home color")
        assertSameColor(try sampleBackgroundColor(view, x: contentX), blueBody,
                        "The header preserves the inherited color until new art needs a text backing")
        detailResponse.resume()
        detailReleased = true
        try await waitUntil("Only the successful new film turns the sidebar green") {
            guard let color = try? self.sampleBackgroundColor(view) else { return false }
            return color.greenComponent > color.blueComponent + 0.08
        }
        let green = try sampleBackgroundColor(view)
        cold.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertEqual(cold.page, "library")
        assertSameColor(try sampleBackgroundColor(view), green, "The replacement persists on return")
        let greenBody = try sampleBackgroundColor(view, x: contentX)
        XCTAssertGreaterThan(greenBody.greenComponent - greenBody.blueComponent, 0.08)
        XCTAssertEqual(fixture.server.artworkRequestCount(.backdrop, itemID: film.id), 1)
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
        await cold.shutdown()
    }

    @MainActor
    func testAllEpisodesKeepsSeriesArtworkWhileItsHeaderIsUnmounted() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.selectedLibraryID = "movies"
        var row = fixture.server.series
        row["BackdropImageTags"] = ["series-wide"]
        let item = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        fixture.server.configureArtwork(try twoToneDetailArtwork(portrait: false), itemID: item.id, delay: 0)
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items/" + item.id { return .init(body: row) }
            return fixture.server.reply(to: request)
        }
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 960, height: 620), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.showDetail(item)
        try await waitUntil("The normal series preview has ready episodes") { !model.seriesLoading && !model.episodes.isEmpty }
        try await settle(host.controller.view)
        let pane = try XCTUnwrap(frames["content"])
        XCTAssertNotNil(frames["detail-cinematic-hero"])
        assertDetailHasBothHues(try detailEdgeColors(host.controller.view, pane: pane, y: pane.height - 75))
        model.showAllEpisodes()
        try await settle(host.controller.view)
        XCTAssertTrue(model.seriesPresentation.showsAll)
        XCTAssertNil(frames["detail-cinematic-hero"])
        assertDetailHasBothHues(try detailEdgeColors(host.controller.view, pane: pane, y: pane.height - 75))
        model.goBackFromDetail()
        try await settle(host.controller.view)
        XCTAssertEqual(model.detail?.id, item.id)
        XCTAssertFalse(model.seriesPresentation.showsAll)
        XCTAssertNotNil(frames["detail-cinematic-hero"])
        assertDetailHasBothHues(try detailEdgeColors(host.controller.view, pane: pane, y: pane.height - 75))
        XCTAssertEqual(fixture.server.artworkRequestCount(.backdrop, itemID: item.id), 1)
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
    }

    @MainActor
    func testDetailSidebarUsesNeutralSurfaceForAccessibilityEvenWithLoadedPoster() async throws {
        for (reducedTransparency, increasedContrast, fromHero) in [
            (true, false, false), (false, true, false), (true, false, true), (false, true, true)
        ] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            model.selectedLibraryID = "movies"
            let row = detailArtworkMovie(id: "accessible-poster", hasBackdrop: true, hasPoster: true)
            let film = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
            fixture.server.configureArtwork(try solidArtwork(.red), itemID: film.id, delay: 0, type: .primary)
            BrowseLayoutURLProtocol.handler = { request in
                if request.url?.path == "/Users/fixture-user/Items/" + film.id { return .init(body: row) }
                return fixture.server.reply(to: request)
            }
            let host = makeHost(model: model, size: NSSize(width: 960, height: 620),
                                accessibility: (reducedTransparency, increasedContrast))
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            try await settle(view)
            let neutral = try sampleBackgroundColor(view)
            model.showDetail(film, fromHero: fromHero)
            try await waitUntil("The poster still loads for the accessible compact detail") {
                !model.detailLoading && fixture.server.artworkRequestCount(.primary, itemID: film.id) == 1
            }
            XCTAssertEqual(model.detailFromHero, fromHero)
            XCTAssertEqual(fixture.server.artworkRequestCount(.primary, itemID: film.id, width: 600), 1)
            try await settle(view)
            assertSameColor(try sampleBackgroundColor(view), neutral,
                            "Opaque sidebar for reduced transparency \(reducedTransparency), increased contrast \(increasedContrast)")
            model.goBackFromDetail()
            try await settle(view)
            assertSameColor(try sampleBackgroundColor(view), neutral,
                            "Leaving the film must preserve the opaque accessibility surface")
            XCTAssertEqual(fixture.server.artworkRequestCount(.backdrop, itemID: film.id), 0,
                           "Reduced transparency \(reducedTransparency), increased contrast \(increasedContrast)")
        }
    }

    @MainActor
    func testDetailArtworkLegibilityAndAccessibilityFallbacks() throws {
        let light = try DetailArtworkAppearance.make(from: XCTUnwrap(NSImage(data: twoToneDetailArtwork(portrait: false))))
        let dark = try DetailArtworkAppearance.make(from: XCTUnwrap(NSImage(data: solidArtwork(.blue))))
        let transparent = try DetailArtworkAppearance.make(from: XCTUnwrap(NSImage(data: solidArtwork(.clear))))
        XCTAssertTrue(light.isLight)
        XCTAssertFalse(dark.isLight)
        XCTAssertTrue(dark.hasArtwork)
        XCTAssertFalse(transparent.hasArtwork)
        for appearance in [light, dark] {
            let field = try XCTUnwrap(appearance.colorField?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let pixels = try sRGBPixels(NSBitmapImageRep(cgImage: field))
            let label = try XCTUnwrap(NSColor(appearance.secondaryText).usingColorSpace(.sRGB))
            for index in stride(from: 0, to: pixels.count, by: 4) {
                let point = SeatChromeRGB(red: Double(pixels[index]) / 255, green: Double(pixels[index + 1]) / 255,
                                             blue: Double(pixels[index + 2]) / 255)
                let a = label.alphaComponent
                let ink = SeatChromeRGB(red: label.redComponent * a + point.red * (1 - a),
                                           green: label.greenComponent * a + point.green * (1 - a),
                                           blue: label.blueComponent * a + point.blue * (1 - a))
                let ratio = (max(point.relativeLuminance, ink.relativeLuminance) + 0.05) /
                    (min(point.relativeLuminance, ink.relativeLuminance) + 0.05)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "Secondary text must be readable across the whole field")
            }
            let opaque = HomeAtmospherePolicy(reduceTransparency: true, increasedContrast: false, reduceMotion: false)
            let contrast = HomeAtmospherePolicy(reduceTransparency: false, increasedContrast: true, reduceMotion: false)
            let still = HomeAtmospherePolicy(reduceTransparency: false, increasedContrast: false, reduceMotion: true)
            XCTAssertEqual(appearance.applying(opaque), .neutral)
            XCTAssertEqual(appearance.applying(contrast), .neutral)
            XCTAssertEqual(appearance.applying(still), appearance)
        }
    }

    private func detailArtworkMovie(id: String, hasBackdrop: Bool, hasPoster: Bool) -> [String: Any] {
        var row: [String: Any] = [
            "Id": id, "Name": "色彩验收", "Type": "Movie", "ProductionYear": 2026,
            "Overview": "用于详情下半区和滚动的合成样本。",
            "People": [["Name": "一位演员", "Role": "角色", "Type": "Actor"]],
            "MediaStreams": [["Type": "Video", "DisplayTitle": "1080p", "Codec": "H264",
                              "Profile": "Main", "Width": 1920, "Height": 1080, "BitDepth": 8, "Index": 0]]
        ]
        if hasBackdrop { row["BackdropImageTags"] = ["wide"] }
        if hasPoster { row["ImageTags"] = ["Primary": "poster"] }
        return row
    }

    @MainActor
    private func twoToneDetailArtwork(portrait: Bool) throws -> Data {
        let width = portrait ? 160 : 320, height = portrait ? 240 : 180
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor(srgbRed: 0.25, green: 0.72, blue: 1, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: width / 2, height: height).fill()
        NSColor(srgbRed: 1, green: 0.55, blue: 0.70, alpha: 1).setFill()
        NSRect(x: width / 2, y: 0, width: width / 2, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    @MainActor
    private func detailEdgeColors(_ view: NSView, pane: CGRect, y: CGFloat) throws -> (NSColor, NSColor) {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // Both points are in the content margin, outside all labels and cards.
        let left = try renderedColor(bitmap, at: CGPoint(x: pane.minX + 18, y: y), viewSize: view.bounds.size)
        let right = try renderedColor(bitmap, at: CGPoint(x: pane.maxX - 23, y: y), viewSize: view.bounds.size)
        return (left, right)
    }

    private func assertDetailHasBothHues(_ colors: (NSColor, NSColor), file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(colors.0.blueComponent - colors.0.redComponent, 0.13,
                             "The left edge should retain the blue part of the artwork: \(colors.0)", file: file, line: line)
        XCTAssertGreaterThan(colors.1.redComponent - colors.1.greenComponent, 0.13,
                             "The right edge should retain the pink part of the artwork: \(colors.1)", file: file, line: line)
    }

    @MainActor
    private func solidArtwork(_ color: NSColor, oppositePatch: NSColor? = nil, topBand: NSColor? = nil,
                              topBandX: Range<Int> = 0..<320) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 180,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        color.setFill(); NSRect(x: 0, y: 0, width: 320, height: 180).fill()
        if let topBand {
            topBand.setFill()
            NSRect(x: topBandX.lowerBound, y: 144, width: topBandX.count, height: 36).fill()
        }
        if let oppositePatch {
            oppositePatch.setFill()
            NSRect(x: 135, y: 0, width: 115, height: 58).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    @MainActor
    private func snapshotColor(_ artwork: HomeArtworkSnapshot) throws -> NSColor {
        let image = try XCTUnwrap(artwork.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bitmap = NSBitmapImageRep(cgImage: image)
        return try renderedColor(bitmap, at: CGPoint(x: 0.5, y: 0.5), viewSize: NSSize(width: 1, height: 1))
    }

    @MainActor
    private func waitForInitialSidebar(in view: NSView, model: ApplicationModel, expectedID: String? = nil,
                                       artwork: @escaping @MainActor () -> HomeArtworkSnapshot?,
                                       matches: @escaping @MainActor (NSColor) -> Bool) async throws {
        // A banner can report before the window accepts it. Do not cache a
        // bitmap until the window has committed that same visible image.
        try await waitUntil("The current home artwork supplies the window and sidebar") {
            view.layoutSubtreeIfNeeded()
            guard let banner = artwork(), let palette = model.windowPalette else { return false }
            return (expectedID == nil || expectedID == banner.itemID) && banner.itemID == palette.itemID
                && banner.matches(scope: HomeArtworkScope(model: model)) && banner.scope == palette.scope
                && banner.accessRevision == palette.accessRevision && palette.source == .recommendation
                && palette.sidebarField != nil
        }
        try await settleNavigationChange(view)
        try await waitUntil("The sidebar must show the current recommendation before leaving Home") {
            view.layoutSubtreeIfNeeded()
            guard let tint = try? self.sampleBackgroundColor(view) else { return false }
            return matches(tint)
        }
    }

    @MainActor
    private func sampleBackgroundColor(_ view: NSView, x: CGFloat = 4, yFraction: CGFloat = 0.45) throws -> NSColor {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // The outer 4pt strip of the full-height sidebar never contains a row,
        // selection marker, label or separator. Sample the real sidebar surface
        // over the shared atmosphere, without depending on the removed gutter.
        return try renderedColor(bitmap, at: CGPoint(x: x, y: yFraction * view.bounds.height), viewSize: view.bounds.size)
    }

    @MainActor
    func testPrimaryPlaybackLabelStaysLegibleInAnInactiveDarkWindow() async throws {
        _ = NSApplication.shared
        let model = try makeFixture()
        model.detail = model.items[0]
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1220, height: 820), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        XCTAssertFalse(host.window.isKeyWindow)

        var idleFrame: CGRect?
        for disabled in [false, true] {
            model.detailLoading = disabled
            try await settle(host.controller.view)
            let bitmap = try XCTUnwrap(host.controller.view.bitmapImageRepForCachingDisplay(in: host.controller.view.bounds))
            host.controller.view.cacheDisplay(in: host.controller.view.bounds, to: bitmap)
            let play = try XCTUnwrap(frames["detail-primary-play"])
            if let idleFrame {
                XCTAssertEqual(play.minY, idleFrame.minY, accuracy: 1)
                XCTAssertEqual(play.height, idleFrame.height, accuracy: 1)
            } else {
                idleFrame = play
            }
            let contrast = try renderedContrast(bitmap, in: play.insetBy(dx: 9, dy: 5),
                viewSize: host.controller.view.bounds.size, darkGlyphs: true)
            XCTAssertGreaterThan(contrast, disabled ? 1.8 : 4.5,
                                 "The native prominent button must retain a distinguishable label when \(disabled ? "disabled" : "enabled") in an inactive dark window")
            try savePreviewIfRequested(host.controller.view, name: "detail-primary-\(disabled ? "disabled" : "enabled")")
        }
    }

    @MainActor
    func testToolbarControlAppearanceTracksCroppedArtworkAndLeavesSidebarAlone() {
        let band = ToolbarTitleBand(aspect: 1, columns: [true, true, false, false, false, false, false, true])
        let viewport = CGSize(width: 800, height: 540)
        let appearance = ToolbarControlAppearance(band: band, viewport: viewport, paneWidth: 200)
        func ink(_ x: CGFloat, _ fallback: ColorScheme = .light) -> ColorScheme {
            appearance.scheme(in: CGRect(x: x, y: 8, width: 36, height: 36), fallback: fallback)
        }
        XCTAssertEqual(ink(130), .light, "A toggle above the sidebar has a separate backdrop")
        XCTAssertEqual(ink(180), .light)
        XCTAssertEqual(ink(224), .dark)
        XCTAssertEqual(ink(350, .dark), .light)
        XCTAssertEqual(ink(380), .light, "Do not flip an entire control over a small patch")
        XCTAssertEqual(ink(550), .light)
        XCTAssertEqual(ink(952), .dark)

        // The same image coordinates move outside the crop on a narrow pane.
        let wideBand = ToolbarTitleBand(aspect: 8, columns: band.columns)
        let narrow = ToolbarControlAppearance(band: wideBand, viewport: viewport, paneWidth: 200)
        XCTAssertEqual(narrow.scheme(in: CGRect(x: 224, y: 8, width: 36, height: 36), fallback: .light), .light)
    }

    @MainActor
    func testToolbarLabelsRemainLegibleAcrossLocalContrastReversalsAndHistory() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Liquid Glass requires macOS 26") }
        let cases: [(NSColor, NSColor?)] = [(.white, nil), (.white, .black), (.black, .white), (.black, nil)]
        for (color, band) in cases {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = true
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            fixture.server.configureArtwork(try solidArtwork(color, topBand: band))
            var frames: [String: CGRect] = [:]
            var artwork: HomeArtworkSnapshot?
            let size = NSSize(width: 1220, height: 720)
            let host = makeHost(model: model, size: size, artworkReport: { artwork = $0 },
                                sidebarReport: { frames = $0 },
                                accessibility: (reducedTransparency: false, increasedContrast: false))
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            model.refresh()
            try await waitUntil("A light banner behind the entire toolbar") {
                artwork != nil && model.homeContentReady
            }
            try await settle(view)
            let buttons = try XCTUnwrap(tabs(in: view))
            let frame = try XCTUnwrap(frames["toolbar-tabs"])
            let library = try XCTUnwrap(frames["toolbar-library"])
            let go = try XCTUnwrap(frames["toolbar-go"])
            let source = try XCTUnwrap(frames["toolbar-source"])
            let labels = [
                "home": CGRect(x: frame.minX + frame.width / 4 - 14, y: frame.midY - 9, width: 28, height: 18),
                "favorites": CGRect(x: frame.maxX - frame.width / 4 - 14, y: frame.midY - 9, width: 28, height: 18),
                "library": CGRect(x: library.minX + 12, y: library.midY - 9, width: library.width - 40, height: 18),
                "go": CGRect(x: go.midX - 20, y: go.midY - 9, width: 26, height: 18),
                "source": CGRect(x: source.minX + 12, y: source.midY - 9, width: source.width - 40, height: 18)
            ]
            func checkHome(_ phase: String) throws -> [Double] {
                XCTAssertTrue(tabs(in: view) === buttons)
                XCTAssertEqual(buttons.selectedSegment, 0)
                XCTAssertEqual(frames["toolbar-tabs"], frame)
                let toolbar = NSRect(x: 0, y: 0, width: size.width, height: 52)
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: toolbar))
                view.cacheDisplay(in: toolbar, to: image)
                let fill = try renderedColor(image, at: CGPoint(x: frame.midX, y: frame.midY), viewSize: toolbar.size)
                XCTAssertEqual(fill.brightnessComponent, (band ?? color) == .white ? 1 : 0, accuracy: 0.12)
                let expected: NSAppearance.Name = (band ?? color) == .white ? .aqua : .darkAqua
                XCTAssertEqual(buttons.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
                let server = try XCTUnwrap(sourcePicker(in: view))
                XCTAssertEqual(server.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), expected)
                try assertArtworkToolbarIcons(image, size: toolbar.size, frames: frames, home: true, collapsed: true,
                                              light: expected == .aqua, context: phase)
                // On macOS 27 cacheDisplay excludes the entire selected glass
                // segment, including its title. Check each label in its
                // unselected state on the same picture. The selected lens is
                // checked on the real window using ScreenCaptureKit.
                func sampledText(_ id: String, in rect: CGRect) throws -> [Double] {
                    if (id == "home" || id == "favorites") && expected == .darkAqua {
                        // cacheDisplay omits the window-server's light glass,
                        // leaving black text on the raw black test artwork.
                        // Composite the native unselected glyphs onto the same
                        // system color as the reduced-transparency fallback.
                        // Real glass contrast is verified on the live window.
                        let original = buttons.selectedSegment
                        buttons.selectedSegment = id == "home" ? 1 : 0
                        defer { buttons.selectedSegment = original }
                        let bounds = buttons.bounds
                        let ink = try XCTUnwrap(buttons.bitmapImageRepForCachingDisplay(in: bounds))
                        buttons.cacheDisplay(in: bounds, to: ink)
                        let bitmap = try XCTUnwrap(buttons.bitmapImageRepForCachingDisplay(in: bounds))
                        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap)).cgContext
                        context.concatenate(context.ctm.inverted())
                        let pixels = CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
                        buttons.effectiveAppearance.performAsCurrentDrawingAppearance {
                            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
                            context.fill(pixels)
                        }
                        context.draw(try XCTUnwrap(ink.cgImage), in: pixels)
                        let region = rect.offsetBy(dx: bounds.midX - frame.midX, dy: bounds.midY - frame.midY)
                        return try renderedLuminances(bitmap, in: region, viewSize: bounds.size)
                    }
                    if id == "home", try renderedColor(image, at: CGPoint(x: rect.midX, y: rect.midY),
                                                       viewSize: toolbar.size).alphaComponent == 0 {
                        XCTAssertEqual(buttons.selectedSegment, 0)
                        XCTAssertEqual(buttons.label(forSegment: 0), "首页")
                        buttons.selectedSegment = 1
                        defer { buttons.selectedSegment = 0 }
                        let alternate = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: toolbar))
                        view.cacheDisplay(in: toolbar, to: alternate)
                        return try renderedLuminances(alternate, in: rect, viewSize: toolbar.size)
                    }
                    return try renderedLuminances(image, in: rect, viewSize: toolbar.size)
                }
                for (id, rect) in labels {
                    let levels = try sampledText(id, in: rect)
                    let ratio = (levels[levels.count * 49 / 50] + 0.05) / (levels[levels.count / 50] + 0.05)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(id) \(phase), reversed \(band != nil)")
                }
                return try sampledText("favorites", in: XCTUnwrap(labels["favorites"]))
            }
            let before = try checkHome("initial")
            buttons.selectedSegment = 1
            XCTAssertTrue(buttons.sendAction(buttons.action, to: buttons.target))
            try await settle(view)
            XCTAssertEqual(model.page, "favorites")
            XCTAssertEqual(buttons.selectedSegment, 1)
            XCTAssertTrue(tabs(in: view) === buttons)
            XCTAssertEqual(buttons.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
            model.navigateBack()
            try await settleNavigationChange(view)
            XCTAssertEqual(model.page, "home")
            let after = try checkHome("returned")
            let change = zip(before, after).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(before.count)
            XCTAssertLessThan(change, 0.03, "The unselected label must regain its original ink")
            await model.shutdown()
        }
    }

    // XCTUnwrap can exit the test while a navigation refresh is still
    // queued. Stop the model before closing its synthetic transport.
    @MainActor
    private func scheduleToolbarShutdown(_ model: ApplicationModel, session: URLSession) {
        addTeardownBlock { @MainActor in
            await model.shutdown()
            session.invalidateAndCancel()
            BrowseLayoutURLProtocol.handler = nil
        }
    }

    private func assertLibraryNextToSidebar(_ frames: [String: CGRect],
                                            file: StaticString = #filePath, line: UInt = #line) throws {
        let toggle = try XCTUnwrap(frames["sidebar-toggle"], file: file, line: line)
        let picker = try XCTUnwrap(frames["toolbar-library"], file: file, line: line)
        let pane = try XCTUnwrap(frames["sidebar-pane"], file: file, line: line)
        let tabs = try XCTUnwrap(frames["toolbar-tabs"], file: file, line: line)
        XCTAssertEqual(picker.minX, toggle.maxX + 10, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(picker.midY, toggle.midY, accuracy: 0.5, file: file, line: line)
        XCTAssertGreaterThanOrEqual(min(picker.width, picker.height), 36, file: file, line: line)
        XCTAssertLessThan(picker.maxX, tabs.minX, file: file, line: line)
        if pane.width > 0 {
            XCTAssertLessThanOrEqual(picker.maxX, pane.maxX, file: file, line: line)
        } else {
            let go = try XCTUnwrap(frames["toolbar-go"], file: file, line: line)
            let next = frames["toolbar-source"] ?? go
            XCTAssertGreaterThanOrEqual(next.minX, picker.maxX + 8, file: file, line: line)
            XCTAssertLessThan(go.maxX, tabs.minX, file: file, line: line)
        }
    }

    @MainActor
    func testHomeFavoritesTabsAndTrailingActionsHoldTheirWindowPositions() async throws {
        _ = NSApplication.shared
        // The separate source menu appears at 720 in detail and at 900 on home.
        for (width, collapsed) in [(CGFloat(719), true), (720, true), (899, true), (900, true),
                                  (930, false), (1607, false), (1607, true)] {
            let model = try makeFixture(connectionName: String(repeating: "很长的服务器", count: 9))
            let longTitle = String(repeating: "超长新片库", count: 9)
            model.libraries[0].name = "电影"
            model.libraries[1].name = longTitle
            var preferences = model.applicationPreferences
            preferences.sidebarWidth = 277
            preferences.sidebarCollapsed = collapsed
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: model, size: NSSize(width: width, height: 650), sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            try await settle(view)
            let tabs = try XCTUnwrap(frames["toolbar-tabs"])
            let primaryAction = try XCTUnwrap(frames["toolbar-search"])
            let more = try XCTUnwrap(frames["toolbar-more"])
            XCTAssertNil(frames["toolbar-refresh"])
            XCTAssertEqual(tabs.height, primaryAction.height, accuracy: 0.5)
            XCTAssertEqual(tabs.midX, try XCTUnwrap(frames["content"]).midX, accuracy: 0.5)
            XCTAssertEqual(more.maxX, width - 12, accuracy: 0.5)
            XCTAssertEqual(more.minX, primaryAction.maxX + 8, accuracy: 0.5)
            XCTAssertLessThan(tabs.maxX, primaryAction.minX)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames["sidebar-toggle"]).minX, 93.5)
            func checkAnchors() throws {
                XCTAssertEqual(frames["toolbar-tabs"], tabs, "Width \(width), collapsed \(collapsed), route \(model.page)")
                XCTAssertEqual(frames[model.page == "home" ? "toolbar-search" : "toolbar-refresh"], primaryAction)
                XCTAssertEqual(frames["toolbar-more"], more)
                XCTAssertNil(frames[model.page == "home" ? "toolbar-refresh" : "toolbar-search"])
                XCTAssertNil(frames["toolbar-history"], "Top-level tabs never display history")
                XCTAssertEqual(frames["toolbar-source"] != nil, collapsed && width >= 900)
                if model.page == "home" {
                    try assertLibraryNextToSidebar(frames)
                } else {
                    XCTAssertNil(frames["toolbar-library"])
                }
            }
            try checkAnchors()
            let compact = try XCTUnwrap(frames["toolbar-library"])
            XCTAssertLessThan(compact.width, 145, "Unselected names must not widen the menu")
            model.libraries[0].name = longTitle + "高清"
            try await settle(view)
            try checkAnchors()
            let capped = try XCTUnwrap(frames["toolbar-library"])
            XCTAssertEqual(capped.minX, compact.minX, accuracy: 0.5)
            if collapsed {
                XCTAssertGreaterThan(capped.width, compact.width)
                XCTAssertLessThanOrEqual(capped.width, 240.5)
            }
            model.navigate(to: "favorites")
            try await settle(view)
            XCTAssertEqual(model.page, "favorites")
            try checkAnchors()
            model.navigate(to: "home")
            model.showDetail(try XCTUnwrap(model.items.first))
            try await settle(view)
            XCTAssertEqual(try XCTUnwrap(frames["toolbar-history"]).width, 36, accuracy: 0.5)
            XCTAssertEqual(frames["toolbar-source"] != nil, collapsed && width >= 720)
            XCTAssertNil(frames["toolbar-search"])
            XCTAssertNil(frames["toolbar-tabs"])
            XCTAssertNil(frames["toolbar-library"])
            XCTAssertEqual(frames["toolbar-refresh"], primaryAction)
            XCTAssertEqual(frames["toolbar-more"], more)
            model.navigateBack()
            try await settle(view)
            XCTAssertTrue(model.canNavigateBack && model.canNavigateForward)
            try checkAnchors()
            XCTAssertEqual(frames["toolbar-library"], capped, "History must not squeeze the selected name")
            await model.shutdown()
        }
    }

    @MainActor
    func testHistoryControlsKeepTheirPlaceWhilePlaybackTemporarilyBlocksNavigation() async throws {
        _ = NSApplication.shared
        let model = try makeFixture()
        let movie = try XCTUnwrap(model.items.first)
        var preferences = model.applicationPreferences
        preferences.sidebarCollapsed = true
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        model.navigate(to: "favorites")
        model.navigate(to: "home")
        model.showDetail(movie)
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        let history = try XCTUnwrap(frames["toolbar-history"])
        let title = try XCTUnwrap(frames["toolbar-title"])
        let source = try XCTUnwrap(sourcePicker(in: view))
        model.launchingPlayback = true
        try await settle(view)
        XCTAssertFalse(model.canNavigateBack)
        XCTAssertFalse(source.isEnabled)
        model.navigateBack()
        XCTAssertEqual(model.detail?.id, movie.id)
        XCTAssertEqual(frames["toolbar-history"], history)
        XCTAssertEqual(frames["toolbar-title"], title)
        model.launchingPlayback = false
        try await settle(view)
        XCTAssertTrue(model.canNavigateBack)
        XCTAssertTrue(source.isEnabled)
        XCTAssertEqual(frames["toolbar-history"], history)
        model.navigateBack()
        XCTAssertNil(model.detail)
        try await settle(view)
        XCTAssertTrue(model.canNavigateBack && model.canNavigateForward)
        XCTAssertNil(frames["toolbar-history"])
        let tabs = try XCTUnwrap(frames["toolbar-tabs"])
        try assertLibraryNextToSidebar(frames)
        model.showLogin = true
        try await settle(view)
        XCTAssertFalse(model.canNavigateBack || model.canNavigateForward)
        XCTAssertNil(frames["toolbar-history"])
        XCTAssertEqual(frames["toolbar-tabs"], tabs)
        XCTAssertFalse(source.isEnabled)
        model.showLogin = false
        try await settle(view)
        XCTAssertTrue(model.canNavigateBack && model.canNavigateForward)
        XCTAssertNil(frames["toolbar-history"])
        XCTAssertEqual(frames["toolbar-tabs"], tabs)
        XCTAssertTrue(source.isEnabled)
        model.navigateForward()
        try await settle(view)
        XCTAssertEqual(model.detail?.id, movie.id)
        XCTAssertEqual(frames["toolbar-history"], history)
        XCTAssertEqual(frames["toolbar-title"], title)
        await model.shutdown()
    }

    @MainActor
    func testCompactNavigationToolbarKeepsLongSourceSearchAndRefreshSeparate() async throws {
        _ = NSApplication.shared
        for size in Self.compactAndWideWindows {
            let model = try makeFixture(connectionName: String(repeating: "很长的 NAS 媒体服务器名称", count: 8))
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = true
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            for route in ["home", "favorites", "library", "recent", "detail"] {
                if route == "detail" {
                    model.showDetail(try XCTUnwrap(model.items.first))
                } else {
                    model.navigate(to: route)
                }
                if route == "library" { model.query = "合成" }
                try await settle(host.controller.view)
                let toolbar = try XCTUnwrap(frames["navigation-toolbar"])
                let source = try XCTUnwrap(frames["toolbar-source"])
                let primaryAction = try XCTUnwrap(frames[route == "home" ? "toolbar-search" : "toolbar-refresh"])
                XCTAssertLessThanOrEqual(toolbar.height, 54, "Navigation must stay compact instead of returning to a large glass panel")
                XCTAssertGreaterThanOrEqual(toolbar.height, 44)
                XCTAssertGreaterThan(source.width, 80, "A long source must retain readable space")
                XCTAssertGreaterThanOrEqual(primaryAction.width, 30)
                XCTAssertGreaterThanOrEqual(primaryAction.height, 30)
                for control in [source, primaryAction] {
                    XCTAssertTrue(toolbar.insetBy(dx: -1, dy: -1).contains(control), "Toolbar controls must remain within the actual header")
                }
                XCTAssertLessThanOrEqual(toolbar.maxX, size.width + 0.5)
                XCTAssertEqual(toolbar.minX, 0, accuracy: 0.5)
                XCTAssertEqual(toolbar.minY, 0, accuracy: 0.5)
                XCTAssertEqual(toolbar.maxX, size.width, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(source.minX, try XCTUnwrap(frames["sidebar-toggle"]).maxX + 8)
                let trailing = try XCTUnwrap(frames[route == "library" ? "toolbar-search" : "toolbar-more"])
                XCTAssertNil(frames[route == "home" ? "toolbar-refresh" : route == "library" ? "toolbar-more" : "toolbar-search"])
                XCTAssertEqual(trailing.minX, primaryAction.maxX + 8, accuracy: 0.5)
                if route == "library" {
                    XCTAssertGreaterThan(trailing.width, 80, "The mounted search field must leave room to type")
                } else {
                    XCTAssertEqual(trailing.width, 36, accuracy: 0.5)
                    XCTAssertEqual(trailing.height, 36, accuracy: 0.5)
                }
                XCTAssertTrue(toolbar.insetBy(dx: -1, dy: -1).contains(trailing))
                let go = try XCTUnwrap(frames["toolbar-go"])
                XCTAssertGreaterThanOrEqual(go.minX, source.maxX)
                let tabsVisible = route == "home" || route == "favorites"
                XCTAssertEqual(frames["toolbar-tabs"] != nil, tabsVisible)
                if tabsVisible { XCTAssertEqual(frames["toolbar-tabs"], frames["toolbar-title"]) }
                if let mode = frames["toolbar-display"] {
                    XCTAssertLessThanOrEqual(mode.maxX, primaryAction.minX)
                    XCTAssertGreaterThanOrEqual(mode.minX, try XCTUnwrap(frames["toolbar-title"]).maxX)
                }
                XCTAssertEqual(frames["toolbar-history"] != nil, route == "detail")
                if let history = frames["toolbar-history"] {
                    XCTAssertGreaterThanOrEqual(history.minX, go.maxX)
                    XCTAssertTrue(toolbar.insetBy(dx: -1, dy: -1).contains(history))
                }
                let heading = try XCTUnwrap(frames["toolbar-title"])
                XCTAssertGreaterThanOrEqual(heading.minX, frames["toolbar-history"]?.maxX ?? go.maxX)
                XCTAssertLessThanOrEqual(heading.maxX, primaryAction.minX)
                XCTAssertEqual(frames["toolbar-library"] != nil, route == "home")
                if route == "home" { try assertLibraryNextToSidebar(frames) }
                let rendered = try XCTUnwrap(host.controller.view.bitmapImageRepForCachingDisplay(in: host.controller.view.bounds))
                host.controller.view.cacheDisplay(in: host.controller.view.bounds, to: rendered)
                let title = CGRect(x: source.minX + 14, y: source.midY - 8, width: min(source.width - 28, 100), height: 16)
                XCTAssertGreaterThan(try renderedContrast(rendered, in: title, viewSize: size), 4.5,
                                     "The current source must remain readable without a full-width glass backing")
                assertVerticalScrollDocumentsFit(host.controller.view, route: route)
                try savePreviewIfRequested(host.controller.view, name: "chrome-\(route)-\(Int(size.width))")
            }
            await model.shutdown()
        }
    }

    @MainActor
    func testToolbarShowsBackOnlyOnShelvesAndDetailsWhileCommandsKeepBothDirections() async throws {
        let fixture = makeAPIFixture()
        let model = fixture.model
        scheduleToolbarShutdown(model, session: fixture.session)
        let connection = try XCTUnwrap(model.connection)
        model.saved.applicationPreferences.startupPage = .lastBrowsed
        model.saved.browsingLocations = [BrowsingLocation(connection: connection, page: "library", libraryID: "movies")]
        model.refresh()
        try await waitUntil("Restore the library directly without a previous visit") { model.homeContentReady }
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        try await settle(host.controller.view)
        XCTAssertEqual(model.page, "library")
        XCTAssertFalse(model.canNavigateBack || model.canNavigateForward)
        XCTAssertNil(frames["toolbar-history"])

        for root in ["home", "favorites", "recent"] {
            model.navigate(to: root)
            try await settle(host.controller.view)
            XCTAssertEqual(model.page, root)
            XCTAssertTrue(model.canNavigateBack)
            XCTAssertFalse(model.canNavigateForward)
            XCTAssertNil(frames["toolbar-history"])
        }
        model.navigate(to: "continuing", level: .shelf)
        try await settle(host.controller.view)
        let backOnly = try XCTUnwrap(frames["toolbar-history"])
        XCTAssertEqual(model.page, "continuing")
        XCTAssertEqual(backOnly.width, 36, accuracy: 0.5)
        XCTAssertEqual(backOnly.height, 36, accuracy: 0.5)
        XCTAssertTrue(model.canNavigateBack)
        XCTAssertFalse(model.canNavigateForward)
        model.showDetail(try XCTUnwrap(model.items.first))
        try await settle(host.controller.view)
        XCTAssertNotNil(model.detail)
        XCTAssertEqual(frames["toolbar-history"], backOnly)
        model.navigateBack()
        try await settle(host.controller.view)
        XCTAssertNil(model.detail)
        XCTAssertTrue(model.canNavigateBack && model.canNavigateForward)
        XCTAssertEqual(frames["toolbar-history"], backOnly)
        XCTAssertNotNil(frames["toolbar-more"])
        model.navigateForward()
        try await settle(host.controller.view)
        XCTAssertNotNil(model.detail)
        XCTAssertEqual(frames["toolbar-history"], backOnly)
        model.navigateBack()
        try await settle(host.controller.view)
        XCTAssertEqual(model.page, "continuing")
        XCTAssertNil(model.detail)
        XCTAssertEqual(frames["toolbar-history"], backOnly)
        for tab in ["recent", "favorites", "home"] {
            model.navigateBack()
            try await settle(host.controller.view)
            XCTAssertEqual(model.page, tab)
            XCTAssertTrue(model.canNavigateBack && model.canNavigateForward, "History stays available to navigation commands")
            XCTAssertNil(frames["toolbar-history"])
        }
        model.navigateBack()
        try await settle(host.controller.view)
        XCTAssertEqual(model.page, "library")
        XCTAssertTrue(model.canNavigateForward)
        XCTAssertFalse(model.canNavigateBack)
        XCTAssertNil(frames["toolbar-history"])
    }

    @MainActor
    func testSidebarCollapseAndPreferredWidthKeepRootRoutesWithinSupportedWindows() async throws {
        _ = NSApplication.shared
        for size in Self.compactAndWideWindows {
            let model = try makeFixture(connectionName: String(repeating: "长名称合成媒体服务器", count: 5))
            var preferences = model.applicationPreferences
            preferences.sidebarWidth = 320
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            var anchoredToggle: CGRect?
            for route in ["home", "library", "detail"] {
                if route == "detail" {
                    model.showDetail(try XCTUnwrap(model.items.first))
                } else {
                    model.navigate(to: route)
                }
                for collapsed in [false, true, false] {
                    preferences = model.applicationPreferences
                    preferences.sidebarCollapsed = collapsed
                    XCTAssertTrue(model.updateApplicationPreferences(preferences))
                    try await settleNavigationChange(host.controller.view)
                    let pane = try XCTUnwrap(frames["sidebar-pane"])
                    let content = try XCTUnwrap(frames["content"])
                    let expectedWidth: CGFloat = collapsed ? 0 : (size.width == 930 ? 192 : 320)
                    XCTAssertEqual(pane.width, expectedWidth, accuracy: 0.5, "\(route) must honor the visible pane width")
                    XCTAssertEqual(content.minX, expectedWidth, accuracy: 0.5)
                    XCTAssertEqual(content.maxX, size.width, accuracy: 0.5)
                    XCTAssertGreaterThanOrEqual(content.width, 738 - 0.5)
                    XCTAssertEqual(model.applicationPreferences.sidebarWidth, 320,
                                   "Presentation clamping and collapse must not rewrite the stored preference")
                    let toolbar = try XCTUnwrap(frames["navigation-toolbar"])
                    let toggle = try XCTUnwrap(frames["sidebar-toggle"])
                    let primaryAction = try XCTUnwrap(frames[route == "home" ? "toolbar-search" : "toolbar-refresh"])
                    XCTAssertEqual(toggle.width, 36, accuracy: 0.5)
                    XCTAssertEqual(toggle.height, 36, accuracy: 0.5)
                    XCTAssertTrue(toolbar.insetBy(dx: -0.5, dy: -0.5).contains(toggle))
                    XCTAssertTrue(toolbar.insetBy(dx: -0.5, dy: -0.5).contains(primaryAction))
                    if let anchoredToggle {
                        XCTAssertEqual(toggle, anchoredToggle, "The same window point must toggle the sidebar on every route")
                    } else {
                        anchoredToggle = toggle
                    }
                    if collapsed {
                        let source = try XCTUnwrap(frames["toolbar-source"])
                        XCTAssertTrue(toolbar.insetBy(dx: -0.5, dy: -0.5).contains(source))
                        XCTAssertGreaterThanOrEqual(source.minX, toggle.maxX + 8)
                    } else {
                        XCTAssertNil(frames["toolbar-source"], "The expanded sidebar already identifies the current server")
                    }
                    XCTAssertEqual(frames["toolbar-go"] != nil, collapsed)
                    XCTAssertEqual(frames["toolbar-history"] != nil, route == "detail")
                    if route == "home" {
                        try assertLibraryNextToSidebar(frames)
                        XCTAssertEqual(try XCTUnwrap(frames["toolbar-tabs"]).midX, content.midX, accuracy: 0.5)
                    } else if route == "detail" && !collapsed {
                        XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames["toolbar-history"]).minX, content.minX)
                    }
                    assertVerticalScrollDocumentsFit(host.controller.view, route: "\(route), collapsed=\(collapsed)")
                    let fitting = host.controller.sizeThatFits(in: size)
                    XCTAssertGreaterThan(fitting.width, 0)
                    XCTAssertLessThanOrEqual(fitting.width, size.width + 1)
                    XCTAssertLessThanOrEqual(fitting.height, size.height + 1)
                    if collapsed {
                        try savePreviewIfRequested(host.controller.view, name: "stage2-\(route)-collapsed-\(Int(size.width))")
                    }
                }
            }
            await model.shutdown()
        }
    }

    @MainActor
    func testAnimatedSidebarDoesNotReflowHiddenLibraryOrRestartSettledDetail() async throws {
        _ = NSApplication.shared
        let model = try makeFixture()
        let presentation = DetailPresentation()
        let size = NSSize(width: 1220, height: 820)
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: size, detailPresentation: presentation,
                            windowStyle: [.titled, .resizable, .fullSizeContentView],
                            sidebarReport: { frames = $0 }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        // A hosting controller can shrink the window to 1pt even when its view is full-width.
        host.window.setContentSize(size)
        host.window.orderFront(nil)
        XCTAssertEqual(host.window.contentRect(forFrameRect: host.window.frame).width, size.width, accuracy: 1)
        model.page = "library"
        try await settleNavigationChange(view)
        let grid = try XCTUnwrap(libraryScroll(in: view))
        let initialWidth = grid.frame.width
        let position = CGPoint(x: 0, y: 300)
        grid.contentView.scroll(to: position)
        grid.reflectScrolledClipView(grid.contentView)
        try await settle(view)
        model.detail = model.items[9]
        try await settleNavigationChange(view)
        let token = presentation.generation

        // Observe the actual scroll surface, independently of display speed.
        // Its hidden grid must keep its width until it becomes visible.
        var widths = Set<Int>()
        grid.postsFrameChangedNotifications = true
        let observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
            object: grid, queue: .main) { _ in
                MainActor.assumeIsolated { _ = widths.insert(Int(grid.frame.width.rounded())) }
            }
        defer { NotificationCenter.default.removeObserver(observer) }
        func currentSplit() -> NSSplitView? {
            var ancestor = grid.superview
            while let child = ancestor, !(child is NSSplitView) { ancestor = child.superview }
            return ancestor as? NSSplitView
        }
        for (iteration, collapsed) in [true, false, true].enumerated() {
            widths = []
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = collapsed
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            let edge = collapsed ? 0 : SidebarLayout.defaultWidth
            try await waitUntil("Native and SwiftUI content must reach x = \(edge) in step \(iteration + 1)") {
                view.layoutSubtreeIfNeeded()
                guard let content = frames["content"], let split = currentSplit(),
                      let item = (split.delegate as? NSSplitViewController)?.splitViewItems.first,
                      let native = split.arrangedSubviews.last else { return false }
                return item.isCollapsed == collapsed && abs(native.frame.minX - edge) < 1 &&
                    abs(content.minX - edge) < 1 && abs(content.maxX - size.width) < 1
            }
            try await settle(view)
            XCTAssertEqual(presentation.generation, token)
            XCTAssertEqual(grid.frame.width, initialWidth, accuracy: 1)
            XCTAssertTrue(widths.isSubset(of: [Int(initialWidth.rounded())]), "Hidden grid widths: \(widths)")
            XCTAssertTrue(grid === libraryScroll(in: view))
        }
        model.dismissDetail()
        try await settleNavigationChange(view)
        XCTAssertTrue(grid === libraryScroll(in: view))
        XCTAssertEqual(grid.frame.width, initialWidth + SidebarLayout.defaultWidth, accuracy: 1)
        XCTAssertEqual(grid.contentView.bounds.origin.y, position.y, accuracy: 1)
        await model.shutdown()
    }

    @MainActor
    func testSidebarChangesPreserveMountedLibraryAndScrolledDetailReturnPosition() async throws {
        _ = NSApplication.shared
        for size in Self.compactAndWideWindows {
            let model = try makeFixture()
            model.page = "library"
            var preferences = model.applicationPreferences
            preferences.sidebarWidth = 320
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            let host = makeHost(model: model, size: size)
            defer { host.window.contentViewController = nil; host.window.close() }
            try await settleNavigationChange(host.controller.view)
            let scroll = try XCTUnwrap(libraryScroll(in: host.controller.view))
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 350))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settleNavigationChange(host.controller.view)
            let position = scroll.contentView.bounds.origin.y
            XCTAssertGreaterThan(position, 300, "Exercise a real scrolled library before altering its navigation")
            for collapsed in [true, false, true] {
                preferences = model.applicationPreferences
                preferences.sidebarCollapsed = collapsed
                XCTAssertTrue(model.updateApplicationPreferences(preferences))
                try await settleNavigationChange(host.controller.view)
                XCTAssertTrue(libraryScroll(in: host.controller.view) === scroll,
                              "A sidebar layout change must not replace the browsing scroll view")
                XCTAssertEqual(scroll.contentView.bounds.origin.y, position, accuracy: 1)
            }
            model.detail = model.items[9]
            try await settleNavigationChange(host.controller.view)
            preferences = model.applicationPreferences
            preferences.sidebarCollapsed = false
            preferences.sidebarWidth = 192
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            try await settleNavigationChange(host.controller.view)
            model.dismissDetail()
            try await settleNavigationChange(host.controller.view)
            XCTAssertTrue(libraryScroll(in: host.controller.view) === scroll)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, position, accuracy: 1,
                           "Resizing behind a detail must retain the original library position on return")
            assertVerticalScrollDocumentsFit(host.controller.view, route: "library after collapsed detail")
            await model.shutdown()
        }
    }

    @MainActor
    func testCollapsedImmersiveHomeKeepsToolbarClearOfWindowControlsAndReusesArtwork() async throws {
        _ = NSApplication.shared
        for size in Self.compactAndWideWindows {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            fixture.server.configureArtwork(try solidArtwork(.white))
            let model = fixture.model
            var preferences = model.applicationPreferences
            preferences.sidebarWidth = 320
            preferences.sidebarCollapsed = true
            preferences.autoRotateHomeRecommendations = false
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            var artwork: HomeArtworkSnapshot?
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: model, size: size, artworkReport: { artwork = $0 }, sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            model.refresh()
            try await waitUntil("Synthetic hero and catalog must load before testing collapsed chrome") {
                artwork != nil && model.catalogComplete && !model.loading
            }
            try await settleNavigationChange(host.controller.view)
            let input = try XCTUnwrap(heroInput(in: host.controller.view))
            let scroll = try XCTUnwrap(input.enclosingScrollView)
            let inputFrame = input.convert(input.bounds, to: host.controller.view)
            XCTAssertEqual(inputFrame.minX, 0, accuracy: 1)
            XCTAssertEqual(inputFrame.maxX, size.width, accuracy: 1)
            XCTAssertEqual(inputFrame.minY, 0, accuracy: 1)
            XCTAssertEqual(try XCTUnwrap(frames["sidebar-pane"]).width, 0, accuracy: 0.5)
            let show = try XCTUnwrap(frames["sidebar-toggle"])
            let source = try XCTUnwrap(frames["toolbar-source"])
            let more = try XCTUnwrap(frames["toolbar-more"])
            XCTAssertNil(frames["toolbar-refresh"])
            let primaryAction = try XCTUnwrap(frames["toolbar-search"])
            let picker = try XCTUnwrap(frames["toolbar-library"])
            try assertLibraryNextToSidebar(frames)
            for control in [show, picker, source, more, primaryAction] {
                XCTAssertGreaterThanOrEqual(control.minX, 0)
                XCTAssertLessThanOrEqual(control.maxX, size.width)
                XCTAssertGreaterThanOrEqual(control.minY, 0)
                XCTAssertGreaterThanOrEqual(control.height, 30)
            }
            XCTAssertGreaterThanOrEqual(source.minX, show.maxX + 8)
            XCTAssertGreaterThanOrEqual(primaryAction.minX, source.maxX)
            XCTAssertEqual(more.minX, primaryAction.maxX + 8, accuracy: 0.5)
            let requests = fixture.server.heroArtworkRequestsByItem
            try savePreviewIfRequested(host.controller.view, name: "stage2-hero-collapsed-\(Int(size.width))")
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 160))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settleNavigationChange(host.controller.view)
            XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 70, "Exercise a real scroll beyond the controls")
            XCTAssertEqual(frames["sidebar-toggle"], show)
            XCTAssertEqual(frames["toolbar-source"], source)
            XCTAssertEqual(frames["toolbar-library"], picker)
            XCTAssertEqual(frames["toolbar-more"], more)
            XCTAssertEqual(frames["toolbar-search"], primaryAction)
            preferences = model.applicationPreferences
            preferences.sidebarCollapsed = false
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            try await settleNavigationChange(host.controller.view)
            XCTAssertTrue(heroInput(in: host.controller.view)?.enclosingScrollView === scroll)
            XCTAssertEqual(frames["sidebar-toggle"], show)
            XCTAssertNil(frames["toolbar-source"])
            let expandedPane = try XCTUnwrap(frames["sidebar-pane"])
            XCTAssertEqual(expandedPane.width, size.width == 930 ? 192 : 320, accuracy: 0.5)
            XCTAssertEqual(fixture.server.heroArtworkRequestsByItem, requests,
                           "Changing chrome geometry must reuse the already loaded current and neighboring artwork")
            XCTAssertEqual(fixture.server.unexpectedPaths, [])
            assertVerticalScrollDocumentsFit(host.controller.view, route: "immersive home after sidebar expansion")
            await model.shutdown()
        }
    }

    @MainActor
    func testSidebarToggleClearsNativeWindowButtonsAtTheSamePointInBothStates() async throws {
        let model = try makeFixture()
        var frames: [String: CGRect] = [:]
        var coordinateAnchor: NSView?
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650),
                            windowStyle: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            sidebarReport: { frames = $0 }, coordinateAnchor: { coordinateAnchor = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        if #available(macOS 26, *) {
            // This host has no SwiftUI Window scene. Supply the equivalent
            // native spacer and verify AppKit's actual traffic-light centers.
            let toolbar = NSToolbar(identifier: .init("SeatToolbarAlignment"))
            toolbar.itemIdentifiers = [.flexibleSpace]
            host.window.toolbarStyle = .unified
            host.window.toolbar = toolbar
            toolbar.isVisible = true
        }
        var anchor: CGRect?
        for (collapsed, width) in [(false, 930.0), (true, 1220.0), (false, 930.0)] {
            host.window.setContentSize(NSSize(width: width, height: 650))
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = collapsed
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            try await settleNavigationChange(host.controller.view)
            let reference = try XCTUnwrap(coordinateAnchor)
            let view = host.controller.view
            let nativeRoot = reference.convert(reference.bounds, to: view)
            let toggle = try XCTUnwrap(frames["sidebar-toggle"]).offsetBy(dx: nativeRoot.minX, dy: nativeRoot.minY)
            let windowTop = try XCTUnwrap(frames["sidebar-pane"]).minY
            let column = try XCTUnwrap(frames["content"])
            XCTAssertEqual(column.minY, windowTop, accuracy: 1,
                           "The full-height detail column must begin behind the title bar")
            if !collapsed {
                let firstGroup = try XCTUnwrap(frames["source-header"])
                XCTAssertEqual(firstGroup.midY - windowTop,
                               SeatSidebarMetrics.titlebarHeight + SeatSidebarMetrics.rowHeight / 2, accuracy: 1,
                               "Reserve title-bar clearance exactly once inside the sidebar column")
            }
            XCTAssertGreaterThanOrEqual(toggle.width, 35, "Measure the native button, including the area that accepts a click")
            XCTAssertEqual(toggle.width, toggle.height, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(toggle.minY, -1)
            XCTAssertLessThanOrEqual(toggle.maxY, 54, "Keep the toggle in the window's title-bar row")
            let toolbar = try XCTUnwrap(frames["navigation-toolbar"]).offsetBy(dx: nativeRoot.minX, dy: nativeRoot.minY)
            let reveal = try XCTUnwrap(frames["toolbar-leading-viewport"])
                .offsetBy(dx: nativeRoot.minX, dy: nativeRoot.minY)
            XCTAssertTrue(reveal.contains(toggle.insetBy(dx: -4, dy: -4)),
                          "The sidebar's interactive glass must be free to grow beyond the button's hit area")
            XCTAssertGreaterThanOrEqual(toggle.minY, toolbar.minY + 7.5)
            XCTAssertEqual(toggle.midY, toolbar.midY, accuracy: 0.5,
                           "The entire row must remain centered even when the title bar is compact")
            XCTAssertNil(frames["toolbar-history"])
            for key in ["toolbar-title", "toolbar-library", "toolbar-search", "toolbar-more"] {
                let control = try XCTUnwrap(frames[key]).offsetBy(dx: nativeRoot.minX, dy: nativeRoot.minY)
                XCTAssertEqual(control.midY, toggle.midY, accuracy: 0.5)
            }
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                let button = try XCTUnwrap(host.window.standardWindowButton(kind))
                let lights = button.convert(button.bounds, to: view)
                XCTAssertGreaterThan(lights.width, 0)
                if #available(macOS 26, *) {
                    XCTAssertEqual(toggle.midY, lights.midY, accuracy: 1,
                                   "Use the unified toolbar's system center line")
                }
                XCTAssertGreaterThanOrEqual(toggle.minX, lights.maxX + 4)
                XCTAssertFalse(toggle.intersects(lights))
            }
            if let anchor {
                XCTAssertEqual(toggle, anchor)
            } else {
                anchor = toggle
            }
        }
        await model.shutdown()
    }

    @MainActor
    func testNavigationViewportPreferenceIgnoresEmptyAndInvalidSiblingFrames() {
        let measured = CGRect(x: 0, y: -819, width: 1220, height: 819)
        var value = CGRect.zero
        NavigationLayoutKey.reduce(value: &value, nextValue: { measured })
        XCTAssertEqual(value, measured)
        for sibling in [CGRect.zero, CGRect(x: 0, y: 0, width: 0, height: 819),
                        CGRect(x: CGFloat.infinity, y: 0, width: 1220, height: 819),
                        CGRect(x: 0, y: 0, width: 1220, height: CGFloat.nan)] {
            NavigationLayoutKey.reduce(value: &value, nextValue: { sibling })
            XCTAssertEqual(value, measured, "A sibling without usable geometry cannot erase the root viewport")
        }
        let resized = CGRect(x: 0, y: -650, width: 930, height: 650)
        NavigationLayoutKey.reduce(value: &value, nextValue: { resized })
        XCTAssertEqual(value, resized, "A genuine subsequent window measurement must still replace the viewport")
    }

    @MainActor
    func testBrightShelfKeepsServerAndMissingDetailTitlesReadable() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let connection = try XCTUnwrap(model.connection)
        let blank = detailArtworkMovie(id: "no-image", hasBackdrop: false, hasPoster: false)
        let movie = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: blank))
        fixture.server.configureArtwork(try solidArtwork(.white))
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path == "/Users/fixture-user/Items/no-image" { return .init(body: blank) }
            return fixture.server.reply(to: request)
        }
        var frames: [String: CGRect] = [:]
        let size = NSSize(width: 1120, height: 690)
        let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        model.refresh()
        try await waitUntil("A bright home image must be committed") {
            model.windowPalette?.sidebarField?.tone == .light && model.homeContentReady
        }
        func check(_ key: String) throws {
            let region = try XCTUnwrap(frames[key], key)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            XCTAssertGreaterThanOrEqual(try renderedContrast(bitmap, in: region, viewSize: size, darkGlyphs: true), 4.5, key)
        }
        for page in ["home", "library"] {
            model.navigate(to: page)
            model.showDetail(movie)
            try await waitUntil("An item without a poster must still render its title") {
                !model.detailLoading && model.detail?.id == movie.id && frames["detail-hero-title"] != nil
            }
            try await settleNavigationChange(view)
            XCTAssertNil(frames["detail-cinematic-hero"])
            try check("detail-hero-title")
            try check("toolbar-title")
            try savePreviewIfRequested(view, name: "missing-detail-from-" + page)
            model.navigateBack()
            try await settleNavigationChange(view)
        }
        model.navigate(to: "servers")
        try await settleNavigationChange(view)
        try check("server-name-\(connection.id)")
        try savePreviewIfRequested(view, name: "bright-server-list")
        await model.shutdown()
    }

    @MainActor
    func testSearchHistoryLongTermsStayInOneAccessibleRow() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }

        let terms = (0..<10).map { "\($0)" + String(repeating: "长", count: 126) + "\($0)" }
        var submissions: [String] = []
        var deletions: [String?] = []
        let root = VStack(alignment: .leading, spacing: 12) {
            RecentSearchBar(terms: terms, submit: { submissions.append($0) }, remove: { deletions.append($0) })
            Text("推荐观看").accessibilityIdentifier("history-next-section")
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        let size = CGSize(width: 286, height: 170)
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        let window = CarouselScrollTestWindow(contentRect: NSRect(origin: .zero, size: size),
                                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -100_000, y: -100_000))
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.contentViewController = nil; window.close() }
        let view = controller.view
        try await settle(view)

        func element(_ id: String) throws -> NSObject {
            try XCTUnwrap(nodes(in: view).first { ($0 as AnyObject).accessibilityIdentifier?() == id }, id)
        }
        func frame(_ id: String) throws -> CGRect {
            let node = try element(id)
            return window.convertFromScreen(try XCTUnwrap((node as AnyObject).accessibilityFrame?(), id))
        }
        func click(_ rect: CGRect) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: rect.midX, y: rect.midY),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
                window.sendEvent(event)
            }
        }
        func key(_ characters: String, _ code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }

        let first = try frame("search-history-repeat-0")
        let nextSection = try frame("history-next-section")
        XCTAssertLessThanOrEqual(first.width, 204)
        XCTAssertGreaterThan(first.minY, nextSection.maxY)
        XCTAssertGreaterThan(nextSection.minY, 0)
        XCTAssertEqual(try name(element("search-history-repeat-0")), "搜索 \(terms[0])")
        try click(first)
        try await settle(view)
        XCTAssertEqual(submissions, [terms[0]])
        let edit = try frame("search-history-edit")
        try click(edit)
        try await settle(view)
        XCTAssertTrue(deletions.isEmpty)
        XCTAssertGreaterThan(try frame("search-history-done").minX, try frame("search-history-clear").maxX)
        XCTAssertEqual(try frame("history-next-section").minY, nextSection.minY, accuracy: 1)
        try click(edit)
        try await settle(view)
        XCTAssertTrue(deletions.isEmpty)
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("search-history-repeat-0"))

        window.makeFirstResponder(nil)
        window.selectNextKeyView(nil)
        try await settle(view)
        try key("\r", 36)
        try await settle(view)
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("search-history-done"))
        try key(" ", 49)
        try await settle(view)
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("search-history-edit"))
        window.selectNextKeyView(nil)
        try await settle(view)
        for _ in 1..<terms.count {
            try key("\u{F703}", 124)
            try await settle(view)
        }
        try key("\r", 36)
        try await settle(view)
        XCTAssertEqual(submissions, [terms[0], terms[9]])
        let last = try frame("search-history-repeat-9")
        XCTAssertTrue(view.bounds.contains(last))
        XCTAssertEqual(first.midY, last.midY, accuracy: 1)
        XCTAssertTrue(deletions.isEmpty)
    }

    @MainActor
    func testNativeDisplayModesAndHistoryRemainScopedToTheirBrowseRoute() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.refresh()
        try await waitUntil("A searchable local fixture has loaded") { model.catalogComplete && !model.items.isEmpty }
        var frames: [String: CGRect] = [:]
        var regions: [ShelfRefreshRegion] = []
        let host = makeHost(model: model, size: NSSize(width: 1260, height: 780), sidebarReport: { frames = $0 },
                            shelfReport: { regions = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        try await settleNavigationChange(view)
        XCTAssertNotNil(frames["toolbar-tabs"])
        XCTAssertNil(frames["toolbar-display"])
        model.navigate(to: "library")
        try await settleNavigationChange(view)
        let originalIDs = model.displayedItems.map(\.id)
        XCTAssertTrue(regions.contains { $0.cornerRadius == 9 && $0.frame.width > 100 && $0.frame.height > 150 })
        func modeIsEnabled() throws -> Bool {
            let control = try XCTUnwrap(nodes(in: view).first {
                $0.responds(to: NSSelectorFromString("accessibilityIdentifier")) &&
                    $0.value(forKey: "accessibilityIdentifier") as? String == "browse-display-mode" &&
                    $0.responds(to: NSSelectorFromString("isAccessibilityEnabled"))
            })
            return try XCTUnwrap(control.value(forKey: "accessibilityEnabled") as? Bool)
        }
        XCTAssertTrue(try modeIsEnabled())
        fixture.server.configureResume(count: 3, delay: 0.9)
        model.refreshFromToolbar()
        try await settle(view)
        XCTAssertTrue(model.isToolbarRefreshing)
        XCTAssertFalse(try modeIsEnabled(), "Keep the display mode in sync with the frozen refresh snapshot")
        try await waitUntil("The mode should become available after refresh") { !model.isToolbarRefreshing }
        try await settle(view)
        XCTAssertTrue(try modeIsEnabled())
        try pressAction("browse-display-mode", in: view)
        try await settle(view)
        XCTAssertEqual(model.displayedItems.map(\.id), originalIDs)
        XCTAssertTrue(regions.contains { $0.cornerRadius == 9 && abs($0.frame.width - 74) < 1 && abs($0.frame.height - 111) < 1 })
        try savePreviewIfRequested(view, name: "library-list")
        let movie = try XCTUnwrap(model.displayedItems.first)
        model.showDetail(movie)
        try await settleNavigationChange(view)
        XCTAssertNil(frames["toolbar-display"])
        model.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertTrue(regions.contains { $0.cornerRadius == 9 && abs($0.frame.width - 74) < 1 })
        model.navigate(to: "searchLibrary")
        try await settleNavigationChange(view)
        XCTAssertTrue(regions.contains { $0.cornerRadius == 9 && $0.frame.width > 100 && $0.frame.height > 150 })
        model.editSearchDraft(movie.name)
        XCTAssertTrue(model.submitSearchDraft())
        model.editSearchDraft("")
        try await settle(view)
        XCTAssertEqual(model.recentSearches, [movie.name])
        try pressAction("search-history-repeat-0", in: view)
        try await settle(view)
        XCTAssertEqual(model.searchTerm, movie.name)
        XCTAssertEqual(model.searchDraft, movie.name)
        model.editSearchDraft("第二条")
        XCTAssertTrue(model.submitSearchDraft())
        model.editSearchDraft("")
        try await settle(view)
        try savePreviewIfRequested(view, name: "search-suggestions")
        let history = ["第二条", movie.name]
        XCTAssertEqual(model.recentSearches, history)
        let browsing = accessibilityIdentifiers(in: view)
        XCTAssertTrue(browsing.contains("search-history-edit"))
        XCTAssertFalse(browsing.contains("search-history-clear"))
        XCTAssertFalse(browsing.contains("search-history-remove-0"))
        try pressAction("search-history-edit", in: view)
        try await settle(view)
        XCTAssertEqual(model.recentSearches, history)
        let editing = accessibilityIdentifiers(in: view)
        XCTAssertTrue(editing.contains("search-history-done"))
        XCTAssertTrue(editing.contains("search-history-clear"))
        XCTAssertTrue(editing.contains("search-history-remove-0"))
        XCTAssertFalse(editing.contains("search-history-repeat-0"))
        try pressAction("search-history-done", in: view)
        try await settle(view)
        XCTAssertEqual(model.recentSearches, history)
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("search-history-repeat-0"))
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("search-history-clear"))
        try pressAction("search-history-edit", in: view)
        try await settle(view)
        let visit = model.searchVisitID
        let batch = model.searchRecommendationOffset
        let editor = try XCTUnwrap(nativeTextFields(in: view).first { $0 is NSSearchField })
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("search-history-remove-1"))
        try pressAction("search-history-remove-0", in: view)
        try await settle(view)
        XCTAssertTrue(model.searchTerm.isEmpty)
        XCTAssertEqual(model.recentSearches, [movie.name])
        let remaining = accessibilityIdentifiers(in: view)
        XCTAssertTrue(remaining.contains("search-history-remove-0"))
        XCTAssertFalse(remaining.contains("search-history-remove-1"))
        try pressAction("search-history-clear", in: view)
        try await settle(view)
        XCTAssertTrue(model.recentSearches.isEmpty)
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains { $0.hasPrefix("search-history-") })
        XCTAssertEqual(model.searchVisitID, visit)
        XCTAssertEqual(model.searchRecommendationOffset, batch)
        XCTAssertTrue(model.searchDraft.isEmpty)
        XCTAssertTrue(editor === nativeTextFields(in: view).first { $0 is NSSearchField })

        model.editSearchDraft("Missing-in-library")
        XCTAssertTrue(model.submitSearchDraft())
        try await settle(view)
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("search-scope-title"))
        try pressAction("search-expand-to-server", in: view)
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "searchServer")
        XCTAssertEqual(model.searchTerm, "Missing-in-library")
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("search-expand-to-server"))
        await model.shutdown()
    }

    @MainActor
    func testSearchScopeClearsFloatingHistoryAndUnifiedTitlebarAcrossSidebarChanges() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        let model = fixture.model
        scheduleToolbarShutdown(model, session: fixture.session)
        model.refresh()
        try await waitUntil("Searchable content must be mounted") { model.homeContentReady && model.catalogComplete }
        let navigation = SeatNavigation()
        var frames: [String: CGRect] = [:]
        var reference: NSView?
        let host = makeHost(model: model, size: MainWindowGeometry.preferredSize, navigation: navigation,
                            windowStyle: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            sidebarReport: { frames = $0 }, coordinateAnchor: { reference = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        if #available(macOS 26, *) {
            let toolbar = NSToolbar(identifier: .init("SeatSearchToolbar"))
            toolbar.itemIdentifiers = [.flexibleSpace]
            host.window.toolbarStyle = .unified
            host.window.toolbar = toolbar
            toolbar.isVisible = true
        }
        let view = host.controller.view
        func probe(_ identifier: String, in node: NSView) -> NSView? {
            if node.identifier?.rawValue == identifier { return node }
            return node.subviews.lazy.compactMap { probe(identifier, in: $0) }.first
        }
        try await settleNavigationChange(view)
        let movie = try XCTUnwrap(model.items.first)
        model.showDetail(movie)
        try await waitUntil("Detail must finish loading") { !model.detailLoading }
        model.refresh(preservingHomeRecommendations: true)
        try await waitUntil("Simulated playback-close refresh must finish") { model.catalogComplete && !model.detailLoading }
        try await settleNavigationChange(view)
        XCTAssertEqual(model.detail?.id, movie.id)
        XCTAssertTrue(navigation.requestSearch(model: model))
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "searchLibrary")
        let field = try XCTUnwrap(nativeTextFields(in: view).first { $0.isEditable && $0.placeholderString == "搜索" })
        XCTAssertTrue(host.window.makeFirstResponder(field))
        let responder = host.window.firstResponder
        for (width, height, collapsed) in [(1607.0, 978.0, false), (930, 650, false), (930, 650, true), (810, 650, false)] {
            if width == 930 && !collapsed {
                let data = try JSONSerialization.data(withJSONObject: [
                    "Id": "movies", "Name": String(repeating: "放映室 · 长片库名称", count: 20), "CollectionType": "movies"
                ])
                model.libraries = [try JSONDecoder().decode(MediaLibrary.self, from: data)]
            }
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = collapsed
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            host.window.setContentSize(NSSize(width: width, height: height))
            try await settleNavigationChange(view)
            let anchor = try XCTUnwrap(reference)
            let title = try XCTUnwrap(probe("search-scope-title", in: view))
            let nativeRoot = anchor.convert(anchor.bounds, to: view)
            let scope = title.convert(title.bounds, to: view)
            let toolbar = try XCTUnwrap(frames["navigation-toolbar"]).offsetBy(dx: nativeRoot.minX, dy: nativeRoot.minY)
            XCTAssertNil(frames["toolbar-history"])
            XCTAssertNil(frames["toolbar-more"])
            let scroll = try XCTUnwrap(probe("search-results-grid", in: view)?.enclosingScrollView)
            let results = scroll.convert(scroll.bounds, to: view)
            XCTAssertGreaterThan(scope.width, width == 1607 ? 20 : 500, "A long title must truncate within the content column")
            XCTAssertEqual(scope.minX, results.minX + 24, accuracy: 1)
            XCTAssertLessThanOrEqual(scope.maxX, results.maxX - 23)
            XCTAssertEqual(scope.minY, toolbar.maxY + 12, accuracy: 1, "Place the scope one compact inset below the toolbar")
            XCTAssertFalse(toolbar.intersects(scope))
            XCTAssertGreaterThan(results.minY, scope.maxY)
            XCTAssertTrue(view.bounds.contains(field.convert(field.bounds, to: view)))
            XCTAssertTrue(host.window.firstResponder === responder)
        }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("合成电影", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await settleNavigationChange(view)
        XCTAssertEqual(model.searchTerm, "合成电影")
        let scroll = try XCTUnwrap(probe("search-results-grid", in: view)?.enclosingScrollView)
        let heading = try XCTUnwrap(probe("search-scope-title", in: view))
        let before = heading.convert(heading.bounds, to: view)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 360))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(view)
        let offset = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(offset, 300)
        XCTAssertEqual(heading.convert(heading.bounds, to: view), before)
        model.showDetail(movie)
        try await settleNavigationChange(view)
        model.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertEqual(model.searchTerm, "合成电影")
        let restored = try XCTUnwrap(probe("search-scope-title", in: view))
        XCTAssertEqual(restored.convert(restored.bounds, to: view), before)
        XCTAssertTrue(probe("search-results-grid", in: view)?.enclosingScrollView === scroll)
        XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 2)
    }

    @MainActor
    func testSearchAndDetailRestoreTheNativeToolbarForEachSidebarState() async throws {
        let fixture = makeAPIFixture()
        let model = fixture.model
        scheduleToolbarShutdown(model, session: fixture.session)
        model.refresh()
        try await waitUntil("Home and its searchable library are ready") { model.homeContentReady && !model.items.isEmpty }
        model.navigate(to: "home")
        let movie = try XCTUnwrap(model.items.first)
        let navigation = SeatNavigation()
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650), navigation: navigation,
                            sidebarReport: { frames = $0 })
        let view = host.controller.view
        defer { host.window.contentViewController = nil; host.window.close() }

        for collapsed in [true, false] {
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = collapsed
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            try await settleNavigationChange(view)
            XCTAssertNotNil(frames["toolbar-library"])
            XCTAssertNotNil(frames["toolbar-more"])
            XCTAssertNil(frames["toolbar-refresh"])
            XCTAssertEqual(frames["toolbar-source"] != nil, collapsed)
            XCTAssertEqual(sourcePicker(in: view) != nil, collapsed, "Only mount the fallback picker while the sidebar is collapsed")
            XCTAssertNil(frames["toolbar-history"])

            XCTAssertTrue(navigation.requestSearch(model: model))
            model.searchTerm = movie.name
            try await settleNavigationChange(view)
            XCTAssertEqual(model.page, "searchLibrary")
            let field = try XCTUnwrap(nativeTextFields(in: view).first {
                $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && $0.placeholderString == "搜索"
            })
            XCTAssertEqual(field.stringValue, movie.name)
            let fieldBounds = field.convert(field.bounds, to: view)
            XCTAssertTrue(view.bounds.contains(fieldBounds))
            XCTAssertNil(frames["toolbar-history"])
            XCTAssertNil(frames["toolbar-more"])
            let leading = try XCTUnwrap(frames[collapsed ? "toolbar-go" : "sidebar-pane"])
            XCTAssertGreaterThan(fieldBounds.minX, leading.maxX)
            XCTAssertTrue(model.canNavigateBack)
            XCTAssertFalse(model.canNavigateForward)
            XCTAssertEqual(frames["toolbar-source"] != nil, collapsed)
            XCTAssertEqual(sourcePicker(in: view) != nil, collapsed, "Only mount the fallback picker while the sidebar is collapsed")
            XCTAssertEqual(frames["toolbar-go"] != nil, collapsed)
            XCTAssertNil(frames["toolbar-title"])
            XCTAssertNil(frames["toolbar-refresh"])
            XCTAssertNil(frames["toolbar-library"])

            model.showDetail(movie)
            try await settleNavigationChange(view)
            XCTAssertEqual(model.detail?.id, movie.id)
            XCTAssertNotNil(frames["toolbar-title"])
            XCTAssertEqual(try XCTUnwrap(frames["toolbar-history"]).width, 36, accuracy: 0.5)
            XCTAssertNotNil(frames["toolbar-more"])
            XCTAssertNotNil(frames["toolbar-refresh"])
            XCTAssertEqual(frames["toolbar-source"] != nil, collapsed)
            XCTAssertEqual(sourcePicker(in: view) != nil, collapsed, "Only mount the fallback picker while the sidebar is collapsed")

            model.navigateBack()
            try await settleNavigationChange(view)
            XCTAssertNil(model.detail)
            XCTAssertEqual(model.searchTerm, movie.name)
            XCTAssertTrue(model.canNavigateBack && model.canNavigateForward)
            XCTAssertNil(frames["toolbar-history"])
            XCTAssertNil(frames["toolbar-more"])
            XCTAssertNil(frames["toolbar-title"])
            model.cancelSearch()
            try await settleNavigationChange(view)
            XCTAssertEqual(model.page, "home")
            XCTAssertTrue(model.canNavigateForward)
            XCTAssertNil(frames["toolbar-history"])
            XCTAssertNotNil(frames["toolbar-library"])
            XCTAssertNotNil(frames["toolbar-search"])
            XCTAssertNotNil(frames["toolbar-more"])
            XCTAssertNil(frames["toolbar-refresh"])
            XCTAssertEqual(frames["toolbar-source"] != nil, collapsed)
            XCTAssertEqual(sourcePicker(in: view) != nil, collapsed, "Only mount the fallback picker while the sidebar is collapsed")
        }
    }

    @MainActor
    func testSearchCancelSlidesAwayOverAStationarySecondaryList() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let model = try makeFixture()
        let navigation = SeatNavigation()
        let host = makeHost(model: model, size: NSSize(width: 1040, height: 740),
                            navigation: navigation, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        func probe(_ route: String, in node: NSView) -> NSScrollView? {
            if node.identifier?.rawValue == "server-browse-scroll-probe-\(route)" { return node.enclosingScrollView }
            return node.subviews.lazy.compactMap { probe(route, in: $0) }.first
        }
        try await settleNavigationChange(view)
        model.openLibraryRecent()
        try await settleNavigationChange(view)
        let original = try XCTUnwrap(probe("libraryRecent", in: view))
        let origin = original.convert(original.bounds, to: view).minX
        XCTAssertTrue(navigation.requestSearch(model: model))
        try await settleNavigationChange(view)
        let search = try XCTUnwrap(probe("searchList", in: view))
        XCTAssertEqual(search.convert(search.bounds, to: view).minX, origin, accuracy: 1)
        XCTAssertTrue(probe("libraryRecent", in: view) === original)
        try pressAction("search-cancel", in: view)
        for _ in 0..<20 {
            view.layoutSubtreeIfNeeded()
            let source = try XCTUnwrap(probe("libraryRecent", in: view))
            XCTAssertTrue(source === original)
            XCTAssertEqual(source.convert(source.bounds, to: view).minX, origin, accuracy: 1,
                           "The outgoing search must never drag the list behind it to the right")
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.page, "libraryRecent")
        XCTAssertEqual(model.browseLevel, .shelf)
        XCTAssertNil(probe("searchList", in: view))
        await model.shutdown()
    }

    @MainActor
    func testCurrentLibraryMenuOpensASecondaryListAndReturnsToHome() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let model = try makeFixture()
        let selected = model.homeDisplayLibraryID
        let host = makeHost(model: model, size: NSSize(width: 1220, height: 760))
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        try await settleNavigationChange(view)
        try await chooseToolbarAction("打开当前片库", in: view, menuID: "toolbar-library")
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "library")
        XCTAssertEqual(model.libraryDisplayID, selected)
        XCTAssertEqual(model.browseLevel, .shelf)
        XCTAssertTrue(model.displaysBackButton)
        try pressAction("toolbar-back", in: view)
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "home")
        XCTAssertFalse(model.displaysBackButton)
        XCTAssertNotNil(tabs(in: view))
        await model.shutdown()
    }

    @MainActor
    func testFirstSearchLayoutKeepsResultsInTheViewportWithTheNativeEditor() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let model = try makeFixture()
        let host = makeHost(model: model, size: NSSize(width: 1220, height: 760), animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        try await settleNavigationChange(view)
        func results(in node: NSView) -> NSScrollView? {
            if node.identifier?.rawValue == "server-browse-scroll-probe-searchLibrary" {
                return node.enclosingScrollView
            }
            return node.subviews.lazy.compactMap { results(in: $0) }.first
        }
        try pressAction("toolbar-search", in: view)
        try await waitUntil("The search command should mount the native editor") {
            view.layoutSubtreeIfNeeded()
            return self.nativeTextFields(in: view).contains { $0 is NSSearchField }
        }
        if #available(macOS 26, *) {
            let editor = try XCTUnwrap(nativeTextFields(in: view).first { $0 is NSSearchField })
            XCTAssertEqual(editor.frame.height, BrowseSearchField.height, accuracy: 1)
        }
        let grid = try XCTUnwrap(results(in: view))
        let initial = grid.convert(grid.bounds, to: view)
        XCTAssertGreaterThan(initial.width, view.bounds.width / 2)
        XCTAssertGreaterThan(initial.intersection(view.bounds).width, initial.width * 0.9)
        try await settleNavigationChange(view)
        XCTAssertTrue(grid === results(in: view))
        XCTAssertLessThanOrEqual(abs(grid.convert(grid.bounds, to: view).minX - initial.minX), 25)
        try pressAction("search-cancel", in: view)
        try await waitUntil("The departing search grid must unmount after the slide") {
            view.layoutSubtreeIfNeeded()
            return results(in: view) == nil
        }
        XCTAssertEqual(model.page, "home")
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("search-query"))
        await model.shutdown()
    }

    @MainActor
    func testHomeSearchButtonFocusesNativeFieldAndMoreMenuRefreshesAfterCancel() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let model = try makeFixture()
        let navigation = SeatNavigation()
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1440, height: 800), navigation: navigation,
                            sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        try await settleNavigationChange(view)
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("toolbar-more"))
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("toolbar-search"))
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("toolbar-back"))
        let browser = try XCTUnwrap(tabs(in: view))
        XCTAssertEqual(browser.choices.map(\.id), ["home", "favorites"])
        try pressAction("toolbar-search", in: view)
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertNil(navigation.searchRequest)
        let field = try XCTUnwrap(nativeTextFields(in: view).compactMap { $0 as? NSSearchField }.first)
        XCTAssertTrue(field.sendsWholeSearchString)
        XCTAssertTrue(try XCTUnwrap(field.currentEditor()) === host.window.firstResponder)
        XCTAssertNil(field.searchMenuTemplate)
        XCTAssertNil(field.recentsAutosaveName)
        let scopes = try XCTUnwrap(tabs(in: view))
        XCTAssertEqual(scopes.choices.map(\.id), ["searchLibrary", "searchServer"])
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("search-scope"))
        XCTAssertEqual(scopes.selectedSegment, 0)
        XCTAssertEqual(scopes.label(forSegment: 1), "服务器")
        if #available(macOS 26, *) {
            XCTAssertEqual(scopes.bounds.height, scopes.intrinsicContentSize.height, accuracy: 0.5)
        }
        let full = try XCTUnwrap(frames["search-query"])
        XCTAssertGreaterThan(full.width, 280)
        for width: CGFloat in [1440, 930, 900, 720, 680] {
            host.window.setContentSize(.init(width: width, height: 680))
            try await settleNavigationChange(view)
            let scope = try XCTUnwrap(frames["search-scope"])
            let editor = try XCTUnwrap(frames["search-query"])
            let cancel = try XCTUnwrap(frames["search-cancel"])
            XCTAssertGreaterThanOrEqual(scope.minX, try XCTUnwrap(frames["toolbar-go"] ?? frames["sidebar-toggle"]).maxX)
            XCTAssertLessThan(scope.maxX, (frames["toolbar-display"] ?? editor).minX)
            XCTAssertGreaterThanOrEqual(editor.width, 120)
            XCTAssertLessThan(editor.maxX, cancel.minX)
            XCTAssertLessThanOrEqual(cancel.maxX, CGFloat(width))
            XCTAssertTrue(field === nativeTextFields(in: view).first(where: { $0 is NSSearchField }))
            XCTAssertNil(frames["toolbar-history"])
        }
        try pressAction("search-cancel", in: view)
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "home")
        XCTAssertTrue(model.canNavigateForward)
        XCTAssertNil(frames["toolbar-history"])
        XCTAssertNotNil(frames["toolbar-tabs"])
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("search-query"))
        let restored = try XCTUnwrap(tabs(in: view))
        XCTAssertEqual(restored.choices.map(\.id), ["home", "favorites"])
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("toolbar-tabs"))
        let revision = model.manualArtworkRefresh
        let entries = try await chooseToolbarAction("刷新媒体库", in: view)
        XCTAssertEqual(model.manualArtworkRefresh, revision + 1)
        XCTAssertEqual(entries.filter { $0 == "刷新媒体库" }.count, 1)
        XCTAssertFalse(entries.contains("搜索当前片库"))
        XCTAssertTrue(entries.contains("前进"))
        XCTAssertEqual(restored.selectedSegment, 0)
        await model.shutdown()
    }

    @MainActor
    func testFavoritesReturnsFromThreeSearchScopesWithoutStaleAccessibilityActions() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let model = try makeFixture()
        let navigation = SeatNavigation()
        model.navigate(to: "favorites")
        let host = makeHost(model: model, size: .init(width: 1130, height: 690), navigation: navigation)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settleNavigationChange(view)
        func check(_ segments: [String], selected: Int) throws {
            let control = try XCTUnwrap(tabs(in: view))
            XCTAssertEqual(control.segmentCount, segments.count)
            XCTAssertEqual(control.selectedSegment, selected)
            XCTAssertEqual(control.choices.map(\.id), segments)
            let ids = accessibilityIdentifiers(in: view)
            for name in ["home", "favorites", "searchList", "searchLibrary", "searchServer"] {
                XCTAssertEqual(ids.contains("toolbar-" + name), segments.contains(name), name)
            }
        }
        try check(["home", "favorites"], selected: 1)
        XCTAssertTrue(navigation.requestSearch(model: model))
        try await settleNavigationChange(view)
        let scopes = ["searchList", "searchLibrary", "searchServer"]
        try check(scopes, selected: 0)
        let control = try XCTUnwrap(tabs(in: view))
        control.selectedSegment = 1
        control.choose()
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "searchLibrary")
        try check(scopes, selected: 1)
        model.cancelSearch()
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "favorites")
        try check(["home", "favorites"], selected: 1)
        let restored = try XCTUnwrap(tabs(in: view))
        XCTAssertFalse(restored === control)
        control.selectedSegment = 2
        control.choose()
        XCTAssertEqual(model.page, "favorites", "A detached scope must not reopen the search")
        XCTAssertTrue(host.window.makeFirstResponder(restored))
        let left = "\u{f702}"
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: host.window.windowNumber, context: nil, characters: left,
            charactersIgnoringModifiers: left, isARepeat: false, keyCode: 123))
        restored.keyDown(with: event)
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "home")
        XCTAssertTrue(host.window.firstResponder === restored)
        try check(["home", "favorites"], selected: 0)
        await model.shutdown()
    }

    @MainActor
    func testNativeSearchPreservesComposingTextAndClearsBeforeCancelling() async throws {
        let model = try makeFixture()
        let navigation = SeatNavigation()
        let host = makeHost(model: model, size: NSSize(width: 1040, height: 740), navigation: navigation)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settleNavigationChange(view)
        XCTAssertTrue(navigation.requestSearch(model: model))
        try await settleNavigationChange(view)
        let field = try XCTUnwrap(nativeTextFields(in: view).compactMap { $0 as? NSSearchField }.first)
        XCTAssertTrue(host.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let replacement = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("dian", selectedRange: .init(location: 4, length: 0), replacementRange: replacement)
        XCTAssertTrue(editor.hasMarkedText())
        let marked = editor.markedRange()
        let caret = editor.selectedRange()
        XCTAssertTrue(navigation.requestSearch(model: model))
        try await settle(view)
        XCTAssertNil(navigation.searchRequest)
        XCTAssertTrue(field.currentEditor() === editor)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.markedRange(), marked)
        XCTAssertEqual(editor.selectedRange(), caret, "Repeating Find must not select or commit an active composition")
        model.total += 1
        try await settle(view)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(model.searchTerm.isEmpty)
        XCTAssertTrue(model.recentSearches.isEmpty)
        editor.insertText("电影", replacementRange: replacement)
        try await settle(view)
        XCTAssertEqual(model.searchDraft, "电影")
        XCTAssertTrue(model.searchTerm.isEmpty)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await settle(view)
        XCTAssertEqual(model.searchTerm, "电影")
        XCTAssertEqual(model.recentSearches, ["电影"])
        func pressEscape() throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            if !host.window.performKeyEquivalent(with: event) { host.window.sendEvent(event) }
        }
        try pressEscape()
        try await settle(view)
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertTrue(field.stringValue.isEmpty)
        XCTAssertTrue(model.searchTerm.isEmpty)
        model.editSearchDraft("下一项")
        try await settle(view)
        XCTAssertEqual(field.stringValue, "下一项", "External draft restoration also updates only the native field")
        field.stringValue = ""
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        try await settle(view)
        XCTAssertTrue(model.searchDraft.isEmpty)
        XCTAssertEqual(model.recentSearches, ["电影"])
        XCTAssertTrue(host.window.makeFirstResponder(field))
        try pressEscape()
        try await settleNavigationChange(view)
        XCTAssertEqual(model.page, "home")
        await model.shutdown()
    }

    @MainActor
    func testExplicitSearchRequestIsConsumedByMountedFieldWithoutResettingQueryOnCatalogAppend() async throws {
        _ = NSApplication.shared
        let model = try makeFixture()
        model.query = "合成影片"
        let navigation = SeatNavigation()
        let host = makeHost(model: model, size: NSSize(width: 1220, height: 820), navigation: navigation)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await settleNavigationChange(host.controller.view)
        XCTAssertFalse(nativeTextFields(in: host.controller.view).contains {
            $0.isEditable && $0.placeholderString == "搜索" && !$0.isHiddenOrHasHiddenAncestor
        })

        XCTAssertTrue(navigation.requestSearch(model: model))
        let requestID = try XCTUnwrap(navigation.searchRequest?.id)
        try await settleNavigationChange(host.controller.view)
        XCTAssertNil(navigation.searchRequest, "The mounted search field must consume the explicit request")
        XCTAssertEqual(model.page, "searchLibrary")
        XCTAssertEqual(model.query, "合成影片")
        let field = try XCTUnwrap(nativeTextFields(in: host.controller.view).first {
            $0.isEditable && $0.placeholderString == "搜索"
        })
        XCTAssertEqual(field.stringValue, model.searchTerm)
        XCTAssertTrue(field.acceptsFirstResponder)
        XCTAssertFalse(field.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(field.window === host.window)
        XCTAssertTrue(host.controller.view.bounds.intersects(field.convert(field.bounds, to: host.controller.view)),
                      "The requested search field must occupy the actual visible host, not only exist in the view tree")
        XCTAssertEqual(field.stringValue, "", "Home search must not inherit the library filter")
        let textEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(host.window.firstResponder === textEditor, "The initial Find command alone must make the field editable")
        textEditor.insertText("未提交草稿", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settleNavigationChange(host.controller.view)
        XCTAssertEqual(model.searchDraft, "未提交草稿")
        let responder = host.window.firstResponder
        let editor = field.currentEditor()
        let nextItem = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"late-page-item","Name":"合成影片 60","Type":"Movie"}"#.utf8))
        model.items.append(nextItem)
        model.total = model.items.count
        try await settleNavigationChange(host.controller.view)

        let updatedField = try XCTUnwrap(nativeTextFields(in: host.controller.view).first {
            $0.isEditable && $0.placeholderString == "搜索"
        })
        XCTAssertTrue(updatedField === field, "A catalog page must not replace the active native search field")
        XCTAssertEqual(updatedField.stringValue, "未提交草稿")
        XCTAssertTrue(model.searchTerm.isEmpty)
        XCTAssertEqual(model.query, "合成影片")
        XCTAssertNil(navigation.searchRequest, "Catalog progress must not enqueue another focus request")
        XCTAssertFalse(navigation.consumeSearchRequest(model: model, requestID: requestID),
                       "The mounted field's completed request must not be consumable twice")
        XCTAssertTrue(host.window.firstResponder === responder, "Catalog progress must preserve the actual responder")
        // An offscreen window need not own a field editor. When AppKit creates
        // one, assert its identity too; real keyboard focus is checked natively.
        if let editor { XCTAssertTrue(updatedField.currentEditor() === editor) }

        // Repeating the command only publishes on SeatNavigation. The field
        // must still observe it without a route change or a new catalog page.
        XCTAssertTrue(host.window.makeFirstResponder(nil))
        XCTAssertTrue(navigation.requestSearch(model: model))
        let superseded = try XCTUnwrap(navigation.searchRequest?.id)
        XCTAssertTrue(navigation.requestSearch(model: model))
        XCTAssertNotEqual(superseded, navigation.searchRequest?.id)
        try await settleNavigationChange(host.controller.view)
        XCTAssertNil(navigation.searchRequest)
        XCTAssertTrue(nativeTextFields(in: host.controller.view).contains { $0 === field })
        XCTAssertEqual(field.stringValue, "未提交草稿")
        XCTAssertEqual(model.searchDraft, field.stringValue)
        XCTAssertTrue(model.searchTerm.isEmpty)
        let activeResponder = try XCTUnwrap(host.window.firstResponder)
        XCTAssertTrue(activeResponder === field || field.currentEditor() === activeResponder)
        let refocused = try XCTUnwrap(field.currentEditor() as? NSTextView)
        refocused.setSelectedRange(NSRange(location: 1, length: 0))
        XCTAssertTrue(navigation.requestSearch(model: model))
        try await settleNavigationChange(host.controller.view)
        XCTAssertEqual(refocused.selectedRange(), NSRange(location: 0, length: field.stringValue.utf16.count))
        XCTAssertTrue(model.searchTerm.isEmpty)
        await model.shutdown()
    }

    @MainActor
    private func tabs(in view: NSView) -> BrowseToolbarTabs.Tabs? {
        if let control = view as? BrowseToolbarTabs.Tabs { return control }
        return view.subviews.lazy.compactMap { self.tabs(in: $0) }.first
    }

    @MainActor
    func testBrowseToolbarNativeGlassButtonsKeepSelectionFocusAndActions() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let model = try makeFixture()
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650),
                            accessibility: (reducedTransparency: false, increasedContrast: false))
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        let control = try XCTUnwrap(tabs(in: view))
        let ids = accessibilityIdentifiers(in: view)
        for id in ["toolbar-tabs", "toolbar-home", "toolbar-favorites"] { XCTAssertTrue(ids.contains(id), id) }
        XCTAssertEqual(control.segmentCount, 2)
        XCTAssertEqual(control.trackingMode, .selectOne)
        XCTAssertEqual(control.segmentDistribution, .fillEqually)
        XCTAssertNil(control.selectedSegmentBezelColor)
        XCTAssertEqual(control.label(forSegment: 0), "首页")
        XCTAssertEqual(control.label(forSegment: 1), "收藏")
        XCTAssertEqual(control.bounds.width, BrowseToolbarTabs.width, accuracy: 0.5)
        if #available(macOS 26, *) {
            XCTAssertEqual(control.borderShape, .capsule)
            XCTAssertEqual(control.controlSize, .extraLarge)
            XCTAssertEqual(control.bounds.height, 36, accuracy: 0.5)
            XCTAssertEqual(control.bounds.height, control.intrinsicContentSize.height, accuracy: 0.5)
        }
        #if compiler(>=6.4)
        if #available(macOS 27, *) { XCTAssertEqual(control.role, .tabs) }
        #endif
        func checkLabels(_ selected: Int) throws {
            XCTAssertEqual(control.selectedSegment, selected)
            let tree = nodes(in: view)
            var segments: [CGRect] = []
            for (index, key) in ["home", "favorites"].enumerated() {
                let matching = tree.filter { ($0 as AnyObject).accessibilityIdentifier?() == "toolbar-" + key }
                XCTAssertEqual(matching.count, 1)
                let radio = try XCTUnwrap(matching.first)
                XCTAssertEqual((radio as AnyObject).accessibilityRole?(), .radioButton)
                XCTAssertEqual(name(radio), control.label(forSegment: index))
                XCTAssertEqual((radio.value(forKey: "accessibilityValue") as? NSNumber)?.boolValue, index == selected)
                let frame = try XCTUnwrap((radio as AnyObject).accessibilityFrame?())
                XCTAssertGreaterThanOrEqual(frame.width, 48)
                if #available(macOS 26, *) { XCTAssertGreaterThanOrEqual(frame.height, 34) }
                segments.append(frame)
            }
            XCTAssertLessThanOrEqual(segments[0].maxX, segments[1].minX)
        }
        try checkLabels(0)
        // Neither action originates in the native segmented control. It must
        // still mirror route changes, including the values VoiceOver reads.
        model.navigate(to: "favorites")
        try await settleNavigationChange(view)
        XCTAssertTrue(tabs(in: view) === control)
        try checkLabels(1)
        model.navigateBack()
        try await settleNavigationChange(view)
        XCTAssertTrue(tabs(in: view) === control)
        try checkLabels(0)
        let favorite = try XCTUnwrap(nodes(in: view).first {
            ($0 as AnyObject).accessibilityIdentifier?() == "toolbar-favorites"
        })
        _ = (favorite as AnyObject).accessibilityPerformPress?()
        try await settle(view)
        XCTAssertEqual(model.page, "favorites")
        try checkLabels(1)
        XCTAssertTrue(tabs(in: view) === control)
        XCTAssertTrue(host.window.makeFirstResponder(control))
        func arrow(_ right: Bool) throws {
            let character = right ? "\u{f703}" : "\u{f702}"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: host.window.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: right ? 124 : 123))
            control.keyDown(with: event)
        }
        try arrow(false)
        try await settle(view)
        XCTAssertEqual(model.page, "home")
        XCTAssertTrue(host.window.firstResponder === control)
        try checkLabels(0)
        try arrow(true)
        try await settle(view)
        XCTAssertEqual(model.page, "favorites")
        try checkLabels(1)
        model.navigate(to: "home")
        try await settle(view)
        try checkLabels(0)
        model.launchingPlayback = true
        try await settle(view)
        XCTAssertFalse(control.isEnabled)
        try arrow(true)
        _ = (favorite as AnyObject).accessibilityPerformPress?()
        try await settle(view)
        XCTAssertEqual(model.page, "home")
        try checkLabels(0)
        await model.shutdown()
    }

    @MainActor
    func testToolbarRetainsClickableTitlesWhenAccessibilityDisablesGlass() async throws {
        for reduceTransparency in [true, false] {
            let model = try makeFixture()
            let host = makeHost(model: model, size: NSSize(width: 930, height: 650),
                                accessibility: (reduceTransparency, !reduceTransparency))
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            try await settle(view)
            let control = try XCTUnwrap(tabs(in: view))
            let cell = try XCTUnwrap(control.cell as? NSSegmentedCell)
            let segments = try XCTUnwrap(cell.accessibilityChildren() as? [NSObject])
            XCTAssertEqual(segments.map(name), ["首页", "收藏"])
            XCTAssertEqual(control.selectedSegment, 0)
            _ = (segments[1] as AnyObject).accessibilityPerformPress?()
            try await settle(view)
            XCTAssertEqual(model.page, "favorites")
            XCTAssertEqual(control.selectedSegment, 1)
            XCTAssertEqual((cell.accessibilityChildren() as? [NSObject])?.map(name), ["首页", "收藏"])
            await model.shutdown()
        }
    }

    @MainActor
    func testRecommendationTextUsesItsOwnLineBreaksWhenTheDetailWidthChanges() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        for (id, title) in [("short", "雨后"), ("lightening", "雨后"), ("darkening", "雨后"), ("wrap", "绝妙旅程之天空的尽头"),
                            ("truncate", String(repeating: "雨后的城市里发生了什么", count: 8))] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            let model = fixture.model
            var row = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
            row["Name"] = title
            let changingTone = id == "lightening" || id == "darkening"
            let preview: NSColor = changingTone ? (id == "lightening" ? .black : .white) : .blue
            let replacement = try solidArtwork(id == "lightening" ? .white : .black)
            fixture.server.configureArtwork(try solidArtwork(preview), itemID: id, delay: 0)
            BrowseLayoutURLProtocol.handler = { request in
                switch request.url?.path {
                case "/Users/fixture-user/Items": return .init(body: ["Items": [row], "TotalRecordCount": 1])
                case "/Users/fixture-user/Items/" + id: return .init(body: row)
                default:
                    var reply = fixture.server.reply(to: request)
                    if changingTone, request.url?.query?.contains("MaxWidth=2560") == true {
                        reply.imageData = replacement
                    }
                    return reply
                }
            }
            let presentation = DetailPresentation()
            var frames: [String: CGRect] = [:]
            let size = NSSize(width: 1607, height: 978)
            let host = makeHost(model: model, size: size, detailPresentation: presentation,
                                sidebarReport: { frames = $0 }, animateCarousel: true)
            defer { host.window.contentViewController = nil; host.window.close() }
            let visit = HeroVisit()
            if changingTone { visit.install(on: host.controller) }
            host.window.alphaValue = 0
            host.window.setFrameOrigin(NSPoint(x: -32000, y: -32000))
            host.window.orderFront(nil)
            let view = host.controller.view
            model.refresh()
            try await waitUntil("Load the recommendation without a logo") {
                frames["home-hero-title"] != nil && model.windowPalette?.itemID == id
            }
            try await settleNavigationChange(view)
            let home = try XCTUnwrap(frames["home-hero-title"])
            func follow(_ action: String) async throws {
                if changingTone {
                    visit.clock.fraction = 0.1
                    defer { visit.clock.fraction = nil }
                    try pressAction(action, in: view)
                    try await settleNavigationChange(view)
                    var prior: HeroInk?
                    for step in [0.1, 0.4, 0.49, 0.5, 0.51, 0.6, 0.9] {
                        visit.clock.fraction = step
                        try await settle(view)
                        let image = try heroInk(XCTUnwrap(frames["moving-hero-title"]), in: view)
                        let reds = stride(from: 0, to: image.pixels.count, by: 4).map { image.pixels[$0] }.sorted()
                        // A uniform gray blend would hide the title on the
                        // dissolving backdrop. A hard switch changes all glyphs at once.
                        let background = Int(reds[reds.count / 2])
                        let contrast = max(background - Int(reds[reds.count / 50]),
                                           Int(reds[reds.count * 49 / 50]) - background)
                        XCTAssertGreaterThan(contrast, 75, "\(id) \(action) \(step)")
                        if (0.49...0.51).contains(step) {
                            if let prior {
                                XCTAssertLessThan(image.difference(from: prior), 15, "\(id) \(action)")
                            }
                            prior = image
                        }
                    }
                    visit.clock.fraction = nil
                    try await waitUntil("Complete the change of ink") { !presentation.isTransitioning }
                    try await settle(view)
                    XCTAssertNil(frames["moving-hero-title"])
                    return
                }
                try pressAction(action, in: view)
                let deadline = ProcessInfo.processInfo.systemUptime + 3
                var singleTitleMoved = false
                var maximumInk = 0.0
                while presentation.isTransitioning && ProcessInfo.processInfo.systemUptime < deadline {
                    try await Task.sleep(for: .milliseconds(16))
                    view.layoutSubtreeIfNeeded()
                    singleTitleMoved = singleTitleMoved || frames["moving-hero-title"] != nil
                    if id != "truncate" {
                        // Both endpoints leave these strips clear. A short title crosses
                        // the gap above it. A wrapped title must stay out of the year column.
                        var strip = id == "short"
                            ? CGRect(x: home.minX + 6, y: home.minY - 8, width: 72, height: 8)
                            : CGRect(x: home.minX + 306, y: home.minY - 56, width: 100, height: 24)
                        if !view.isFlipped { strip.origin.y = size.height - strip.maxY }
                        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: strip))
                        view.cacheDisplay(in: strip, to: rep)
                        let pixels = try sRGBPixels(rep)
                        let ink = stride(from: 0, to: pixels.count, by: 4).filter { pixels[$0] > 180 }.count
                        maximumInk = max(maximumInk, Double(ink) / Double(rep.pixelsWide * rep.pixelsHigh))
                    }
                }
                XCTAssertFalse(presentation.isTransitioning)
                if id == "short" {
                    XCTAssertGreaterThan(maximumInk, 0.1, "A short heading must travel continuously on \(action)")
                } else if id == "wrap" {
                    XCTAssertLessThan(maximumInk, 0.02, "The heading must not intrude into the summary on \(action)")
                }
                XCTAssertTrue(singleTitleMoved, "The title must remain present on \(action) for \(id)")
                try await settle(view)
                XCTAssertNil(frames["moving-hero-title"])
            }
            try await follow("home-featured-detail")
            let detail = try XCTUnwrap(frames["detail-hero-title"])
            if changingTone {
                XCTAssertEqual(home.size, detail.size)
                try await settleNavigationChange(view)
                let title = detail.integral
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: title))
                view.cacheDisplay(in: title, to: bitmap)
                let contrast = try renderedContrast(bitmap, in: CGRect(origin: .zero, size: title.size),
                                                     viewSize: title.size, darkGlyphs: id == "lightening")
                XCTAssertGreaterThanOrEqual(contrast, 4.5, "Detail must use the upgraded picture's ink")
            } else if id == "short" { XCTAssertEqual(home.size, detail.size) }
            else { XCTAssertGreaterThan(detail.height, home.height + 30) }
            try await follow("toolbar-back")
            XCTAssertEqual(frames["home-hero-title"], home)
            XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
            await model.shutdown()
        }
    }

    // Hold the actual navigation transaction at fixed progress values. A late
    // display tick must not let the test skip the middle of a transition.
    private final class HeroClock: NSObject, CustomAnimation, @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double?
        var fraction: Double? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }

        func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
            fraction.map { value.scaled(by: $0) }
        }
    }

    private struct HeroPage: Equatable {
        var boxes: [String: CGRect] = [:]
        var text: [String: String] = [:]

        init(_ title: FilmHeroBounds.Title?, _ labels: [FilmHeroCopyField: FilmHeroBounds.Label], _ proxy: GeometryProxy) {
            if let title { boxes["title"] = proxy[title.bounds] }
            for (key, slot) in labels {
                boxes[key.rawValue] = proxy[slot.bounds]
                text[key.rawValue] = slot.text
            }
        }
    }

    @MainActor
    private final class HeroVisit {
        let clock = HeroClock()
        var home: HeroPage?
        var detail: HeroPage?

        func install(on controller: NSHostingController<AnyView>) {
            controller.rootView = AnyView(controller.rootView
                .backgroundPreferenceValue(FilmHeroBounds.self) { bounds in
                    GeometryReader { proxy in
                        Color.clear
                            .onChange(of: HeroPage(bounds.home, bounds.homeFields, proxy), initial: true) { _, page in
                                self.home = page
                            }
                            .onChange(of: HeroPage(bounds.detail, bounds.detailFields, proxy), initial: true) { _, page in
                                self.detail = page
                            }
                    }
                }
                .transaction { transaction in
                    if self.clock.fraction != nil && transaction.animation != nil {
                        transaction.animation = Animation(self.clock)
                    }
                })
        }
    }

    // Capture the rendered region, including clipping. Compare pixels in the
    // local coordinate system so motion itself does not count as a change.
    private struct HeroInk {
        let width: Int
        let height: Int
        let scale: CGFloat
        let pixels: [UInt8]

        var center: [UInt8] {
            let index = (width * (height / 2) + width / 2) * 4
            return Array(pixels[index..<(index + 3)])
        }

        func difference(from other: Self) -> Double {
            let w = min(width, other.width), h = min(height, other.height)
            var sum = 0
            for y in 0..<h {
                for x in 0..<w {
                    let a = Int(pixels[(y * width + x) * 4])
                    let b = Int(other.pixels[(y * other.width + x) * 4])
                    sum += abs(a - b)
                }
            }
            return Double(sum) / Double(w * h)
        }

        var lines: (count: Int, bottom: CGFloat) {
            var count = 0, last = -height
            for y in 0..<height {
                var ink = 0
                for x in 0..<width where pixels[(y * width + x) * 4] > 150 { ink += 1 }
                guard ink >= 3 else { continue }
                if CGFloat(y - last) > 4 * scale { count += 1 }
                last = y
            }
            return (count, CGFloat(last + 1) / scale)
        }
    }

    private func heroCaptureRegion(_ region: CGRect, toBacking: (CGRect) -> CGRect,
                                   fromBacking: (CGRect) -> CGRect) -> CGRect {
        fromBacking(toBacking(region).integral)
    }

    func testHeroCaptureUsesBackingGridWithoutHidingActualInkChanges() {
        let region = CGRect(x: 663.5, y: 576.5, width: 49.5, height: 16)
        for scale: CGFloat in [1, 2] {
            let toBacking = CGAffineTransform(scaleX: scale, y: scale)
            let fromBacking = toBacking.inverted()
            let aligned = heroCaptureRegion(region,
                toBacking: { $0.applying(toBacking) },
                fromBacking: { $0.applying(fromBacking) })
            let physical = aligned.applying(toBacking)
            XCTAssertEqual(physical, physical.integral)
            XCTAssertTrue(aligned.contains(region))
            if scale == 2 {
                // Half a logical point is one real pixel on Retina. Do not
                // introduce a padding pixel before comparing local glyph ink.
                XCTAssertEqual(aligned, region)
                XCTAssertEqual(physical.width, 99)
            } else {
                XCTAssertEqual(aligned, region.integral)
            }
        }

        // Preserve the original absolute pixel-difference metric. A genuine
        // glyph shift in a correctly aligned crop must remain a hard cut.
        func glyph(offset: Int) -> HeroInk {
            let width = 20, height = 10
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            for y in 1..<9 {
                for x in (5 + offset)..<(10 + offset) {
                    pixels[(y * width + x) * 4] = 255
                }
            }
            return HeroInk(width: width, height: height, scale: 1, pixels: pixels)
        }
        XCTAssertEqual(glyph(offset: 0).difference(from: glyph(offset: 0)), 0)
        XCTAssertGreaterThan(glyph(offset: 0).difference(from: glyph(offset: 3)), 15)
    }

    @MainActor
    private func heroInk(_ rect: CGRect, in view: NSView) throws -> HeroInk {
        // Keep the original viewport assertion. Align the actual sample to
        // backing pixels, not whole logical points: on a Retina window, a
        // half-point translation is an exact pixel, and rect.integral would
        // add an alternating left padding pixel to otherwise identical ink.
        XCTAssertTrue(view.bounds.contains(rect.integral), "Moving text left the viewport: \(rect)")
        var region = rect
        if !view.isFlipped { region.origin.y = view.bounds.height - region.maxY }
        region = heroCaptureRegion(region, toBacking: view.convertToBacking, fromBacking: view.convertFromBacking)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: region))
        view.cacheDisplay(in: region, to: bitmap)
        return HeroInk(width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                       scale: CGFloat(bitmap.pixelsHigh) / region.height, pixels: try sRGBPixels(bitmap))
    }

    @MainActor
    func testExpandedHeroAndSelectedVersionReturnWithoutMidpointCuts() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let id = "expanded-hero"
        var row = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
        row["CommunityRating"] = 8.4
        row["RunTimeTicks"] = 54_000_000_000
        row["Overview"] = (1...13).map { "第\($0)行 一段展开后才能读完的简介" }.joined(separator: "\n")
        row["ImageTags"] = ["Logo": "banner"]
        row["ProductionYear"] = nil
        var full = row
        full["ProductionYear"] = 2026
        full["ImageTags"] = ["Logo": "poster"]
        full["MediaSources"] = [["Id": "short", "Name": "影院版", "RunTimeTicks": 54_000_000_000],
                                ["Id": "long", "Name": "加长版", "RunTimeTicks": 72_000_000_000]]
        full["CommunityRating"] = 9.7
        fixture.server.configureArtwork(try solidArtwork(.black), itemID: id, delay: 0)
        func logo(_ color: NSColor) throws -> Data {
            let image = NSImage(size: NSSize(width: 240, height: 60), flipped: false) { rect in
                color.setFill()
                rect.insetBy(dx: 36, dy: 10).fill()
                return true
            }
            return try XCTUnwrap(image.tiffRepresentation)
        }
        fixture.server.configureArtwork(try logo(.magenta), itemID: id, delay: 0, type: .logo)
        let replacement = try logo(.cyan)
        BrowseLayoutURLProtocol.handler = { request in
            switch request.url?.path {
            case "/Users/fixture-user/Items": return .init(body: ["Items": [row], "TotalRecordCount": 1])
            case "/Users/fixture-user/Items/" + id: return .init(body: full)
            default:
                var reply = fixture.server.reply(to: request)
                if request.url?.path == "/Items/\(id)/Images/Logo", request.url?.query?.contains("poster") == true {
                    reply.imageData = replacement
                }
                return reply
            }
        }
        let presentation = DetailPresentation()
        var frames: [String: CGRect] = [:]
        let visit = HeroVisit()
        let host = makeHost(model: model, size: NSSize(width: 1400, height: 1000), detailPresentation: presentation,
                            sidebarReport: { frames = $0 }, animateCarousel: true)
        defer { visit.clock.fraction = nil; host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        visit.install(on: host.controller)
        host.window.orderBack(nil)
        model.refresh()
        try await waitUntil("Load a banner with a long summary") {
            frames["home-hero-metadata"] != nil && model.windowPalette?.itemID == id
        }
        try await settleNavigationChange(view)
        try pressAction("home-featured-detail", in: view)
        try await waitUntil("Load both cuts") { !model.detailLoading && frames["detail-version-strip"] != nil && !presentation.isTransitioning }
        try await settleNavigationChange(view)
        try pressAction("detail-version-option-1", in: view)
        try pressAction("episode-overview-expansion", in: view)
        try await settleNavigationChange(view)
        let home = try XCTUnwrap(visit.home), detail = try XCTUnwrap(visit.detail)
        XCTAssertEqual(home.text["duration"], "90 分钟")
        XCTAssertEqual(detail.text["duration"], "120 分钟")
        XCTAssertNotEqual(try XCTUnwrap(home.text["rating"]), try XCTUnwrap(detail.text["rating"]))
        XCTAssertNil(home.text["year"])
        XCTAssertEqual(detail.text["year"], "2026")
        XCTAssertGreaterThan(try XCTUnwrap(detail.boxes["overview"]).height, 240)
        XCTAssertEqual(model.detail?.artworkSources(for: .detailBackdrop),
                       model.homeRecommendations.first?.artworkSources(for: .detailBackdrop))

        func follow(_ action: String, entering: Bool) async throws {
            visit.clock.fraction = 0.1
            defer { visit.clock.fraction = nil }
            try pressAction(action, in: view)
            if entering {
                try await waitUntil("The same picture receives its new logo and score") {
                    frames["detail-hero-logo"] != nil &&
                    visit.detail?.text["rating"] == detail.text["rating"] && !model.detailLoading
                }
            }
            var middle: [String: [HeroInk]] = [:]
            var logos: [[UInt8]] = []
            var lastLines: (count: Int, bottom: CGFloat)?
            for step in [0.1, 0.4, 0.49, 0.5, 0.51, 0.6, 0.9] {
                visit.clock.fraction = step
                try await settle(view)
                XCTAssertTrue(presentation.isTransitioning && presentation.motion.stationary)
                let p = entering ? step : 1 - step
                func sample(_ field: String) throws -> HeroInk {
                    try heroInk(XCTUnwrap(frames["moving-hero-" + field], "\(field) missing at \(step)"), in: view)
                }
                let title = try sample("title")
                logos.append(title.center)
                let overview = try XCTUnwrap(frames["moving-hero-overview"])
                let lines = try sample("overview").lines
                let start = try XCTUnwrap(home.boxes["overview"]).height
                let end = try XCTUnwrap(detail.boxes["overview"]).height
                XCTAssertEqual(overview.height, start + (end - start) * p, accuracy: 2)
                XCTAssertGreaterThan(lines.bottom, overview.height - 25, "Empty lines appeared at \(step)")
                if (0.49...0.51).contains(step) {
                    if let lastLines {
                        XCTAssertLessThanOrEqual(abs(lastLines.count - lines.count), 1)
                        XCTAssertLessThan(abs(lastLines.bottom - lines.bottom), 25)
                    }
                    lastLines = lines
                    for field in ["rating", "duration", "title"] {
                        let image = try sample(field)
                        XCTAssertGreaterThan(image.lines.count, 0, "Missing \(field) at \(step)")
                        middle[field, default: []].append(image)
                    }
                }
                if p > 0.85 {
                    XCTAssertEqual(try sample("year").lines.count, 1, "Detail-only year should be visible")
                } else if abs(p - 0.6) < 0.001 {
                    XCTAssertEqual(try sample("year").lines.count, 0, "Leave room before fading in the year")
                }
            }
            for (field, images) in middle {
                for (a, b) in zip(images, images.dropFirst()) {
                    XCTAssertLessThan(a.difference(from: b), 15, "Hard cut in \(field) on \(action)")
                }
            }
            let ends = entering ? logos : Array(logos.reversed())
            let banner = try XCTUnwrap(ends.first), poster = try XCTUnwrap(ends.last)
            XCTAssertGreaterThan(banner[0], 220)
            XCTAssertLessThan(banner[1], 30)
            XCTAssertGreaterThan(poster[1], 220)
            XCTAssertLessThan(poster[0], 30)
            XCTAssertTrue(ends.allSatisfy { $0[2] > 210 }, "The common blue channel must not flash")
            visit.clock.fraction = nil
            try await waitUntil("Complete the controlled transition") { !presentation.isTransitioning }
            try await settleNavigationChange(view)
        }
        try await follow("toolbar-back", entering: false)
        XCTAssertEqual(visit.home?.text["duration"], "90 分钟")
        try await follow("home-featured-detail", entering: true)
        XCTAssertGreaterThan(try XCTUnwrap(visit.detail?.boxes["overview"]).height, 240)
        await model.shutdown()
    }

    @MainActor
    func testRecommendationFieldsStayVisibleDuringEntryAndBack() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let id = "moving-copy"
        var row = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
        row["CommunityRating"] = 8.4
        row["RunTimeTicks"] = 54_000_000_000
        row["Genres"] = ["Drama", "Science Fiction"]
        row["OfficialRating"] = "PG"
        row["Overview"] = String(repeating: "这是一段足够长、需要换行的简介。", count: 10)
        fixture.server.configureArtwork(try solidArtwork(.black), itemID: id, delay: 0)
        BrowseLayoutURLProtocol.handler = { request in
            switch request.url?.path {
            case "/Users/fixture-user/Items": return .init(body: ["Items": [row], "TotalRecordCount": 1])
            case "/Users/fixture-user/Items/" + id: return .init(body: row)
            default: return fixture.server.reply(to: request)
            }
        }
        let presentation = DetailPresentation()
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1400, height: 870), detailPresentation: presentation,
                            sidebarReport: { frames = $0 }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        let visit = HeroVisit()
        visit.install(on: host.controller)
        host.window.orderBack(nil)
        model.refresh()
        try await waitUntil("Load a banner with all five shared fields") {
            frames["home-hero-metadata"] != nil && model.windowPalette?.itemID == id
        }
        let fields = ["title", "rating", "year", "kind", "duration", "overview"]
        // The six labels exist on both pages in this fixture. Only the
        // mounting and unmounting transactions can have no overlay.
        func follow(_ action: String, width: CGFloat) async throws -> [[String: CGRect]] {
            var samples: [[String: CGRect]] = []
            visit.clock.fraction = 0.05
            defer { visit.clock.fraction = nil }
            try pressAction(action, in: view)
            try await waitUntil("Mount the moving title before sampling") { frames["moving-hero-title"] != nil }
            for index in 1...19 {
                visit.clock.fraction = Double(index) / 20
                try await settle(view)
                XCTAssertTrue(presentation.isTransitioning)
                var sample: [String: CGRect] = [:]
                for key in fields {
                    let context = "\(action) at \(width), step \(index), \(key)"
                    let rect = try XCTUnwrap(frames["moving-hero-" + key], context)
                    XCTAssertFalse(sample.values.contains { $0.intersects(rect.insetBy(dx: 1, dy: 1)) }, context)
                    let ink = try heroInk(rect, in: view)
                    let bright = stride(from: 0, to: ink.pixels.count, by: 4).count { ink.pixels[$0] > 160 }
                    XCTAssertGreaterThan(bright, ink.width * ink.height / 100, context)
                    sample[key] = rect
                }
                samples.append(sample)
                if index == 10 { try savePreviewIfRequested(view, name: "hero-copy-\(Int(width))-\(action)") }
            }
            visit.clock.fraction = nil
            try await waitUntil("Unmount the finished transition") { !presentation.isTransitioning }
            try await settleNavigationChange(view)
            XCTAssertTrue(fields.allSatisfy { frames["moving-hero-" + $0] == nil })
            return samples
        }
        for width: CGFloat in [1400, 760] {
            host.window.setContentSize(.init(width: width, height: 870))
            try await settleNavigationChange(view)
            let home = try XCTUnwrap(visit.home).boxes
            let entering = try await follow("home-featured-detail", width: width)
            let detail = try XCTUnwrap(visit.detail).boxes
            let returning = try await follow("toolbar-back", width: width)
            XCTAssertEqual(visit.home?.boxes, home)
            for key in fields {
                let a = try XCTUnwrap(home[key]), b = try XCTUnwrap(detail[key])
                let distance = hypot(a.minX - b.minX, a.minY - b.minY)
                for sequence in [entering, Array(returning.reversed())] {
                    let path = [a] + (try sequence.map { try XCTUnwrap($0[key]) }) + [b]
                    let context = "\(width) \(key) \(path.map { $0.origin })"
                    for (from, to) in zip(path, path.dropFirst()) {
                        XCTAssertLessThan(hypot(to.minX - from.minX, to.minY - from.minY), 0.3 * distance + 4, context)
                        XCTAssertGreaterThanOrEqual(to.minX, min(a.minX, b.minX) - 2, context)
                        XCTAssertLessThanOrEqual(to.minX, max(a.minX, b.minX) + 2, context)
                    }
                    if distance > 10 {
                        XCTAssertTrue(path.contains {
                            hypot($0.minX - a.minX, $0.minY - a.minY) > distance * 0.2 &&
                            hypot($0.minX - b.minX, $0.minY - b.minY) > distance * 0.2
                        }, context)
                    }
                }
            }
        }
        // Reverse before entry completes. The outgoing detail preference
        // disappears immediately and must not leave any moving copy behind.
        try pressAction("home-featured-detail", in: view)
        try await waitUntil("The first animated frame mounts the history control") {
            view.layoutSubtreeIfNeeded()
            return frames["moving-hero-year"] != nil && frames["toolbar-history"] != nil
        }
        XCTAssertTrue(presentation.isTransitioning)
        try pressAction("toolbar-back", in: view)
        try await waitUntil("A rapid reversal restores the original banner") {
            view.layoutSubtreeIfNeeded()
            return model.detail == nil && !presentation.isTransitioning && frames["home-hero-metadata"] != nil
        }
        XCTAssertTrue(fields.allSatisfy { frames["moving-hero-" + $0] == nil })
        await model.shutdown()
    }

    @MainActor
    func testOneLogoTravelsBetweenBannerAndDetailInBothDirections() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let id = "moving-logo"
        var row = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
        row["ImageTags"] = ["Logo": id]
        let logo = NSImage(size: NSSize(width: 240, height: 60), flipped: false) { rect in
            NSColor.magenta.setFill()
            rect.insetBy(dx: 36, dy: 10).fill()
            return true
        }
        fixture.server.configureArtwork(try solidArtwork(.white), itemID: id, delay: 0)
        fixture.server.configureArtwork(try XCTUnwrap(logo.tiffRepresentation), itemID: id, delay: 0, type: .logo)
        BrowseLayoutURLProtocol.handler = { request in
            switch request.url?.path {
            case "/Users/fixture-user/Items": return .init(body: ["Items": [row], "TotalRecordCount": 1])
            case "/Users/fixture-user/Items/" + id: return .init(body: row)
            default: return fixture.server.reply(to: request)
            }
        }

        let presentation = DetailPresentation()
        var frames: [String: CGRect] = [:]
        let size = NSSize(width: 1607, height: 978)
        let host = makeHost(model: model, size: size, detailPresentation: presentation,
                            sidebarReport: { frames = $0 }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.setFrameOrigin(NSPoint(x: -32000, y: -32000))
        host.window.alphaValue = 0
        host.window.orderFront(nil)
        let view = host.controller.view
        model.refresh()
        try await waitUntil("Load the real logo before the press") {
            frames["home-hero-logo"] != nil && model.windowPalette?.itemID == id
        }
        try await settleNavigationChange(view)
        let home = try XCTUnwrap(frames["home-hero-logo"])
        let metadata = try XCTUnwrap(frames["home-hero-metadata"])
        host.window.setContentSize(NSSize(width: size.width, height: size.height - 100))
        try await settleNavigationChange(view)
        XCTAssertEqual(try XCTUnwrap(frames["home-hero-logo"]).maxY, home.maxY - 100, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(frames["home-hero-metadata"]).minY, metadata.minY - 100, accuracy: 1)
        host.window.setContentSize(size)
        try await settleNavigationChange(view)
        XCTAssertEqual(frames["home-hero-logo"], home)

        // A narrow strip through both positions makes it practical to sample
        // many real frames. A dissolve shows two disconnected bands here.
        let strip = CGRect(x: floor(home.midX), y: floor(home.minY) - 110, width: 12, height: 280)
        var backgroundLevels = [CGFloat]()
        func logoCenter() throws -> CGFloat {
            var rect = strip
            if !view.isFlipped { rect.origin.y = size.height - strip.maxY }
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
            view.cacheDisplay(in: rect, to: rep)
            let data = try sRGBPixels(rep)
            let scale = CGFloat(rep.pixelsHigh) / strip.height
            let rows = (0..<rep.pixelsHigh).filter { y in
                let i = (y * rep.pixelsWide + rep.pixelsWide / 2) * 4
                return data[i] > 80 && data[i + 1] < 70 && data[i + 2] > 140
            }
            let first = try XCTUnwrap(rows.first), last = try XCTUnwrap(rows.last)
            XCTAssertEqual(CGFloat(last - first + 1) / scale, home.height * 2 / 3, accuracy: 2,
                           "There must be a single legible logo, with no ghost at either endpoint")
            let center = strip.minY + CGFloat(first + last + 1) / (2 * scale)
            // A magenta mark on white needs a dark field. Sample inside its
            // transparent margin while both endpoints are dissolving.
            let margin = CGRect(x: floor(home.minX + 8), y: floor(center), width: 3, height: 3)
            var probe = margin
            if !view.isFlipped { probe.origin.y = size.height - margin.maxY }
            let backing = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: probe))
            view.cacheDisplay(in: probe, to: backing)
            let color = try renderedColor(backing, at: CGPoint(x: 1, y: 1), viewSize: probe.size)
            backgroundLevels.append(color.greenComponent)
            return center
        }
        func follow(_ action: String) async throws -> [CGFloat] {
            var centers = [try logoCenter()]
            try pressAction(action, in: view)
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while presentation.isTransitioning && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(16))
                view.layoutSubtreeIfNeeded()
                centers.append(try logoCenter())
            }
            XCTAssertFalse(presentation.isTransitioning)
            try await settle(view)
            centers.append(try logoCenter())
            XCTAssertNil(frames["moving-hero-title"])
            return centers
        }

        let entering = try await follow("home-featured-detail")
        let detail = try XCTUnwrap(frames["detail-hero-logo"])
        let returning = try await follow("toolbar-back")
        XCTAssertGreaterThan(home.midY - detail.midY, 40)
        let darkest = try XCTUnwrap(backgroundLevels.min())
        let brightest = try XCTUnwrap(backgroundLevels.max())
        XCTAssertLessThan(brightest, 0.30, "The moving title must stay on a contrasting field")
        XCTAssertLessThan(brightest - darkest, 0.10, "The title gradient must not flash during the handoff: \(backgroundLevels)")
        for positions in [entering, Array(returning.reversed())] {
            XCTAssertEqual(try XCTUnwrap(positions.first), home.midY, accuracy: 2)
            XCTAssertEqual(try XCTUnwrap(positions.last), detail.midY, accuracy: 2)
            XCTAssertTrue(positions.contains { $0 < home.midY - 3 && $0 > detail.midY + 3 }, "\(positions)")
            XCTAssertTrue(zip(positions, positions.dropFirst()).allSatisfy { $0 + 2 >= $1 }, "\(positions)")
        }
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
        await model.shutdown()
    }

    @MainActor
    func testHomeTabsLeaveOnTheFirstDetailLayoutDuringTheHeroDissolve() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let presentation = DetailPresentation()
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 930, height: 700), detailPresentation: presentation,
                            sidebarReport: { frames = $0 }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        model.refresh()
        try await waitUntil("Load the home recommendation") { model.homeContentReady && !model.homeRecommendations.isEmpty }
        try await settleNavigationChange(view)
        let oldTabs = try XCTUnwrap(tabs(in: view))
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("toolbar-library"))
        let tabFrame = try XCTUnwrap(frames["toolbar-tabs"])
        let movie = try XCTUnwrap(model.homeRecommendations.first)
        let button = try XCTUnwrap(nodes(in: view).first {
            ($0 as AnyObject).accessibilityRole?() == .button && name($0) == "查看推荐 \(movie.name) 详情"
        })
        XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
        try await waitUntil("Observe the first layout with a back button") {
            view.layoutSubtreeIfNeeded()
            return model.detail?.id == movie.id && frames["toolbar-history"] != nil && frames["toolbar-tabs"] == nil
        }
        XCTAssertTrue(presentation.motion.stationary)
        XCTAssertTrue(presentation.isTransitioning, "Keep the hero animated while replacing its toolbar")
        XCTAssertLessThan(try XCTUnwrap(frames["toolbar-history"]).maxX, tabFrame.minX,
                          "A new history direction must not borrow space from the tabs")
        // Preferences already omit outgoing controls during a fade. Check the
        // actual AppKit hierarchy so the test catches two menus painted together.
        XCTAssertFalse(oldTabs.isDescendant(of: view), "Home tabs must not cover the detail title and Back")
        XCTAssertNil(frames["toolbar-library"])
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("toolbar-library"))
        try await waitUntil("Complete the detail entrance") { !presentation.isTransitioning }
        try pressAction("toolbar-back", in: view)
        try await waitUntil("Restore the native tabs on Back") {
            view.layoutSubtreeIfNeeded()
            return model.detail == nil && self.tabs(in: view) != nil && frames["toolbar-library"] != nil
        }
        XCTAssertTrue(model.canNavigateForward)
        let restored = accessibilityIdentifiers(in: view)
        XCTAssertTrue(restored.contains("toolbar-library"))
        XCTAssertFalse(restored.contains("toolbar-back"))
        try await chooseToolbarAction("前进", in: view)
        try await waitUntil("Forward during the return must reopen the film") {
            model.detail?.id == movie.id && !presentation.isTransitioning
        }
        try await waitUntil("Forward restores the detail toolbar") {
            view.layoutSubtreeIfNeeded()
            return frames["toolbar-history"] != nil && self.tabs(in: view) == nil
        }
        XCTAssertTrue(model.detailFromHero)
        try pressAction("toolbar-back", in: view)
        try await waitUntil("Return to the same recommendation a second time") {
            view.layoutSubtreeIfNeeded()
            return model.detail == nil && self.tabs(in: view) != nil && frames["toolbar-library"] != nil
        }
        XCTAssertTrue(presentation.motion.stationary, "Forward must not turn the second hero return into a card transition")
        XCTAssertNil(presentation.returnFocusRequest, "History must not resurrect the original keyboard action")
        await model.shutdown()
    }

    @MainActor
    func testFreshRecommendationResetsOnlyItsOwnSeasonPositions() throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let connection = try XCTUnwrap(fixture.model.connection)
        var other = connection
        other.userID = "different-user"
        let memory = BrowseScrollMemory()
        let seasons = ["", "season-1", "season-2"].map {
            BrowseScrollMemory.recommendationScope(connection, itemID: "show", seasonID: $0)
        }
        let preserved = [
            BrowseScrollMemory.recommendationScope(other, itemID: "show", seasonID: "season-1"),
            BrowseScrollMemory.recommendationScope(connection, itemID: "show|extra", seasonID: "season-1"),
            "\(connection.id.uuidString)|show|season-1|detail",
            "\(connection.id.uuidString)|show|season-1|episodes"
        ]
        for scope in seasons + preserved { memory.record(200, for: scope) }
        memory.beginRecommendation(connection, itemID: "show")
        for scope in seasons { XCTAssertNil(memory.position(for: scope)) }
        for scope in preserved { XCTAssertEqual(memory.position(for: scope), 200) }
    }

    @MainActor
    func testNewRecommendationClickStartsAtTopAfterScrollingWhileHistoryKeepsItsPosition() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let id = "hero-scroll"
        let row = detailArtworkMovie(id: id, hasBackdrop: true, hasPoster: false)
        let delivery = DispatchQueue(label: "hold-reopened-recommendation")
        fixture.server.configureArtwork(try solidArtwork(.blue))
        BrowseLayoutURLProtocol.handler = { request in
            switch request.url?.path {
            case "/Users/fixture-user/Items":
                return .init(body: ["Items": [row], "TotalRecordCount": 1])
            case "/Users/fixture-user/Items/hero-scroll":
                return .init(body: row, deliveryQueue: delivery)
            default: return fixture.server.reply(to: request)
            }
        }
        let presentation = DetailPresentation()
        let host = makeHost(model: model, size: NSSize(width: 1000, height: 500),
                            detailPresentation: presentation, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.alphaValue = 0
        host.window.setFrameOrigin(NSPoint(x: -32000, y: -32000))
        host.window.orderFront(nil)
        let view = host.controller.view
        model.refresh()
        try await waitUntil("The banner must be ready") {
            model.homeContentReady && model.windowPalette?.itemID == id
        }
        try await settleNavigationChange(view)
        let browseIDs = Set(scrollViews(in: view).map(ObjectIdentifier.init))
        func offset(_ scroll: NSScrollView) -> CGFloat {
            let clip = scroll.contentView
            return clip.bounds.minY - clip.documentRect.minY + clip.contentInsets.top
        }
        func loadedDetail() async throws -> NSScrollView {
            try await waitUntil("Load the detail and its artwork") {
                model.detail?.id == id && !model.detailLoading && !presentation.isTransitioning
            }
            try await settleNavigationChange(view)
            return try XCTUnwrap(detailScroll(in: view, excluding: browseIDs))
        }
        func back(from scroll: NSScrollView) async throws {
            try pressAction("toolbar-back", in: view)
            try await waitUntil("The outgoing scroll must finish its removal") {
                view.layoutSubtreeIfNeeded()
                return model.detail == nil && !scroll.isDescendant(of: view) && !presentation.isTransitioning
            }
        }
        try pressAction("home-featured-detail", in: view)
        let first = try await loadedDetail()
        let clip = first.contentView
        clip.scroll(to: CGPoint(x: 0, y: clip.documentRect.minY - clip.contentInsets.top + 200))
        first.reflectScrolledClipView(clip)
        try await settle(view)
        XCTAssertEqual(offset(first), 200, accuracy: 1)
        try await back(from: first)
        try await chooseToolbarAction("前进", in: view)
        let restored = try await loadedDetail()
        XCTAssertEqual(offset(restored), 200, accuracy: 1, "Forward resumes the historical visit")
        try await back(from: restored)

        delivery.suspend()
        var released = false
        defer { if !released { delivery.resume() } }
        try pressAction("home-featured-detail", in: view)
        try await waitUntil("Observe the second entrance before its metadata arrives") {
            model.detail?.id == id && model.detailLoading && !presentation.isTransitioning
        }
        try await settle(view)
        let pending = try XCTUnwrap(detailScroll(in: view, excluding: browseIDs))
        XCTAssertEqual(offset(pending), 0, accuracy: 1)
        delivery.resume()
        released = true
        let reopened = try await loadedDetail()
        XCTAssertEqual(offset(reopened), 0, accuracy: 1, "A fresh banner press must not jump to a prior scroll after loading")
        XCTAssertTrue(fixture.server.unexpectedPaths.isEmpty)
        await model.shutdown()
    }

    @MainActor
    func testAnimatedDetailBackRetainsOutgoingScrollThroughFirstReturnLayout() async throws {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }

        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let presentation = DetailPresentation()
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1220, height: 820),
                            detailPresentation: presentation, sidebarReport: { frames = $0 }, animateCarousel: true)
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        host.window.orderFront(nil)
        XCTAssertTrue(host.window.isVisible)
        XCTAssertEqual(host.window.animationBehavior, .none)
        model.refresh()
        try await waitUntil("The home recommendation must be ready") {
            model.catalogComplete && !model.homeRecommendations.isEmpty
        }
        try await settleNavigationChange(view)
        let movie = try XCTUnwrap(model.homeRecommendations.first)
        let browseIDs = Set(scrollViews(in: view).map(ObjectIdentifier.init))
        func press(_ label: String) throws {
            let button = try XCTUnwrap(nodes(in: view).first {
                ($0 as AnyObject).accessibilityRole?() == .button && name($0) == label
            }, label)
            XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
        }
        try press("查看推荐 \(movie.name) 详情")
        try await waitUntil("Let the entrance animation finish before navigating back") {
            model.detail?.id == movie.id && !model.detailLoading && !presentation.isTransitioning
        }
        try await settleNavigationChange(view)
        let detail = try XCTUnwrap(detailScroll(in: view, excluding: browseIDs))
        XCTAssertNil(frames["toolbar-library"])
        try press("后退")
        // Sample the first committed home layout rather than sleeping for a
        // fraction of the animation. The old scroll must survive this layout.
        try await waitUntil("The home toolbar must replace the detail toolbar") {
            view.layoutSubtreeIfNeeded()
            return model.detail == nil && frames["toolbar-library"] != nil
        }
        XCTAssertTrue(detail.isDescendant(of: view), "The settled detail should animate out on Back")
        try await waitUntil("The outgoing detail must be removed after Back") {
            view.layoutSubtreeIfNeeded()
            return !detail.isDescendant(of: view) && !presentation.isTransitioning
        }
        await model.shutdown()
    }

    @MainActor
    func testImmersiveDetailEntryKeepsTransitionGenerationAndReturnSourceAcrossRootLayoutChanges() async throws {
        _ = NSApplication.shared
        for collapsed in [false, true] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            fixture.server.configureArtwork(try solidArtwork(.white))
            let model = fixture.model
            var preferences = model.applicationPreferences
            preferences.sidebarCollapsed = collapsed
            preferences.autoRotateHomeRecommendations = false
            XCTAssertTrue(model.updateApplicationPreferences(preferences))
            let presentation = DetailPresentation()
            var artwork: HomeArtworkSnapshot?
            var rawFrames: [String: CGRect] = [:]
            var sourceFrames: [String: CGRect] = [:]
            var rootFrame = CGRect.zero
            let host = makeHost(model: model, size: NSSize(width: 1220, height: 820),
                detailPresentation: presentation, windowStyle: [.titled, .closable, .resizable, .fullSizeContentView],
                artworkReport: { artwork = $0 },
                rawSidebarReport: { rawFrames = $0 }, layoutReport: { rootFrame = $0 }, sourceReport: { sourceFrames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            try await settleNavigationChange(host.controller.view)
            model.refresh()
            try await waitUntil("The actual immersive home and its source geometry must be ready") {
                artwork != nil && model.catalogComplete && !model.loading && rootFrame.height > 0
            }
            try await settleNavigationChange(host.controller.view)
            XCTAssertNotNil(artwork, "Titled host must report its loaded current hero; catalogComplete=\(model.catalogComplete), loading=\(model.loading)")
            XCTAssertGreaterThan(rootFrame.height, 0,
                                 "The mounted root must publish its real viewport; frame=\(rootFrame), rawRoot=\(String(describing: rawFrames["test-root"])), rawContent=\(String(describing: rawFrames["content"]))")
            let scroll = try XCTUnwrap(heroInput(in: host.controller.view)?.enclosingScrollView)
            let browseScrollIDs = Set(scrollViews(in: host.controller.view).map(ObjectIdentifier.init))
            let originalPosition = scroll.contentView.bounds.origin
            let item = try XCTUnwrap(model.homeRecommendations.first)
            let sourceID = DetailSourceKey(kind: "hero-detail", itemID: item.id).id
            let sourceFrame = try XCTUnwrap(sourceFrames[sourceID])
            let content = try XCTUnwrap(rawFrames["content"])
            let bounds = CGRect(x: content.minX, y: rootFrame.minY,
                                width: content.width, height: rootFrame.height)
            XCTAssertTrue(DetailTransitionMotion.isVisible(sourceFrame, in: bounds),
                          "The actual hero control must intersect the root viewport; source=\(sourceFrame), bounds=\(bounds), root=\(rootFrame), content=\(content)")
            let scope = try XCTUnwrap(HomeArtworkScope(model: model))
            let browseScope = "\(model.connection?.id.uuidString ?? "")|\(model.selectedLibraryID)"
            let libraryScope = String(reflecting: [browseScope, model.query, model.filterYear.map(String.init) ?? "",
                model.filterGenre ?? "", String(describing: model.watchFilter), String(model.favoritesOnly),
                String(describing: model.sortOrder)])
            let context = String(reflecting: [model.page, model.browseLevel.category?.rawValue ?? "", libraryScope])
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let openToken = presentation.prepareOpen(itemID: item.id, from: model.detail?.id, sourceID: sourceID,
                scope: scope, context: context, sourceFrame: sourceFrame, bounds: bounds,
                reduceMotion: reduceMotion, restoreFocus: true)
            let entrance = presentation.motion
            XCTAssertTrue(reduceMotion ? entrance.duration == 0 : (0.32...0.38).contains(entrance.duration))
            XCTAssertEqual(entrance.scale, 1)
            XCTAssertEqual(entrance.offset, .zero)
            withAnimation(presentation.motion.animation) { model.showDetail(item, fromHero: presentation.openedFromHero) }
            try await settle(host.controller.view)
            XCTAssertEqual(presentation.generation, openToken,
                           "Installing the ordinary detail toolbar must not cancel the entrance generation")
            XCTAssertEqual(presentation.motion, entrance,
                                 "Root layout changes during normal entry must retain the selected motion")
            try await waitUntil("Synthetic detail metadata must finish") { !model.detailLoading }
            try await settleNavigationChange(host.controller.view)
            XCTAssertEqual(presentation.generation, openToken)
            XCTAssertNotNil(detailScroll(in: host.controller.view, excluding: browseScrollIDs),
                            "Opening detail must mount its native scroll surface")
            XCTAssertTrue(heroInput(in: host.controller.view)?.enclosingScrollView === scroll)
            assertVerticalScrollDocumentsFit(host.controller.view, route: "detail with collapsed=\(collapsed)")

            let detailContent = try XCTUnwrap(rawFrames["content"])
            let returnBounds = CGRect(x: detailContent.minX, y: rootFrame.minY,
                                      width: detailContent.width, height: rootFrame.height)
            XCTAssertTrue(model.backReturnsToHomeRecommendation)
            let backToken = presentation.prepareBack(from: item.id, to: model.detailBackTargetID,
                scope: scope, context: context, sourceFrames: sourceFrames, bounds: returnBounds, reduceMotion: reduceMotion,
                returningToRecommendation: model.backReturnsToHomeRecommendation)
            XCTAssertEqual(presentation.returnFocusRequest?.sourceID, sourceID,
                           "The mounted detail must retain the original hero entrance for keyboard return")
            withAnimation(presentation.motion.animation) { model.goBackFromDetail() }
            try await settleNavigationChange(host.controller.view)
            XCTAssertNil(model.detail)
            XCTAssertEqual(model.page, "home")
            XCTAssertEqual(presentation.generation, backToken,
                           "Restoring immersive chrome must not cancel the return generation")
            XCTAssertTrue(heroInput(in: host.controller.view)?.enclosingScrollView === scroll)
            XCTAssertEqual(scroll.contentView.bounds.origin.x, originalPosition.x, accuracy: 1)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, originalPosition.y, accuracy: 1)
            XCTAssertEqual(fixture.server.unexpectedPaths, [])
            await model.shutdown()
        }
    }

    @MainActor
    func testHomeRecommendationVisibilityChangesLayoutWithoutLosingCatalogOrResumeItems() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        fixture.server.configureResume(count: 3, delay: 0.04)
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650), sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Synthetic home should finish loading") { model.catalogComplete && !model.loading && !model.continuingLoading }
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        let document = try XCTUnwrap(scroll.documentView)
        let originalHeight = document.bounds.height
        let recommendationIDs = model.homeRecommendations.map(\.id)
        let continuingIDs = model.displayedContinuing.map(\.id)
        XCTAssertEqual(recommendationIDs.count, 10)
        XCTAssertFalse(continuingIDs.isEmpty)
        let initialHero = try XCTUnwrap(heroInput(in: host.controller.view))
        XCTAssertEqual(initialHero.convert(initialHero.bounds, to: host.controller.view).minY, 0, accuracy: 1,
                       "A missing image must retain the full hero layout and its controls")
        try savePreviewIfRequested(host.controller.view, name: "immersive-no-artwork")
        var preferences = model.applicationPreferences
        preferences.autoRotateHomeRecommendations = false
        preferences.showHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        try await settle(host.controller.view)
        XCTAssertLessThan(document.bounds.height, originalHeight - 200,
                          "Hiding the banner must remove its layout space and reveal the ordinary home header")
        XCTAssertEqual(model.homeRecommendations.map(\.id), recommendationIDs)
        XCTAssertEqual(model.displayedContinuing.map(\.id), continuingIDs)
        XCTAssertFalse(model.applicationPreferences.autoRotateHomeRecommendations)
        XCTAssertFalse(model.libraries.isEmpty)
        XCTAssertNil(heroInput(in: host.controller.view), "The hidden recommendation must not leave an input region behind")
        let toolbar = try XCTUnwrap(frames["navigation-toolbar"])
        XCTAssertGreaterThanOrEqual(scroll.convert(scroll.bounds, to: host.controller.view).minY, toolbar.maxY - 0.5,
                                    "With recommendations hidden, the catalog must start below the persistent toolbar")
        preferences.showHomeRecommendations = true
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        try await settle(host.controller.view)
        XCTAssertEqual(document.bounds.height, originalHeight, accuracy: 2)
        let restoredHero = try XCTUnwrap(heroInput(in: host.controller.view))
        XCTAssertEqual(restoredHero.convert(restoredHero.bounds, to: host.controller.view).minY, 0, accuracy: 1)
        XCTAssertFalse(model.applicationPreferences.autoRotateHomeRecommendations,
                       "Showing recommendations again must preserve the saved rotation choice")
        XCTAssertEqual(model.homeRecommendations.map(\.id), recommendationIDs)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testImmersiveToolbarRejectsClicksOnUnderlyingHomeAndDetailControls() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureResume(count: 3, delay: 0)
        fixture.server.configureArtwork(try solidArtwork(.red))
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        var sources: [String: CGRect] = [:]
        let size = NSSize(width: 1220, height: 650)
        let host = makeHost(model: model, size: size,
                            windowStyle: [.titled, .closable, .resizable, .fullSizeContentView],
                            rawSidebarReport: { frames = $0 }, sourceReport: { sources = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.toolbarStyle = .unified
        let toolbar = NSToolbar()
        if #available(macOS 15, *) { toolbar.itemIdentifiers = [.flexibleSpace] }
        host.window.toolbar = toolbar
        toolbar.isVisible = true
        host.window.setContentSize(size)
        host.window.orderFront(nil)
        let view = host.controller.view
        model.refresh()
        try await waitUntil("The immersive home and resume rail must both be loaded") {
            model.homeContentReady && model.windowPalette != nil && !model.displayedContinuing.isEmpty
        }
        try await settleNavigationChange(view)
        let home = try XCTUnwrap(homeScroll(in: view))
        let bar = try XCTUnwrap(frames["navigation-toolbar"])
        let first = try XCTUnwrap(model.displayedContinuing.first)
        let key = DetailSourceKey(kind: "home-continue", itemID: first.id).id
        let caption = try XCTUnwrap(sources[key])
        let target = CGPoint(x: caption.minX + caption.width / 4, y: bar.midY)
        let windowFrame = try XCTUnwrap(host.window.contentView?.superview)
        func hit(_ point: CGPoint) throws -> NSView {
            try XCTUnwrap(windowFrame.hitTest(view.convert(point, to: windowFrame.superview)))
        }
        func click(_ point: CGPoint) throws {
            let location = view.convert(point, to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            }
            let down = try event(.leftMouseDown)
            let up = try event(.leftMouseUp)
            // Native controls can run their own mouse tracking loop on press.
            NSApp.postEvent(up, atStart: true)
            host.window.sendEvent(down)
            if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true) {
                host.window.sendEvent(release)
            }
        }
        // Put the first resume poster under an empty part of the toolbar.
        // Both test points lie on this same native scroll view's play button.
        let goal = caption.minY - caption.width * 9 / 16 - target.y + 12
        XCTAssertLessThan(goal, try XCTUnwrap(home.documentView).bounds.height - home.contentView.bounds.height)
        home.contentView.scroll(to: CGPoint(x: 0, y: goal))
        home.reflectScrolledClipView(home.contentView)
        try await settleNavigationChange(view)
        let scrolled = try XCTUnwrap(sources[key])
        XCTAssertLessThan(scrolled.minY - scrolled.width * 9 / 16, target.y)
        XCTAssertFalse(try hit(target).isDescendant(of: home))
        XCTAssertTrue(try hit(target).mouseDownCanMoveWindow)
        try click(target)
        XCTAssertNil(model.resumeLoadingID, "The title bar must not start a resume request")
        let visible = CGPoint(x: target.x, y: bar.maxY + 22)
        XCTAssertGreaterThan(scrolled.minY, visible.y)
        XCTAssertTrue(try hit(visible).isDescendant(of: home))
        try click(visible)
        XCTAssertEqual(model.resumeLoadingID, first.id)

        // Opening a detail synchronously cancels the synthetic resume request.
        // The loading ID above is set before the asynchronous playback preflight.
        let browserScrolls = Set(scrollViews(in: view).map(ObjectIdentifier.init))
        let series = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: fixture.server.series))
        model.showDetail(series)
        try await waitUntil("Series must have a playable episode") {
            !model.seriesLoading && !model.detailLoading && model.seriesResumeCandidate != nil
        }
        model.preview(try XCTUnwrap(model.episodes.first))
        try await settleNavigationChange(view)
        let detail = try XCTUnwrap(detailScroll(in: view, excluding: browserScrolls))
        let play = try XCTUnwrap(frames["detail-primary-play"])
        let point = CGPoint(x: play.maxX - 28, y: target.y)
        let offset = detail.contentView.bounds.minY + play.midY - point.y
        XCTAssertLessThan(offset, try XCTUnwrap(detail.documentView).bounds.height - detail.contentView.bounds.height)
        detail.contentView.scroll(to: CGPoint(x: 0, y: offset))
        detail.reflectScrolledClipView(detail.contentView)
        try await settleNavigationChange(view)
        XCTAssertTrue(try XCTUnwrap(frames["detail-primary-play"]).contains(point))
        XCTAssertFalse(try hit(point).isDescendant(of: detail))
        XCTAssertTrue(try hit(point).mouseDownCanMoveWindow)
        try click(point)
        XCTAssertNil(model.resumeLoadingID, "The pinned toolbar must not activate the series play button")
        let back = try XCTUnwrap(frames["toolbar-history"])
        try click(CGPoint(x: back.midX, y: back.midY))
        XCTAssertNil(model.detail, "The toolbar must still receive clicks on its own buttons")
        await model.shutdown()
    }

    @MainActor
    func testTitledWindowKeepsHomeShelvesBelowToolbarWhenRecommendationsAreHidden() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureResume(count: 3, delay: 0)
        fixture.server.configureArtwork(try solidArtwork(.red))
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        var sources: [String: CGRect] = [:]
        let size = NSSize(width: 1220, height: 650)
        let host = makeHost(model: model, size: size,
                            windowStyle: [.titled, .closable, .resizable, .fullSizeContentView],
                            rawSidebarReport: { frames = $0 }, sourceReport: { sources = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.toolbarStyle = .unified
        host.window.toolbar = NSToolbar()
        host.window.setContentSize(size)
        let view = host.controller.view
        model.refresh()
        try await waitUntil("The home banner and resume cards should load") {
            model.homeContentReady && model.windowPalette != nil && !model.displayedContinuing.isEmpty
        }
        try await settle(view)
        let scroll = try XCTUnwrap(homeScroll(in: view))
        var preferences = model.applicationPreferences
        preferences.showHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        try await settleNavigationChange(view)
        XCTAssertNil(heroInput(in: view))
        XCTAssertGreaterThan(host.window.frame.height - host.window.contentLayoutRect.maxY, 0)
        let toolbar = try XCTUnwrap(frames["navigation-toolbar"])
        let first = try XCTUnwrap(model.displayedContinuing.first)
        let caption = try XCTUnwrap(sources[DetailSourceKey(kind: "home-continue", itemID: first.id).id])
        let titlePoint = CGPoint(x: caption.minX + caption.width / 4, y: toolbar.midY)
        func snapshot() throws -> NSBitmapImageRep {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            return image
        }
        let background = try renderedColor(snapshot(), at: titlePoint, viewSize: view.bounds.size)
        // Move the first 16:9 resume image across the title bar, away from the play icon.
        let offset = caption.minY - caption.width * 9 / 16 - titlePoint.y + 12
        scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settleNavigationChange(view)
        XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 2)
        XCTAssertEqual(frames["navigation-toolbar"], toolbar)
        let scrolled = try snapshot()
        let cardPoint = CGPoint(x: titlePoint.x, y: toolbar.maxY + 14)
        let card = try renderedColor(scrolled, at: cardPoint, viewSize: view.bounds.size)
        XCTAssertGreaterThan(card.redComponent - card.greenComponent, 0.7, "The red resume poster should still be visible")
        assertSameColor(try renderedColor(scrolled, at: titlePoint, viewSize: view.bounds.size), background,
                        "A resume poster must not paint behind the fixed toolbar")
        let parent = try XCTUnwrap(view.superview)
        // Resume cards live in a horizontal scroll view nested inside the vertical home scroll.
        XCTAssertFalse(view.hitTest(view.convert(titlePoint, to: parent))?.isDescendant(of: scroll) == true)
        XCTAssertTrue(view.hitTest(view.convert(cardPoint, to: parent))?.isDescendant(of: scroll) == true)
        await model.shutdown()
    }

    @MainActor
    func testHomeRecentWaitsForFinalPageAndOnlyFallsBackWhenDatesAreMissing() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let fixture = makeAPIFixture()
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.showHomeRecommendations = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let queue = DispatchQueue(label: "home-recent.delayed-page")
        queue.suspend()
        var released = false
        defer {
            if !released { queue.resume() }
            fixture.session.invalidateAndCancel()
            BrowseLayoutURLProtocol.handler = nil
        }
        let undated = ["Id": "first", "Name": "无日期", "Type": "Movie"]
        let dated = ["Id": "last", "Name": "有日期", "Type": "Movie", "DateCreated": "2026-02-01T12:00:00Z"]
        BrowseLayoutURLProtocol.handler = { request in
            guard request.url?.path == "/Users/fixture-user/Items" else { return fixture.server.reply(to: request) }
            if request.url?.query?.contains("StartIndex=1") == true {
                return .init(body: ["Items": [dated], "TotalRecordCount": 2], deliveryQueue: queue)
            }
            return .init(body: ["Items": [undated], "TotalRecordCount": 2])
        }
        let host = makeHost(model: model, size: CGSize(width: 930, height: 920))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        func action(_ label: String) -> NSObject? {
            nodes(in: view).first { ($0 as AnyObject).accessibilityRole?() == .button && name($0) == label }
        }
        model.refresh()
        try await waitUntil("First catalog page has no dates") { model.items.count == 1 && model.catalogLoading }
        try await settle(view)
        XCTAssertNil(action("打开片库"))
        XCTAssertNil(action("查看本库全部"))
        XCTAssertNil(action("查看 无日期 详情"))
        queue.resume()
        released = true
        try await waitUntil("Resolve the date on the last catalog page") { model.homeContentReady && model.catalogComplete }
        try await settle(view)
        XCTAssertNotNil(action("查看 有日期 详情"))
        XCTAssertNil(action("查看 无日期 详情"))
        let recent = try XCTUnwrap(action("查看本库全部"))
        XCTAssertTrue((recent as AnyObject).accessibilityPerformPress?() == true)
        XCTAssertEqual(model.page, "libraryRecent")
        XCTAssertEqual(model.selectedLibraryID, "movies")
        model.navigateBack()
        try await settleNavigationChange(view)
        BrowseLayoutURLProtocol.handler = { request in
            guard request.url?.path == "/Users/fixture-user/Items" else { return fixture.server.reply(to: request) }
            return .init(body: ["Items": [undated], "TotalRecordCount": 1])
        }
        model.refresh()
        try await waitUntil("A complete library has no dates") { model.homeContentReady && model.catalogComplete }
        try await settleNavigationChange(view)
        XCTAssertNil(action("查看本库全部"))
        XCTAssertNotNil(action("查看 无日期 详情"))
        let browse = try XCTUnwrap(action("打开片库"))
        XCTAssertTrue((browse as AnyObject).accessibilityPerformPress?() == true)
        XCTAssertEqual(model.page, "library")
        model.navigateBack()
        fixture.server.setCatalogFailure(true)
        BrowseLayoutURLProtocol.handler = { fixture.server.reply(to: $0) }
        model.refresh()
        try await waitUntil("Read failure must not be mistaken for missing dates") { model.homeContentReady && model.catalogFailed }
        try await settleNavigationChange(view)
        XCTAssertNil(action("打开片库"))
        XCTAssertNil(action("查看本库全部"))
        // The catalog retry uses the native link style. Exercise its actual
        // accessibility action and verify recovery on the same home page.
        XCTAssertEqual(model.page, "home")
        let retry = try XCTUnwrap(nodes(in: view).first { name($0) == "重新读取片库" })
        fixture.server.setCatalogFailure(false)
        XCTAssertTrue((retry as AnyObject).accessibilityPerformPress?() == true)
        try await waitUntil("Retry restores the dated catalog") { model.homeContentReady && model.catalogComplete }
        try await settle(view)
        XCTAssertEqual(model.page, "home")
        XCTAssertNotNil(action("查看本库全部"))
        await model.shutdown()
    }

    @MainActor
    func testHomeContinuingScopeAndInlineRetryFollowTheActiveConnection() async throws {
        let app = NSApplication.shared
        let ax = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(ax) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: ax)
        defer { app.accessibilitySetValue(prior, forAttribute: ax) }
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        var preferences = model.applicationPreferences
        preferences.showHomeRecommendations = false
        preferences.showRecentlyAdded = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        let host = makeHost(model: model, size: CGSize(width: 930, height: 900))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        fixture.server.configureResume(count: 0, delay: 0, status: 500)
        model.refresh()
        try await waitUntil("Only resume is unavailable") { model.homeContentReady && model.continuingContentFailed }
        try await settle(view)
        let retry = try XCTUnwrap(nodes(in: view).first { name($0) == "重新读取继续观看" })
        fixture.server.configureResume(count: 1, delay: 0)
        XCTAssertTrue((retry as AnyObject).accessibilityPerformPress?() == true)
        try await waitUntil("Inline retry reloads watched items") {
            !model.isToolbarRefreshing && model.displayedContinuing.count == 1 && !model.continuingContentFailed
        }
        try await settleNavigationChange(view)
        func continuingScope(linkLabel: String) throws -> String? {
            let elements = nodes(in: view)
            let heading = try XCTUnwrap(elements.first { name($0) == "继续观看" && ($0 as AnyObject).accessibilityRole?() != .button })
            let link = try XCTUnwrap(elements.first { name($0) == linkLabel })
            let linkFrame = try XCTUnwrap((link as AnyObject).accessibilityFrame?())
            XCTAssertGreaterThan(linkFrame.width, 26)
            XCTAssertLessThanOrEqual(linkFrame.width, 52, "Only 查看 and the chevron are visible")
            return heading.value(forKey: "accessibilityValue") as? String
        }
        let regular = nodes(in: view).map(name)
        XCTAssertFalse(regular.contains("已选片库"))
        XCTAssertEqual(try continuingScope(linkLabel: "查看全部续看"), "已选片库")
        XCTAssertFalse(regular.contains("重新读取继续观看"))
        XCTAssertFalse(regular.contains("查看本库全部"))
        XCTAssertTrue(regular.contains { $0.contains("打开当前片库") })
        var compatible = try XCTUnwrap(model.connection)
        compatible.id = UUID()
        compatible.compatibilityMode = true
        fixture.server.setMovieResumePosition(12_000_000_000)
        model.saved.connections.append(compatible)
        model.switchConnection(compatible.id)
        try await waitUntil("The compatible home derives progress from its current library") {
            model.homeContentReady && !model.displayedContinuing.isEmpty
        }
        try await settleNavigationChange(view)
        let local = nodes(in: view).map(name)
        XCTAssertEqual(try continuingScope(linkLabel: "查看所有已选库的续看"), "合成电影库")
        XCTAssertFalse(local.contains("已选片库"))
        XCTAssertFalse(local.contains("查看全部续看"))
        await model.shutdown()
    }

    @MainActor
    func testHomeFailedResumeRefreshKeepsLastCaptionVisible() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        fixture.server.configureResume(count: 3, delay: 0)
        var bounds = CGRect.zero
        var sources: [String: CGRect] = [:]
        let host = makeHost(model: model, size: NSSize(width: 1607, height: 978),
                            layoutReport: { bounds = $0 }, sourceReport: { sources = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Load the home cover and initial viewing records") {
            model.homeContentReady && !model.homeRecommendations.isEmpty && model.displayedContinuing.count == 3
        }
        try await settle(host.controller.view)
        let first = try XCTUnwrap(model.displayedContinuing.first)
        let key = DetailSourceKey(kind: "home-continue", itemID: first.id).id
        let folded = try XCTUnwrap(sources[key])
        let scroll = try XCTUnwrap(heroInput(in: host.controller.view)?.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: folded.maxY - bounds.maxY + 64))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settleNavigationChange(host.controller.view)
        let original = try XCTUnwrap(sources[key])
        XCTAssertTrue(bounds.contains(original))

        fixture.server.configureResume(count: 0, delay: 0, status: 503)
        model.refreshFromToolbar()
        try await waitUntil("A transient resume failure retains the previous cards and shows the error banner") {
            model.homeContentReady && !model.isToolbarRefreshing && model.continuingContentFailed && model.errorMessage != nil
        }
        try await settleNavigationChange(host.controller.view)
        XCTAssertEqual(model.displayedContinuing.first?.id, first.id)
        let retained = try XCTUnwrap(sources[key])
        XCTAssertEqual(retained.height, original.height, accuracy: 1)
        XCTAssertTrue(bounds.contains(retained), "The inline retry must not push the visible card's caption out of the viewport")
        XCTAssertEqual(retained.maxY, original.maxY, accuracy: 1)
        await model.shutdown()
    }

    @MainActor
    func testHomeFirstFrameReservesAllFourSectionsInBothResponseOrders() async throws {
        _ = NSApplication.shared
        for slowCatalog in [false, true] {
            let fixture = makeAPIFixture()
            let server = fixture.server
            server.configureResume(count: 3, delay: 0)
            let pending = DispatchQueue(label: "home-first-frame.delayed-response")
            pending.suspend()
            var released = false
            defer {
                if !released { pending.resume() }
                fixture.session.invalidateAndCancel()
                BrowseLayoutURLProtocol.handler = nil
            }
            BrowseLayoutURLProtocol.handler = { request in
                var reply = server.reply(to: request)
                let suffix = slowCatalog ? "/Items" : "/Items/Resume"
                if request.url?.path.hasSuffix(suffix) == true { reply.deliveryQueue = pending }
                return reply
            }
            let model = fixture.model
            var frames: [String: CGRect] = [:]
            var regions: [ShelfRefreshRegion] = []
            let size = CGSize(width: 1040, height: 1480)
            let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 }, shelfReport: { regions = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            func snapshot() throws -> NSBitmapImageRep {
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                return bitmap
            }

            try await settle(view)
            let cold = try snapshot() // First render, before the window's onAppear starts a request.
            try savePreviewIfRequested(view, name: "home-first-frame")
            let coldHero = try XCTUnwrap(regions.first { $0.isBackdrop })
            let coldImage = try XCTUnwrap(regions.first { $0.cornerRadius == 0 && abs($0.frame.width - 254) < 1 })
            XCTAssertEqual(coldImage.visibleFrame.height, coldImage.frame.height / 2, accuracy: 1.5)
            let lastHeroLine = try XCTUnwrap(regions.filter { !$0.isBackdrop && coldHero.frame.contains($0.frame) }
                .max { $0.frame.maxY < $1.frame.maxY })
            XCTAssertLessThanOrEqual(lastHeroLine.frame.height, 16, "The loading cover ends in a synopsis line")
            XCTAssertGreaterThan(lastHeroLine.frame.width, 250, "A compact fake playback button must not reappear while loading")
            XCTAssertEqual(coldHero.frame.maxY - lastHeroLine.frame.maxY, HomeHeroCarousel.copyBottomInset, accuracy: 1)
            XCTAssertFalse(model.isToolbarRefreshing)
            // The rest of the rows now start below the fold. Measure all four
            // sections at the same scroll position through both responses.
            let scroll = try XCTUnwrap(loadingHomeScroll(in: view))
            let offset = scroll.contentView.documentRect.height - scroll.contentView.bounds.height - 12
            XCTAssertGreaterThan(offset, 0)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(view)
            let coldScrolled = try snapshot()
            let coldRegions = regions
            model.refresh()
            try await waitUntil("The unobstructed response should publish independently") {
                slowCatalog ? (!model.continuingLoading && model.catalogLoading) : (model.catalogComplete && model.continuingLoading)
            }
            try await settle(view)
            let partial = try snapshot()
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1)
            pending.resume()
            released = true
            try await waitUntil("Both home requests must settle") { model.homeContentReady }
            try await settle(view)
            let content = try XCTUnwrap(frames["content"])
            let hero = try XCTUnwrap(regions.first { $0.isBackdrop })
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1)
            XCTAssertEqual(hero.frame.height, coldHero.frame.height, accuracy: 1)
            let resume = try XCTUnwrap(regions.first { $0.cornerRadius == 10 && abs($0.frame.width - 254) < 1 })
            let tile = try XCTUnwrap(regions.first { $0.cornerRadius == 12 && $0.frame.height < 90 })
            let poster = try XCTUnwrap(regions.first { $0.cornerRadius == 9 && $0.frame.height > 100 })
            XCTAssertLessThan(resume.frame.maxY, poster.frame.minY, "Resume comes before recently added")
            XCTAssertLessThan(poster.frame.maxY, tile.frame.minY, "Library shortcuts follow the recent posters")
            let coldTile = try XCTUnwrap(coldRegions.first { $0.cornerRadius == 12 && $0.frame.height < 90 })
            XCTAssertEqual(coldTile.frame.width, tile.frame.width, accuracy: 1)
            XCTAssertEqual(coldTile.frame.height, tile.frame.height, accuracy: 1)
            for (placeholder, real) in [
                (coldRegions.first { $0.isBackdrop }, hero),
                (coldRegions.first { $0.cornerRadius == 0 && abs($0.frame.width - 254) < 1 }, resume),
                (coldTile, tile),
                (coldRegions.first { $0.cornerRadius == 9 && $0.frame.height > 100 }, poster)
            ] {
                let reserved = try XCTUnwrap(placeholder)
                XCTAssertEqual(reserved.frame.minY, real.frame.minY, accuracy: 1, "Reserve the final top edge of \(real.frame)")
            }
            func blue(_ bitmap: NSBitmapImageRep, _ region: ShelfRefreshRegion, _ offsetY: CGFloat) throws -> CGFloat {
                let point = CGPoint(x: content.minX + region.frame.midX, y: content.minY + region.frame.minY + offsetY)
                return try renderedColor(bitmap, at: point, viewSize: size).blueComponent
            }
            XCTAssertEqual(try blue(cold, coldHero, 70), 0.148, accuracy: 0.02, "Hero must start at the final immersive origin")
            for region in [resume, tile, poster] {
                XCTAssertEqual(try blue(coldScrolled, region, 7), 0.21, accuracy: 0.03, "The first frame must reserve each real row at \(region.frame)")
                XCTAssertLessThan(try blue(coldScrolled, region, -7), 0.14, "The first frame must keep the gap above each real row")
            }
            let pendingCard = slowCatalog ? poster : resume
            XCTAssertEqual(try blue(partial, pendingCard, 7), 0.21, accuracy: 0.03)
            XCTAssertLessThan(try blue(partial, pendingCard, -7), 0.14)
            XCTAssertNil(frames["toolbar-refresh-skeleton"], "An ordinary launch must keep the rest of the window interactive")
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(view)
            let loaded = try XCTUnwrap(regions.first { $0.cornerRadius == 10 && abs($0.frame.width - 254) < 1 })
            XCTAssertEqual(loaded.visibleFrame.height, coldImage.visibleFrame.height, accuracy: 1)
            XCTAssertEqual(loaded.frame.minY, coldImage.frame.minY, accuracy: 1)
            try savePreviewIfRequested(view, name: "home-first-frame-loaded")
            await model.shutdown()
        }
    }

    @MainActor
    func testColdHomeHonorsHiddenSectionsAndRemovesPlaceholdersForAnEmptyAccount() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let server = fixture.server
        BrowseLayoutURLProtocol.handler = { request in
            if request.url?.path.hasSuffix("/Views") == true { return .init(body: ["Items": []]) }
            return server.reply(to: request)
        }
        var preferences = model.applicationPreferences
        preferences.showHomeRecommendations = false
        preferences.showRecentlyAdded = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        var regions: [ShelfRefreshRegion] = []
        let host = makeHost(model: model, size: CGSize(width: 1040, height: 1200), shelfReport: { regions = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        try await settle(host.controller.view)
        XCTAssertFalse(regions.contains { $0.isBackdrop || $0.cornerRadius == 9 })
        XCTAssertTrue(regions.contains { $0.cornerRadius == 12 && $0.frame.height < 90 })
        model.refresh()
        try await waitUntil("Empty server view and resume requests must settle") { model.homeContentReady }
        try await settle(host.controller.view)
        XCTAssertTrue(model.libraries.isEmpty && model.displayedContinuing.isEmpty)
        XCTAssertFalse(regions.contains { $0.isBackdrop || $0.cornerRadius == 9 || $0.cornerRadius == 12 ||
            ($0.cornerRadius == 0 && abs($0.frame.width - 254) < 1) })
        await model.shutdown()
    }

    @MainActor
    func testColdHomeKeepsUserScrollAcrossInitialLibraryDiscoveryAndLateResume() async throws {
        let fixture = makeAPIFixture()
        let views = DispatchQueue(label: "initial-home-views"), resume = DispatchQueue(label: "initial-home-progress")
        views.suspend(); resume.suspend()
        var releasedViews = false, releasedResume = false
        defer {
            if !releasedViews { views.resume() }
            if !releasedResume { resume.resume() }
            fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil
        }
        BrowseLayoutURLProtocol.handler = { request in
            var reply = fixture.server.reply(to: request)
            if request.url?.path.hasSuffix("/Views") == true { reply.deliveryQueue = views }
            if request.url?.path.hasSuffix("/Resume") == true { reply.deliveryQueue = resume }
            return reply
        }
        let model = fixture.model, memory = BrowseScrollMemory()
        let host = makeHost(model: model, size: CGSize(width: 930, height: 650), memory: memory)
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(loadingHomeScroll(in: host.controller.view))
        let position: CGFloat = 180
        scroll.contentView.scroll(to: CGPoint(x: 0, y: position))
        scroll.reflectScrolledClipView(scroll.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        XCTAssertEqual(scroll.contentView.bounds.minY, position, accuracy: 1)
        views.resume(); releasedViews = true
        try await waitUntil("Resolve the library while resume is still pending") { model.catalogComplete && model.continuingLoading }
        try await settle(host.controller.view)
        XCTAssertEqual(scroll.contentView.bounds.minY, position, accuracy: 1)
        resume.resume(); releasedResume = true
        try await waitUntil("All data has replaced the layout placeholders") { model.homeContentReady }
        try await settle(host.controller.view)
        XCTAssertTrue(scroll === homeScroll(in: host.controller.view))
        XCTAssertEqual(scroll.contentView.bounds.minY, position, accuracy: 1)
        await model.shutdown()
    }

    @MainActor
    func testManualRefreshDuringFirstHomeLoadPreservesUnresolvedVisibleCards() async throws {
        let fixture = makeAPIFixture()
        let queue = DispatchQueue(label: "initial-home-resume")
        queue.suspend()
        var released = false
        defer {
            if !released { queue.resume() }
            fixture.session.invalidateAndCancel()
            BrowseLayoutURLProtocol.handler = nil
        }
        fixture.server.configureResume(count: 3, delay: 0, deliveryQueue: queue)
        let model = fixture.model
        let size = CGSize(width: 930, height: 820)
        var regions: [ShelfRefreshRegion] = []
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 }, shelfReport: { regions = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Only the catalog is ready") { model.catalogComplete && model.continuingLoading }
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 280))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host.controller.view)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 240)
        let resume = try XCTUnwrap(regions.first { $0.cornerRadius == 0 && abs($0.frame.width - 254) < 1 })
        let content = try XCTUnwrap(frames["content"])
        model.refreshFromToolbar()
        try await settle(host.controller.view)
        XCTAssertTrue(model.isToolbarRefreshing)
        let bitmap = try XCTUnwrap(host.controller.view.bitmapImageRepForCachingDisplay(in: host.controller.view.bounds))
        host.controller.view.cacheDisplay(in: host.controller.view.bounds, to: bitmap)
        let point = CGPoint(x: content.minX + resume.visibleFrame.midX, y: content.minY + resume.visibleFrame.midY)
        XCTAssertEqual(try renderedColor(bitmap, at: point, viewSize: size).blueComponent, 0.21, accuracy: 0.03,
                       "The scrolled resume placeholder must still exist in the manual refresh cover")
        queue.resume()
        released = true
        try await waitUntil("Manual refresh finishes after resume arrives") { !model.isToolbarRefreshing && model.homeContentReady }
        await model.shutdown()
    }

    @MainActor
    func testManualRefreshPreservesScrolledLibraryAndServerSearchResults() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let size = CGSize(width: 930, height: 820)
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        var regions: [ShelfRefreshRegion] = []
        let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 }, shelfReport: { regions = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let root = host.controller.view
        model.refresh()
        try await waitUntil("The library catalog is ready") { model.homeContentReady && model.catalogComplete }
        fixture.server.configureResume(count: 3, delay: 0.9)
        for route in ["searchLibrary", "searchServer"] {
            model.searchTerm = route == "searchLibrary" ? "合成电影" : ""
            model.navigate(to: route)
            if route == "searchServer" {
                try await waitUntil("Server recommendations are ready") { model.serverBrowseComplete }
            }
            try await settleNavigationChange(root)
            func findGrid(_ view: NSView) -> NSView? {
                if view.identifier?.rawValue == "search-results-grid" { return view }
                return view.subviews.lazy.compactMap(findGrid).first
            }
            let scroll = try XCTUnwrap(findGrid(root)?.enclosingScrollView)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 421))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(root)
            let offset = scroll.contentView.bounds.origin.y
            XCTAssertGreaterThan(offset, 400)
            let content = try XCTUnwrap(frames["content"])
            let card = try XCTUnwrap(regions.first { $0.cornerRadius == 9 && $0.frame.height > 80 && $0.frame.minY > 75
                && $0.frame.maxY < content.height })
            let inside = CGPoint(x: content.minX + card.frame.midX, y: content.minY + card.frame.minY + 7)
            let gutter = CGPoint(x: content.minX + card.frame.midX, y: content.minY + card.frame.minY - 4)
            model.refreshFromToolbar()
            try await settle(root)
            XCTAssertTrue(model.isToolbarRefreshing)
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            XCTAssertEqual(try renderedColor(bitmap, at: inside, viewSize: size).blueComponent, 0.21, accuracy: 0.03, route)
            XCTAssertLessThan(try renderedColor(bitmap, at: gutter, viewSize: size).blueComponent, 0.13, route)
            try await waitUntil("The search viewport should be released after refresh") { !model.isToolbarRefreshing }
            try await settleNavigationChange(root)
            XCTAssertTrue(findGrid(root)?.enclosingScrollView === scroll)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, offset, accuracy: 2)
        }
        await model.shutdown()
    }

    @MainActor
    func testFirstFrameManualRefreshOfKnownEmptyHomeUsesOnlyVisibleSections() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.saved.connections[0].libraryIDs = []
        // An account with no permitted libraries never issues a resume request.
        // Hold the actual discovery response until the first refresh frame is sampled.
        let viewsDelivery = DispatchQueue(label: "empty-home-first-frame")
        viewsDelivery.suspend()
        var released = false
        defer { if !released { viewsDelivery.resume() } }
        BrowseLayoutURLProtocol.handler = { request in
            var reply = fixture.server.reply(to: request)
            if request.url?.path == "/Users/fixture-user/Views" { reply.deliveryQueue = viewsDelivery }
            return reply
        }
        model.refreshFromToolbar()
        let size = CGSize(width: 930, height: 820)
        var frames: [String: CGRect] = [:]
        let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        let root = host.controller.view
        try await settle(root)
        XCTAssertTrue(model.isToolbarRefreshing)
        let content = try XCTUnwrap(frames["content"])
        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        // This is a header gutter in the empty home. A fabricated hero
        // would paint it with the much lighter backdrop color.
        let gutter = CGPoint(x: content.maxX - 90, y: content.minY + 70)
        XCTAssertLessThan(try renderedColor(bitmap, at: gutter, viewSize: size).blueComponent, 0.12)
        viewsDelivery.resume()
        released = true
        try await waitUntil("A first-frame empty refresh terminates") { !model.isToolbarRefreshing }
        await model.shutdown()
    }

    @MainActor
    func testColdToolbarRefreshReservesFirstCardBelowHomeAndLibraryHeadings() async throws {
        _ = NSApplication.shared
        for route in ["home", "library"] {
            let fixture = makeAPIFixture()
            defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
            fixture.server.configureResume(count: 3, delay: 1)
            let model = fixture.model
            model.selectedLibraryID = "movies"
            model.page = route
            var frames: [String: CGRect] = [:]
            var regions: [ShelfRefreshRegion] = []
            let size = NSSize(width: 930, height: 820)
            let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 }, shelfReport: { regions = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            try await settle(host.controller.view)
            XCTAssertTrue(model.libraries.isEmpty && model.items.isEmpty)
            model.refreshFromToolbar()
            try await waitUntil("Cold manual refresh must present a placeholder in \(route)") {
                frames["toolbar-refresh-skeleton"] != nil
            }
            try await settle(host.controller.view)
            let bitmap = try XCTUnwrap(host.controller.view.bitmapImageRepForCachingDisplay(in: host.controller.view.bounds))
            host.controller.view.cacheDisplay(in: host.controller.view.bounds, to: bitmap)
            let overlay = try XCTUnwrap(frames["toolbar-refresh-skeleton"])
            try await waitUntil("Release the first page after the slow response") {
                model.catalogComplete && model.homeContentReady && !model.isToolbarRefreshing
            }
            try await settleNavigationChange(host.controller.view)
            let card = try XCTUnwrap(regions.first { region in
                if route == "home" { return abs(region.frame.width - 254) < 2 && region.frame.height > 100 }
                return region.cornerRadius == 9 && region.frame.height > 100
            }, "The final real \(route) must have a visible poster")
            // Sample the cached cold frame against the position of the final
            // real card. Both the blank gutter and the poster must align.
            let top = CGPoint(x: overlay.minX + card.frame.midX, y: overlay.minY + card.frame.minY)
            let inside = try renderedColor(bitmap, at: CGPoint(x: top.x, y: top.y + 7), viewSize: size)
            let gutter = try renderedColor(bitmap, at: CGPoint(x: top.x, y: top.y - 7), viewSize: size)
            XCTAssertEqual(inside.blueComponent, 0.21, accuracy: 0.04, "Cold \(route) must reserve the real first poster")
            XCTAssertLessThan(gutter.blueComponent, 0.14, "Cold \(route) must reserve its actual heading and spacing")
            XCTAssertNil(frames["toolbar-refresh-skeleton"])
            await model.shutdown()
        }
    }

    @MainActor
    func testManualRefreshFreezesScrolledHomeRegionsUntilSlowResumeFinishes() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureResume(count: 3, delay: 0.02)
        fixture.server.configureArtwork(try solidArtwork(.white))
        let model = fixture.model
        var frames: [String: CGRect] = [:]
        var regions: [ShelfRefreshRegion] = []
        let size = NSSize(width: 930, height: 650)
        let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 }, shelfReport: { regions = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Initial catalog and resume rail must be available") {
            model.catalogComplete && model.homeContentReady && model.displayedContinuing.count == 3
        }
        try await settle(host.controller.view)
        XCTAssertNil(frames["toolbar-refresh-skeleton"], "A background load must not masquerade as a manual refresh")
        let scroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 270))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host.controller.view)
        let originalY = scroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(originalY, 200)
        let content = try XCTUnwrap(frames["content"])
        let railCards = regions.filter { region in
            abs(region.frame.width - 254) < 2 && region.visibleFrame.height >= 50
        }
        XCTAssertGreaterThanOrEqual(railCards.count, 2, "Capture the real visible resume posters before reloading")
        fixture.server.configureResume(count: 3, delay: 0.9)
        model.refreshFromToolbar()
        try await waitUntil("The toolbar action must present a measured skeleton") { frames["toolbar-refresh-skeleton"] != nil }
        try await waitUntil("Exercise the gap between the fast catalog and slow resume response") {
            model.catalogComplete && model.continuingLoading
        }
        try await settle(host.controller.view)
        XCTAssertTrue(model.isToolbarRefreshing)
        let overlay = try XCTUnwrap(frames["toolbar-refresh-skeleton"])
        XCTAssertEqual(overlay.minX, content.minX, accuracy: 1)
        XCTAssertEqual(overlay.maxX, content.maxX, accuracy: 1)
        XCTAssertNil(heroInput(in: host.controller.view),
                     "A horizontal scroll over the skeleton must not reach the hidden carousel's native event monitor")
        let bitmap = try XCTUnwrap(host.controller.view.bitmapImageRepForCachingDisplay(in: host.controller.view.bounds))
        host.controller.view.cacheDisplay(in: host.controller.view.bounds, to: bitmap)
        for card in railCards.prefix(2) {
            let sample = CGPoint(x: overlay.minX + card.visibleFrame.midX, y: overlay.minY + card.visibleFrame.midY)
            let color = try renderedColor(bitmap, at: sample, viewSize: size)
            XCTAssertEqual(color.blueComponent, 0.21, accuracy: 0.04,
                           "The prior resume card must still be a skeleton at its scrolled window position")
        }
        try savePreviewIfRequested(host.controller.view, name: "manual-refresh-scrolled-home")
        try await waitUntil("Remove the skeleton only after the last request has settled") {
            !model.isToolbarRefreshing && frames["toolbar-refresh-skeleton"] == nil
        }
        try await settleNavigationChange(host.controller.view)
        XCTAssertTrue(homeScroll(in: host.controller.view) === scroll)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, originalY, accuracy: 2)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
        await model.shutdown()
    }

    @MainActor
    func testHomeRefreshPreservesOffsetWhileVisibleAndBehindDetail() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Synthetic home catalog should load") { model.catalogComplete && !model.loading }
        XCTAssertEqual(model.homeRecommendations.count, 10, "Return-position coverage must include the large recommendation banner")
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        let maximum = try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(maximum, 100, "The home fixture must really overflow the compact window")
        let desired = maximum * 0.8

        for behindDetail in [false, true] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: desired))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(host.controller.view)
            let before = scroll.contentView.bounds.origin.y
            XCTAssertGreaterThan(before, 80)
            if behindDetail {
                model.showDetail(model.items[3])
                try await waitUntil("Synthetic home movie detail should load") { !model.detailLoading }
                try await settle(host.controller.view)
            }

            // Both toolbar refresh and player-close refresh replace the catalog
            // with a shorter placeholder before the same cards come back.
            model.refresh()
            XCTAssertTrue(model.items.isEmpty)
            XCTAssertFalse(model.catalogComplete)
            try await settle(host.controller.view)
            try await waitUntil("Refreshed home content should finish loading") {
                model.catalogComplete && !model.loading && !model.detailLoading
            }
            try await settle(host.controller.view)
            if behindDetail {
                model.goBackFromDetail()
                try await settle(host.controller.view)
            }
            XCTAssertEqual(model.page, "home")
            XCTAssertNil(model.detail)
            XCTAssertEqual(scroll.contentView.bounds.origin.y, before, accuracy: 2,
                           "Home must restore its real offset after \(behindDetail ? "a refresh behind detail" : "a visible refresh")")
        }
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testHomeScrollPositionsAreIsolatedByLibrary() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Synthetic home catalog should load") { model.catalogComplete && !model.loading }
        let other = try JSONDecoder().decode(MediaLibrary.self, from: Data(#"{"Id":"other-movies","Name":"另一合成电影库","CollectionType":"movies"}"#.utf8))
        model.saved.connections[0].libraryIDs.append(other.id)
        model.libraries.append(other)
        XCTAssertNil(model.homeSnapshot, "A grant expansion must still retire the old cache")
        XCTAssertFalse(model.homeRecommendations.isEmpty, "The live banner in the original library remains valid")
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        let first = (try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height) * 0.8
        scroll.contentView.scroll(to: NSPoint(x: 0, y: first))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host.controller.view)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 80)

        model.changeLibrary(other.id)
        try await waitUntil("Other synthetic library should load") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 0, accuracy: 1,
                       "A never-visited home library must not inherit another library's offset")
        let second = first * 0.4
        scroll.contentView.scroll(to: NSPoint(x: 0, y: second))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host.controller.view)

        model.changeLibrary("movies")
        try await waitUntil("Original synthetic library should reload") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, first, accuracy: 2)
        model.changeLibrary(other.id)
        try await waitUntil("Other synthetic library should reload") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, second, accuracy: 2)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testHomeScrollPositionsAreIsolatedByConnection() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let originalConnection = try XCTUnwrap(model.connection)
        var otherConnection = originalConnection
        otherConnection.id = UUID()
        otherConnection.name = "另一合成连接"
        model.saved.connections.append(otherConnection)
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Synthetic home catalog should load") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        let originalScroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        let original = (try XCTUnwrap(originalScroll.documentView).bounds.height - originalScroll.contentView.bounds.height) * 0.8
        originalScroll.contentView.scroll(to: NSPoint(x: 0, y: original))
        originalScroll.reflectScrolledClipView(originalScroll.contentView)
        try await settle(host.controller.view)
        XCTAssertGreaterThan(originalScroll.contentView.bounds.origin.y, 80)

        model.switchConnection(otherConnection.id)
        try await waitUntil("Other synthetic connection should load") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        let otherScroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        XCTAssertFalse(otherScroll === originalScroll, "Changing a source really replaces the mounted home view")
        XCTAssertEqual(otherScroll.contentView.bounds.origin.y, 0, accuracy: 1,
                       "A new connection must not inherit a different connection's position, even with the same library ID")
        model.switchConnection(originalConnection.id)
        try await waitUntil("Original synthetic connection should reload") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        let restored = try XCTUnwrap(homeScroll(in: host.controller.view))
        XCTAssertEqual(restored.contentView.bounds.origin.y, original, accuracy: 2,
                       "Returning to the original connection must restore its own position")
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testHomeRestoresConnectionPositionAfterResumeCardsArriveLaterThanCatalog() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        fixture.server.configureResume(count: 3, delay: 0)
        let model = fixture.model
        let originalConnection = try XCTUnwrap(model.connection)
        var otherConnection = originalConnection
        otherConnection.id = UUID()
        otherConnection.name = "另一合成连接"
        model.saved.connections.append(otherConnection)
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Initial catalog and resume cards should load") {
            model.catalogComplete && !model.loading && model.continuing.count == 3
        }
        try await settle(host.controller.view)
        let originalScroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        let originalMaximum = try XCTUnwrap(originalScroll.documentView).bounds.height - originalScroll.contentView.bounds.height
        let original = originalMaximum * 0.95
        originalScroll.contentView.scroll(to: NSPoint(x: 0, y: original))
        originalScroll.reflectScrolledClipView(originalScroll.contentView)
        try await settle(host.controller.view)
        XCTAssertGreaterThan(originalScroll.contentView.bounds.origin.y, 200,
                             "Start deep enough to detect a reset to the top")

        model.switchConnection(otherConnection.id)
        try await waitUntil("Other connection should load its resume rail") {
            model.catalogComplete && !model.loading && model.continuing.count == 3
        }
        try await settle(host.controller.view)
        XCTAssertEqual(try XCTUnwrap(homeScroll(in: host.controller.view)).contentView.bounds.origin.y, 0, accuracy: 1)

        let resumeDelivery = DispatchQueue(label: "BrowseViewLayoutTests.returningResume")
        let returningScroll: NSScrollView
        resumeDelivery.suspend()
        do {
            defer { resumeDelivery.resume() }
            fixture.server.configureResume(count: 3, delay: 0, deliveryQueue: resumeDelivery)
            model.switchConnection(originalConnection.id)
            try await waitUntil("Catalog should finish before the delayed resume reply") { model.catalogComplete && !model.loading }
            XCTAssertTrue(model.continuingLoading)
            // Keep the resume reply pending beyond the scroll coordinator's
            // retry window so the placeholder geometry can be measured.
            try await Task.sleep(for: .milliseconds(180))
            try await settle(host.controller.view)
            XCTAssertTrue(model.continuing.isEmpty, "The test must exercise a genuinely late resume response")
            returningScroll = try XCTUnwrap(homeScroll(in: host.controller.view))
            let temporaryMaximum = try XCTUnwrap(returningScroll.documentView).bounds.height - returningScroll.contentView.bounds.height
            XCTAssertEqual(temporaryMaximum, originalMaximum, accuracy: 2,
                           "The waiting resume rail must already reserve the final scroll range")
        }
        try await waitUntil("The delayed resume cards should finish loading") { model.continuing.count == 3 }
        try await settle(host.controller.view)
        XCTAssertEqual(returningScroll.contentView.bounds.origin.y, original, accuracy: 2,
                       "Restoration must wait for both catalog and resume geometry after returning to a source")
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testHomeReadinessWaitsForCurrentResumeWithoutBlockingCatalogOrTrustingCancelledRequests() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        fixture.server.configureResume(count: 3, delay: 0.5)
        model.refresh()
        try await waitUntil("Catalog should become usable independently of resume") { model.catalogComplete && !model.loading }
        XCTAssertFalse(model.items.isEmpty)
        XCTAssertTrue(model.continuing.isEmpty)
        XCTAssertTrue(model.continuingLoading)
        XCTAssertFalse(model.homeContentReady)

        fixture.server.configureResume(count: 1, delay: 0.5)
        model.refresh()
        try await waitUntil("Replacement catalog should become usable") { model.catalogComplete && !model.loading }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(model.continuingLoading, "Cancellation cleanup from the old request must not release the new request's home readiness")
        XCTAssertFalse(model.homeContentReady)
        try await waitUntil("Only the current resume reply should complete the home") {
            !model.continuingLoading && model.continuing.count == 1
        }
        XCTAssertTrue(model.homeContentReady)

        fixture.server.configureResume(count: 3, delay: 1)
        model.refresh()
        try await waitUntil("Catalog should finish before shutdown") { model.catalogComplete && !model.loading }
        XCTAssertTrue(model.continuingLoading)
        await model.shutdown()
        XCTAssertFalse(model.continuingLoading)
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testHomeReadinessSettlesAfterResumeFailureAndEarlyRequestFailures() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        fixture.server.configureResume(count: 0, delay: 0.2, status: 500)
        model.refresh()
        try await waitUntil("A failed resume request should release home readiness") {
            model.homeContentReady && model.errorMessage?.contains("继续观看") == true
        }
        XCTAssertTrue(model.catalogComplete)
        XCTAssertFalse(model.items.isEmpty, "Resume failure must leave the completed catalog usable")
        XCTAssertTrue(model.continuing.isEmpty)

        fixture.server.setCatalogFailure(true)
        fixture.server.configureResume(count: 0, delay: 0.3)
        model.refresh()
        try await waitUntil("Catalog failure should finish before the independent resume request") {
            model.catalogFailed && !model.loading
        }
        XCTAssertTrue(model.continuingLoading)
        XCTAssertFalse(model.homeContentReady)
        try await waitUntil("Independent resume completion should settle the failed home layout") { model.homeContentReady }

        let unavailable = try makeFixture()
        unavailable.saved.selectedID = nil
        unavailable.refresh()
        XCTAssertTrue(unavailable.homeContentReady, "No selected connection must not leave a permanent pending flag")
        unavailable.saved.selectedID = unavailable.saved.connections[0].id
        unavailable.refresh()
        try await waitUntil("Synthetic credential failure should finish the request") { unavailable.catalogFailed && !unavailable.loading }
        XCTAssertTrue(unavailable.homeContentReady, "Failure before starting Resume must also clear its pending state")
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testHomeFailedRefreshClampsToAvailableContentAndRetryRestoresPosition() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Synthetic home catalog should load") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(homeScroll(in: host.controller.view))
        let original = (try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height) * 0.8
        scroll.contentView.scroll(to: NSPoint(x: 0, y: original))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host.controller.view)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 80)

        fixture.server.setCatalogFailure(true)
        model.refresh()
        try await waitUntil("Synthetic catalog failure should be visible") { model.catalogFailed && !model.loading }
        try await settle(host.controller.view)
        let available = max(0, (scroll.documentView?.bounds.height ?? 0) - scroll.contentView.bounds.height)
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.origin.y, 0)
        XCTAssertLessThanOrEqual(scroll.contentView.bounds.origin.y, available + 1,
                                "Failure must leave a reachable scroll position rather than an empty viewport")
        fixture.server.setCatalogFailure(false)
        model.refresh()
        try await waitUntil("Synthetic retry should finish loading") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, original, accuracy: 2,
                       "A transient short failure page must not replace the remembered browsing position")
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testArtworkRequestIdentityPreservesFieldBoundariesAndSourceOrder() async throws {
        let model = try makeFixture()
        func key(_ tags: [String], library: String = "电影", width: Int = 1600,
                 role: MediaArtworkRole = .landscape) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: [
                "Id": "movie", "Name": "测试", "Type": "Movie", "BackdropImageTags": tags
            ])
            let item = try JSONDecoder().decode(MediaItem.self, from: data)
            return MediaPoster.requestKey(model: model, item: item, role: role, requestWidth: width, libraryID: library)
        }
        let original = try key(["one", "two"])
        XCTAssertEqual(try key(["one", "two"], width: 3000), original, "Resolve the same bounded rendition")
        XCTAssertNotEqual(try key(["two", "one"]), original)
        XCTAssertNotEqual(try key(["one", "changed"]), original)
        XCTAssertNotEqual(try key(["one", "two"], library: "电影 2"), original)
        XCTAssertNotEqual(try key(["one", "two"], width: 600), original)
        XCTAssertNotEqual(try key(["one", "two"], role: .detailBackdrop), original)
        XCTAssertNotEqual(try key(["one:two", "three"]), try key(["one", "two:three"]))
        XCTAssertNotEqual(try key([], library: "电影movieBackdropone0"), try key(["one"]))
        await model.shutdown()
    }

    @MainActor
    func testLibraryCardKeepsItsLoadedLabelWhenKeyboardCommandsAreSuspended() async throws {
        final class Probe { var mounts = Set<UUID>() }
        struct Artwork: View {
            let probe: Probe
            @State private var lifetime = UUID()
            var body: some View {
                probe.mounts.insert(lifetime)
                return Color.clear.frame(width: 60, height: 90)
            }
        }
        _ = NSApplication.shared
        let model = try makeFixture()
        let item = try XCTUnwrap(model.items.first)
        let probe = Probe()
        func card(active: Bool) -> some View {
            let move: ((MoveCommandDirection) -> Void)? = active ? { _ in } : nil
            return DetailEntryButton(model: model, item: item, kind: "library", keyboardMove: move) {
                Artwork(probe: probe)
            }.disabled(!active)
        }
        let host = NSHostingView(rootView: card(active: true))
        host.frame.size = CGSize(width: 80, height: 120)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(probe.mounts.count, 1)
        for active in [false, true] {
            host.rootView = card(active: active)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(probe.mounts.count, 1, "Changing keyboard handlers must preserve the mounted poster")
        }
        await model.shutdown()
    }

    @MainActor
    func testUnvisitedLibraryDoesNotMountBehindHomeOrOtherScopes() async throws {
        _ = NSApplication.shared
        let model = try makeFixture()
        model.page = "home"
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        func grid(_ node: NSView) -> NSView? {
            if node.identifier?.rawValue == "library-results-grid" { return node }
            return node.subviews.lazy.compactMap { grid($0) }.first
        }
        for page in ["home", "favorites", "home"] {
            model.page = page
            try await settleNavigationChange(view)
            XCTAssertFalse(model.libraryGridItems.isEmpty)
            XCTAssertNil(grid(view), "Loading the catalog on \(page) should not build every library cell")
        }
        model.page = "library"
        try await settleNavigationChange(view)
        let original = try XCTUnwrap(grid(view))
        model.page = "home"
        try await settleNavigationChange(view)
        XCTAssertTrue(grid(view) === original)
        model.selectedLibraryID = "series"
        try await settleNavigationChange(view)
        XCTAssertNil(grid(view), "A newly selected library has not been visited")
        model.page = "library"
        try await settleNavigationChange(view)
        XCTAssertFalse(try XCTUnwrap(grid(view)) === original)
        await model.shutdown()
    }

    @MainActor
    func testLibraryScrollOffsetSurvivesDetailAndHomeRoundTrips() async throws {
        _ = NSApplication.shared
        let model = try makeFixture()
        model.page = "library"
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(libraryScroll(in: host.controller.view), "The synthetic long library must expose a scrollable document")
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.height - scroll.contentView.bounds.height, 400)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 350))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host.controller.view)
        let originalOffset = scroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(originalOffset, 200, "Verify a real scroll happened before checking preservation")

        model.detail = model.items[3]
        try await settle(host.controller.view)
        model.dismissDetail()
        try await settle(host.controller.view)
        XCTAssertTrue(libraryScroll(in: host.controller.view) === scroll,
                      "Opening detail must retain the mounted library NSScrollView")
        XCTAssertEqual(scroll.contentView.bounds.origin.y, originalOffset, accuracy: 1,
                       "Returning from detail must retain the exact browsing position")

        model.page = "home"
        try await settle(host.controller.view)
        model.page = "library"
        try await settle(host.controller.view)
        XCTAssertTrue(libraryScroll(in: host.controller.view) === scroll)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, originalOffset, accuracy: 1,
                       "Switching sidebar routes must not reset the library position")
    }

    @MainActor
    func testLibraryRefreshBehindDetailRestoresThePreviouslyVisibleRow() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.page = "library"
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Initial synthetic catalog should finish loading") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(libraryScroll(in: host.controller.view))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1600))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host.controller.view)
        let before = scroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(before, 1200, "The test must start well below the first poster row")

        model.showDetail(model.items[18])
        try await waitUntil("Synthetic movie detail should load") { !model.detailLoading }
        try await settle(host.controller.view)
        model.refresh()
        XCTAssertTrue(model.items.isEmpty, "Exercise the real empty-catalog phase, not just a mounted detail overlay")
        XCTAssertFalse(model.catalogComplete)
        try await waitUntil("Refreshed synthetic catalog should finish loading") { model.catalogComplete && !model.loading && !model.detailLoading }
        try await settle(host.controller.view)
        model.goBackFromDetail()
        try await settle(host.controller.view)
        let restored = try XCTUnwrap(libraryScroll(in: host.controller.view))
        XCTAssertEqual(model.page, "library")
        XCTAssertNil(model.detail)
        XCTAssertEqual(restored.contentView.bounds.origin.y, before, accuracy: 360,
                       "After catalog replacement the remembered poster row must be within one row, rather than returning to the top")
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testRefreshKeepsVisibleColdEpisodeAndMetadataSlotsAtTheirScrolledLocations() async throws {
        for series in [true, false] {
            let fixture = makeAPIFixture()
            let model = fixture.model
            let pending = DispatchQueue(label: "cold-scrolled-detail")
            pending.suspend()
            var released = false
            defer {
                if !released { pending.resume() }
                fixture.session.invalidateAndCancel()
                BrowseLayoutURLProtocol.handler = nil
            }
            model.refresh()
            try await waitUntil("Catalog is available for detail navigation") { model.homeContentReady }
            let item = series
                ? try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: fixture.server.series))
                : try XCTUnwrap(model.items.first)
            let server = fixture.server
            BrowseLayoutURLProtocol.handler = { request in
                var reply = server.reply(to: request)
                if let path = request.url?.path, path.hasSuffix("/" + item.id) || path.hasPrefix("/Shows/") {
                    reply.deliveryQueue = pending
                }
                return reply
            }
            let size = NSSize(width: 930, height: 650)
            var frames: [String: CGRect] = [:], regions: [ShelfRefreshRegion] = []
            let memory = BrowseScrollMemory()
            if !series {
                // Stream placeholders are only visible when this section is open.
                memory.setResourcesExpanded(true, for: "\(try XCTUnwrap(model.connection).id.uuidString)|\(item.id)")
            }
            let host = makeHost(model: model, size: size, memory: memory, sidebarReport: { frames = $0 }, shelfReport: { regions = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            let view = host.controller.view
            try await settle(view)
            let browseIDs = Set(scrollViews(in: view).map(ObjectIdentifier.init))
            model.showDetail(item)
            if series { model.showAllEpisodes() }
            try await settle(view)
            let scroll = try XCTUnwrap(detailScroll(in: view, excluding: browseIDs))
            let bottom = try XCTUnwrap(scroll.documentView).bounds.height - scroll.contentView.bounds.height
            XCTAssertGreaterThan(bottom, 40)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: bottom))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(view)
            XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 40)
            let cards: [ShelfRefreshRegion]
            if series {
                cards = Array(regions.filter { $0.isBackdrop && $0.cornerRadius == 8 && $0.visibleFrame == $0.frame }.prefix(2))
            } else {
                let credit = try XCTUnwrap(regions.first {
                    $0.cornerRadius == 14 && $0.frame.size == CGSize(width: 80, height: 80) && $0.visibleFrame == $0.frame
                })
                let stream = try XCTUnwrap(regions.first { $0.cornerRadius == 10 && $0.isBackdrop && $0.frame.width == 250 })
                cards = [credit, stream]
            }
            XCTAssertEqual(cards.count, 2, "Two visible cold cards must be measured before refresh")
            XCTAssertTrue(model.isLoadingPresentedDetailMetadata)
            model.refreshFromToolbar()
            try await waitUntil("Cold detail refresh freezes the current viewport") { frames["toolbar-refresh-skeleton"] != nil }
            try await settle(view)
            let overlay = try XCTUnwrap(frames["toolbar-refresh-skeleton"])
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            for card in cards {
                // Sample the side padding of a panel, away from its inset text and artwork.
                let x = card.isBackdrop ? card.visibleFrame.minX + 4 : card.visibleFrame.midX
                let point = CGPoint(x: overlay.minX + x, y: overlay.minY + card.visibleFrame.midY)
                let sample = try renderedColor(bitmap, at: point, viewSize: size)
                XCTAssertEqual(sample.blueComponent, card.isBackdrop ? 0.148 : 0.21, accuracy: 0.025)
            }
            pending.resume()
            released = true
            try await waitUntil("Resolving native jobs releases the cover") { !model.isToolbarRefreshing && !model.detailLoading }
            await model.shutdown()
        }
    }

    @MainActor
    func testManualRefreshHoldsVisibleEpisodeRowsAfterDeepScroll() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let size = NSSize(width: 930, height: 650)
        var frames: [String: CGRect] = [:]
        var regions: [ShelfRefreshRegion] = []
        let host = makeHost(model: model, size: size, sidebarReport: { frames = $0 }, shelfReport: { regions = $0 })
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Initial catalog is ready") { model.homeContentReady }
        try await settle(host.controller.view)
        let browseIDs = Set(scrollViews(in: host.controller.view).map(ObjectIdentifier.init))
        let series = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: fixture.server.series))
        model.showDetail(series)
        try await waitUntil("Series rows are ready") { !model.seriesLoading && !model.detailLoading && model.seasons.count == 2 }
        model.selectSeason("season-2")
        model.showAllEpisodes()
        try await settle(host.controller.view)
        let scroll = try XCTUnwrap(detailScroll(in: host.controller.view, excluding: browseIDs))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 1700))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host.controller.view)
        let offset = scroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(offset, 1300)
        let rows = regions.filter { $0.isBackdrop && $0.cornerRadius == 8 && $0.visibleFrame.height > 45 }
        XCTAssertGreaterThanOrEqual(rows.count, 2)
        fixture.server.configureResume(count: 0, delay: 1.2)
        model.refreshFromToolbar()
        try await waitUntil("Deep detail viewport has a skeleton") { frames["toolbar-refresh-skeleton"] != nil }
        try await settle(host.controller.view)
        let overlay = try XCTUnwrap(frames["toolbar-refresh-skeleton"])
        let bitmap = try XCTUnwrap(host.controller.view.bitmapImageRepForCachingDisplay(in: host.controller.view.bounds))
        host.controller.view.cacheDisplay(in: host.controller.view.bounds, to: bitmap)
        for row in rows.prefix(2) {
            let point = CGPoint(x: overlay.minX + row.visibleFrame.midX, y: overlay.minY + row.visibleFrame.midY)
            let sample = try renderedColor(bitmap, at: point, viewSize: size)
            XCTAssertEqual(sample.blueComponent, 0.148, accuracy: 0.035, "Each original episode row is drawn in its pre-refresh position")
        }
        try await waitUntil("Series refresh settles") { !model.isToolbarRefreshing }
        try await settleNavigationChange(host.controller.view)
        XCTAssertEqual(model.selectedSeasonID, "season-2")
        XCTAssertTrue(detailScroll(in: host.controller.view, excluding: browseIDs) === scroll)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, offset, accuracy: 2)
        await model.shutdown()
    }

    @MainActor
    func testAllEpisodesReturnsToPreviewAndRemembersSelectedEpisodeAcrossHistory() async throws {
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.refresh()
        try await waitUntil("Fixture catalog") { model.homeContentReady }
        let series = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: fixture.server.series))
        model.showDetail(series)
        try await waitUntil("Series details") { !model.seriesLoading && !model.detailLoading && model.seasons.count == 2 }
        model.selectSeason("season-2")
        let chosen = model.episodes[20]
        model.showAllEpisodes()
        XCTAssertTrue(model.seriesPresentation.showsAll)
        model.preview(chosen)
        XCTAssertFalse(model.seriesPresentation.showsAll)
        XCTAssertEqual(model.seriesPresentation.batch, 2)
        XCTAssertEqual(model.seriesPlaybackCandidate?.id, chosen.id)
        model.showAllEpisodes()
        model.navigateBack()
        try await waitUntil("Return to detail") { !model.seriesLoading && !model.detailLoading }
        XCTAssertFalse(model.seriesPresentation.showsAll)
        XCTAssertEqual(model.previewEpisode?.id, chosen.id)
        model.navigateForward()
        try await waitUntil("Forward to full season") { !model.seriesLoading && !model.detailLoading }
        XCTAssertTrue(model.seriesPresentation.showsAll)
        model.showDetail(chosen)
        try await waitUntil("Episode detail") { !model.detailLoading }
        model.goBackFromDetail()
        try await waitUntil("Return to full season") { !model.seriesLoading && !model.detailLoading }
        XCTAssertTrue(model.seriesPresentation.showsAll)
        XCTAssertEqual(model.selectedSeasonID, "season-2")
        model.goBackFromDetail()
        XCTAssertFalse(model.seriesPresentation.showsAll)
        model.selectSeason("season-1")
        XCTAssertEqual(model.seriesPresentation.batch, 0)
        XCTAssertNil(model.previewEpisode)
        await model.shutdown()
    }

    @MainActor
    func testSeriesEpisodeRoundTripRestoresSeasonAndVisibleEpisodeThenRemembersReturnToTop() async throws {
        _ = NSApplication.shared
        let fixture = makeAPIFixture()
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        model.page = "library"
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Initial synthetic catalog should load") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        let browseScrollIDs = Set(scrollViews(in: host.controller.view).map(ObjectIdentifier.init))
        let series = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: fixture.server.series))
        model.showDetail(series)
        try await waitUntil("All synthetic seasons and episodes should load") { !model.seriesLoading && !model.detailLoading && model.seasons.count == 2 }
        model.selectSeason("season-2")
        model.showAllEpisodes()
        try await settle(host.controller.view)
        XCTAssertEqual(model.episodes.count, 60)
        let seriesScroll = try XCTUnwrap(detailScroll(in: host.controller.view, excluding: browseScrollIDs))
        let documentHeight = try XCTUnwrap(seriesScroll.documentView).bounds.height
        seriesScroll.contentView.scroll(to: NSPoint(x: 0, y: 1700))
        seriesScroll.reflectScrolledClipView(seriesScroll.contentView)
        try await settle(host.controller.view)
        let before = seriesScroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(before, 1300)
        let oneEpisodeRow = ceil(documentHeight / CGFloat(model.episodes.count)) + 20
        let episode = model.episodes[12]
        model.showDetail(episode)
        try await waitUntil("Synthetic episode detail should load") { model.detail?.id == episode.id && !model.detailLoading }
        try await settle(host.controller.view)
        model.goBackFromDetail()
        try await waitUntil("Returning should reload the remembered season") {
            model.detail?.id == series.id && !model.seriesLoading && !model.detailLoading && model.selectedSeasonID == "season-2"
        }
        try await settle(host.controller.view)
        let restored = try XCTUnwrap(detailScroll(in: host.controller.view, excluding: browseScrollIDs))
        XCTAssertEqual(model.episodes.first?.seasonID, "season-2")
        XCTAssertEqual(restored.contentView.bounds.origin.y, before, accuracy: oneEpisodeRow,
                       "Returning from episode detail must restore the previously visible episode row")

        // Going back to the synopsis is an intentional new position. A stale
        // episode anchor must not pull the next visit down into the season list.
        restored.contentView.scroll(to: .zero)
        restored.reflectScrolledClipView(restored.contentView)
        try await settle(host.controller.view)
        XCTAssertEqual(restored.contentView.bounds.origin.y, 0, accuracy: 1)
        model.showDetail(episode)
        try await waitUntil("Episode should reopen") { model.detail?.id == episode.id && !model.detailLoading }
        try await settle(host.controller.view)
        model.goBackFromDetail()
        try await waitUntil("Series should return after the second episode visit") {
            model.detail?.id == series.id && !model.seriesLoading && !model.detailLoading && model.selectedSeasonID == "season-2"
        }
        try await settle(host.controller.view)
        let top = try XCTUnwrap(detailScroll(in: host.controller.view, excluding: browseScrollIDs))
        XCTAssertEqual(top.contentView.bounds.origin.y, 0, accuracy: 40,
                       "Returning after scrolling to the synopsis must not restore the stale episode anchor")
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testExpandedSeriesOverviewAndEpisodePositionSurviveEpisodeDetailRoundTrip() async throws {
        _ = NSApplication.shared
        let longOverview = (1...18).map { paragraph in
            "第 \(paragraph) 段合成简介。沿海小城的居民踏上漫长旅程，在不同季节里寻找失散的朋友，记录熟悉街道与陌生风景的变化。这些文字仅用于验证展开简介后，返回详情仍保持相同的内容高度与分集浏览位置。"
        }.joined(separator: "\n\n")
        let fixture = makeAPIFixture(seriesOverview: longOverview)
        defer { fixture.session.invalidateAndCancel(); BrowseLayoutURLProtocol.handler = nil }
        let model = fixture.model
        let memory = BrowseScrollMemory()
        model.page = "library"
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650), memory: memory)
        defer { host.window.contentViewController = nil; host.window.close() }
        model.refresh()
        try await waitUntil("Initial synthetic catalog should load") { model.catalogComplete && !model.loading }
        try await settle(host.controller.view)
        let browseScrollIDs = Set(scrollViews(in: host.controller.view).map(ObjectIdentifier.init))
        let series = try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: fixture.server.series))
        let detailScope = "\(try XCTUnwrap(model.connection).id.uuidString)|\(series.id)"
        model.showDetail(series)
        try await waitUntil("Long-overview series and its episodes should load") {
            !model.seriesLoading && !model.detailLoading && model.seasons.count == 2
        }
        model.selectSeason("season-2")
        try await settle(host.controller.view)
        let seriesScroll = try XCTUnwrap(detailScroll(in: host.controller.view, excluding: browseScrollIDs))
        let collapsedHeight = try XCTUnwrap(seriesScroll.documentView).bounds.height
        XCTAssertFalse(memory.overviewExpanded(for: detailScope))

        // This is the same published state changed by the synopsis disclosure
        // button. Measure its visible layout effect before exercising navigation.
        memory.setOverviewExpanded(true, for: detailScope)
        try await settle(host.controller.view)
        let expandedHeight = try XCTUnwrap(seriesScroll.documentView).bounds.height
        XCTAssertGreaterThan(expandedHeight, collapsedHeight + 400,
                             "The synthetic synopsis must add enough height to expose a collapsed-on-return regression")
        seriesScroll.contentView.scroll(to: NSPoint(x: 0, y: expandedHeight - seriesScroll.contentView.bounds.height))
        seriesScroll.reflectScrolledClipView(seriesScroll.contentView)
        try await settle(host.controller.view)
        let beforeOffset = seriesScroll.contentView.bounds.origin.y
        let beforeHeight = try XCTUnwrap(seriesScroll.documentView).bounds.height
        XCTAssertGreaterThan(beforeOffset, 400, "Start at the episode rail below the expanded synopsis")

        let episode = model.episodes[12]
        model.showDetail(episode)
        try await waitUntil("Synthetic episode detail should load") { model.detail?.id == episode.id && !model.detailLoading }
        try await settle(host.controller.view)
        model.goBackFromDetail()
        try await waitUntil("Returning should reload the series and remembered season") {
            model.detail?.id == series.id && !model.seriesLoading && !model.detailLoading && model.selectedSeasonID == "season-2"
        }
        try await settle(host.controller.view)
        let restored = try XCTUnwrap(detailScroll(in: host.controller.view, excluding: browseScrollIDs))
        let restoredHeight = try XCTUnwrap(restored.documentView).bounds.height
        XCTAssertTrue(memory.overviewExpanded(for: detailScope), "The synopsis disclosure must remain expanded after returning")
        XCTAssertGreaterThan(restoredHeight, collapsedHeight + 400,
                             "Stored disclosure state must also restore the actual expanded content geometry")
        XCTAssertEqual(restoredHeight, beforeHeight, accuracy: 2,
                       "The same episode position requires the same expanded synopsis height")
        XCTAssertEqual(restored.contentView.bounds.origin.y, beforeOffset, accuracy: 2,
                       "Returning must preserve the episode position measured with the synopsis expanded")
        XCTAssertEqual(model.episodes.first?.seasonID, "season-2")
        XCTAssertEqual(fixture.server.unexpectedPaths, [])
    }

    @MainActor
    func testWelcomeOffersEachServerShortcut() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }
        let model = try makeFixture()
        model.saved = SavedApplication()
        let host = makeHost(model: model, size: NSSize(width: 930, height: 650))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)
        let ids = accessibilityIdentifiers(in: host.controller.view)
        XCTAssertTrue(ids.contains("welcome-add-server"))
        for kind in ServerKind.allCases {
            XCTAssertTrue(ids.contains("welcome-add-" + kind.rawValue), kind.name)
        }
        await model.shutdown()
    }

    @MainActor
    func testToolbarAndDetailRespectMediaServerCapabilities() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }
        for kind in ServerKind.allCases {
            let model = try makeFixture(kind: kind)
            var frames: [String: CGRect] = [:]
            let host = makeHost(model: model, size: NSSize(width: 1220, height: 820), sidebarReport: { frames = $0 })
            defer { host.window.contentViewController = nil; host.window.close() }
            host.window.orderFront(nil)
            let view = host.controller.view
            try await settle(view)
            let favorites = [ServerKind.emby, .jellyfin, .ugreen].contains(kind)
            XCTAssertNotNil(frames["toolbar-title"], kind.name)
            XCTAssertEqual(frames["toolbar-tabs"] != nil, favorites, kind.name)
            XCTAssertEqual(frames["navigation-favorites"] != nil, favorites, kind.name)
            var movie = try XCTUnwrap(model.items.first)
            movie.id = "123" // Plex and compatible NAS require a numeric media ID.
            model.detail = movie
            try await settleNavigationChange(view)
            let detail = accessibilityIdentifiers(in: view)
            XCTAssertTrue(detail.contains("detail-primary-play"), kind.name)
            XCTAssertEqual(detail.contains("detail-favorite-action"), favorites, kind.name)
            XCTAssertEqual(detail.contains("detail-played-action"), favorites || kind == .plex, kind.name)
            XCTAssertEqual(detail.contains("detail-playback-options"), kind == .emby || kind == .jellyfin, kind.name)
            await model.shutdown()
        }
    }

    @MainActor
    func testHiddenBrowseRoutesAreNotExposedToAccessibility() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }
        let model = try makeFixture()
        let host = makeHost(model: model, size: NSSize(width: 1220, height: 820))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)
        // Hosted controls may be reachable through more than one AX parent.
        // Count distinct menu objects, including any created by label glyphs.
        func assertSingleMenu(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
            let matches = nodes(in: host.controller.view).filter { node in
                guard node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
                      node.value(forKey: "accessibilityIdentifier") as? String == identifier,
                      node.responds(to: NSSelectorFromString("accessibilityRole")),
                      let role = node.value(forKey: "accessibilityRole") as? String else { return false }
                return role == "AXMenuButton" || role == "AXPopUpButton"
            }
            let objects = Set(matches.map(ObjectIdentifier.init))
            func attributes(_ node: NSObject) -> [String: String] {
                var values: [String: String] = [:]
                for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityDescription", "accessibilityValue"]
                where node.responds(to: NSSelectorFromString(key)) {
                    let raw = node.value(forKey: key)
                    if let text = (raw as? NSAttributedString)?.string ?? raw as? String, !text.isEmpty {
                        values[key] = text
                    }
                }
                return values
            }
            let detail = matches.map { node in
                "\(type(of: node)) · \(attributes(node)) · \(String(describing: (node as AnyObject).accessibilityFrame?()))"
            }
            XCTAssertEqual(objects.count, 1, "\(identifier) · \(detail)", file: file, line: line)
            XCTAssertFalse(matches.contains { attributes($0).isEmpty }, "\(identifier) · \(detail)", file: file, line: line)
        }
        let home = accessibilityIdentifiers(in: host.controller.view)
        XCTAssertTrue(home.contains("home-scroll"), "The visible home scroll must be present in the mounted window's accessibility tree")
        XCTAssertTrue(home.contains("navigation-favorites"))
        XCTAssertTrue(home.contains("sidebar-source"))
        XCTAssertTrue(home.contains("toolbar-library"))
        assertSingleMenu("sidebar-source")
        assertSingleMenu("toolbar-library")
        assertSingleMenu("toolbar-more")
        if #available(macOS 26, *) {
            let controls = nodes(in: host.controller.view)
            for id in ["sidebar-toggle", "toolbar-search", "toolbar-more"] {
                let button = try XCTUnwrap(controls.first { ($0 as AnyObject).accessibilityIdentifier?() == id }, id)
                let frame = try XCTUnwrap((button as AnyObject).accessibilityFrame?())
                XCTAssertEqual(frame.width, 36, accuracy: 0.5, id)
                XCTAssertEqual(frame.height, 36, accuracy: 0.5, id)
            }
        }
        XCTAssertTrue(home.contains("toolbar-search"))
        XCTAssertFalse(home.contains("toolbar-refresh"))
        XCTAssertFalse(home.contains("toolbar-back"))
        XCTAssertFalse(home.contains("toolbar-forward"))
        XCTAssertFalse(home.contains("toolbar-go"))
        XCTAssertFalse(home.contains("library-scroll"))
        XCTAssertFalse(home.contains("library-search"))

        var preferences = model.applicationPreferences
        preferences.sidebarCollapsed = true
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        try await settleNavigationChange(host.controller.view)
        let compact = accessibilityIdentifiers(in: host.controller.view)
        XCTAssertTrue(compact.contains("toolbar-go"))
        XCTAssertTrue(compact.contains("toolbar-library"))
        assertSingleMenu("toolbar-go")
        assertSingleMenu("toolbar-library")
        assertSingleMenu("toolbar-more")
        XCTAssertTrue(compact.contains("toolbar-search"))
        XCTAssertFalse(compact.contains("toolbar-refresh"))
        XCTAssertFalse(compact.contains("sidebar-source"))
        XCTAssertFalse(compact.contains("navigation-favorites"))
        preferences.sidebarCollapsed = false
        XCTAssertTrue(model.updateApplicationPreferences(preferences))
        try await settleNavigationChange(host.controller.view)

        model.navigate(to: "library")
        try await settle(host.controller.view)
        let library = accessibilityIdentifiers(in: host.controller.view)
        XCTAssertFalse(library.contains("toolbar-library"))
        XCTAssertTrue(library.contains("library-scroll"))
        XCTAssertTrue(library.contains("library-search"))
        XCTAssertFalse(library.contains("home-scroll"))

        XCTAssertFalse(library.contains("toolbar-more"))
        XCTAssertFalse(library.contains("toolbar-back"))
        model.showDetail(try XCTUnwrap(model.items.first))
        try await settle(host.controller.view)
        let detail = accessibilityIdentifiers(in: host.controller.view)
        assertSingleMenu("toolbar-more")
        XCTAssertFalse(detail.contains("toolbar-forward"))
        XCTAssertTrue(detail.contains("toolbar-back"))
        XCTAssertFalse(detail.contains("home-scroll"))
        XCTAssertFalse(detail.contains("library-scroll"))
        XCTAssertFalse(detail.contains("library-search"))
    }

    @MainActor
    private func makeFixture(connectionName: String = "界面验收 · 合成片库", kind: ServerKind = .emby) throws -> ApplicationModel {
        let connection = ServerConnection(kind: kind, name: connectionName, baseURL: URL(string: "https://never-request.invalid")!,
                                          serverID: "fixture-server", userID: "fixture-user", username: "fixture-only", libraryIDs: ["movies", "series"])
        var saved = SavedApplication()
        saved.connections = [connection]; saved.selectedID = connection.id
        let vault = CredentialAccess(read: { _ in throw BrowseFixtureError.credentialsUnavailable }, save: { _, _ in }, remove: { _ in })
        let model = ApplicationModel(storage: BrowseFixtureStorage(saved), credentials: vault,
                                     subtitleArchive: SubtitleArchive(directory: FileManager.default.temporaryDirectory
                                        .appendingPathComponent("seat-ui-layout-unused-\(UUID().uuidString)", isDirectory: true)))
        model.libraries = try JSONDecoder().decode([MediaLibrary].self, from: Data(#"[{"Id":"movies","Name":"电影 · 合成样本","CollectionType":"movies"},{"Id":"series","Name":"剧集 · 合成样本","CollectionType":"tvshows"}]"#.utf8))
        model.selectedLibraryID = "movies"
        model.items = try (0..<60).map { index in
            let json: [String: Any] = [
                "Id": "fixture-\(index)", "Name": index == 0 ? "海岸来信：远行与归途" : String(format: "合成影片 %02d", index), "Type": "Movie",
                "Overview": "这是一份仅供界面验收的合成简介。沿海小城的故事从一次旅程开始，人物在熟悉的街道与陌生的风景中寻找新的生活。所有影片、进度和连接均为测试样本。",
                "ProductionYear": 2020 + index % 7, "Genres": ["剧情", "冒险"], "RunTimeTicks": 5_400_000_0000 as Int64,
                "DateCreated": String(format: "2026-10-%02dT12:00:00Z", 1 + index % 24),
                "UserData": ["PlaybackPositionTicks": index < 3 ? 12_000_000_000 as Int64 : 0, "Played": index % 7 == 6, "IsFavorite": index % 4 == 0]
            ]
            return try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: json))
        }
        model.continuing = Array(model.items.prefix(3))
        model.total = model.items.count
        return model
    }

    @MainActor
    private func makeAPIFixture(seriesOverview: String? = nil, longMovieCopy: Bool = false)
        -> (model: ApplicationModel, session: URLSession, server: BrowseLayoutServer, storage: BrowseFixtureStorage) {
        let server = BrowseLayoutServer(seriesOverview: seriesOverview, longMovieCopy: longMovieCopy)
        BrowseLayoutURLProtocol.handler = { server.reply(to: $0) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BrowseLayoutURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let connection = ServerConnection(kind: .emby, name: "合成验收服务器", baseURL: URL(string: "https://never-request.invalid")!,
                                          serverID: "fixture-server", userID: "fixture-user", username: "fixture-only", libraryIDs: ["movies"])
        var saved = SavedApplication(); saved.connections = [connection]; saved.selectedID = connection.id
        let storage = BrowseFixtureStorage(saved)
        return (makeBrowseModel(storage: storage, session: session), session, server, storage)
    }

    @MainActor
    private func makeBrowseModel(storage: BrowseFixtureStorage, session: URLSession) -> ApplicationModel {
        let credentials = CredentialAccess(read: { _ in "synthetic-token" }, save: { _, _ in }, remove: { _ in })
        return ApplicationModel(storage: storage, credentials: credentials,
                                clientFactory: { MediaServerClient(connection: $0, token: $1, deviceID: $2, session: session) },
                                subtitleArchive: SubtitleArchive(directory: FileManager.default.temporaryDirectory
                                    .appendingPathComponent("seat-ui-layout-unused-\(UUID().uuidString)", isDirectory: true)))
    }

    @MainActor
    private func makeHost(model: ApplicationModel, size: NSSize, memory: BrowseScrollMemory? = nil,
                          navigation: SeatNavigation? = nil, detailPresentation: DetailPresentation? = nil,
                          windowStyle: NSWindow.StyleMask = [.borderless],
                          artworkReport: ((HomeArtworkSnapshot?) -> Void)? = nil,
                          sidebarReport: (([String: CGRect]) -> Void)? = nil,
                          rawSidebarReport: (([String: CGRect]) -> Void)? = nil,
                          shelfReport: (([ShelfRefreshRegion]) -> Void)? = nil,
                          scrolledDetailReport: ((String?) -> Void)? = nil,
                          coordinateAnchor: ((NSView) -> Void)? = nil,
                          layoutReport: ((CGRect) -> Void)? = nil,
                          sourceReport: (([String: CGRect]) -> Void)? = nil,
                          accessibility: (reducedTransparency: Bool, increasedContrast: Bool)? = nil,
                          animateCarousel: Bool = false) -> (controller: NSHostingController<AnyView>, window: NSWindow) {
        var content = AnyView(SeatRootView(model: model, scrollMemory: memory,
                                         navigation: navigation, detailPresentation: detailPresentation))
        if let accessibility {
            content = AnyView(content.environment(\._accessibilityReduceTransparency, accessibility.reducedTransparency)
                .environment(\._colorSchemeContrast, accessibility.increasedContrast ? .increased : .standard))
        }
        if animateCarousel { content = AnyView(content.environment(\._accessibilityReduceMotion, false)) }
        let root = AnyView(content
            .preferredColorScheme(.dark).tint(SeatStyle.accent)
            .onPreferenceChange(HomeArtworkPreferenceKey.self) { artworkReport?($0) }
            .onPreferenceChange(ShelfRefreshRegionsKey.self) { shelfReport?($0) }
            .onPreferenceChange(ScrolledDetailKey.self) { scrolledDetailReport?($0) }
            .onPreferenceChange(NavigationLayoutKey.self) { layoutReport?($0) }
            .onPreferenceChange(DetailSourceFrameKey.self) { sourceReport?($0) }
            .background {
                SeatSidebarGeometry(id: "test-root")
                if let coordinateAnchor { NativeCoordinateAnchor(report: coordinateAnchor) }
            }
            .onControlFramesChange { measured in
                rawSidebarReport?(measured)
                guard let root = measured["test-root"] else { sidebarReport?([:]); return }
                sidebarReport?(measured.mapValues { $0.offsetBy(dx: -root.minX, dy: -root.minY) })
            }
            .transaction { $0.disablesAnimations = !animateCarousel })
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: windowStyle, backing: .buffered, defer: false)
        // The suite repeatedly orders real windows. Avoid AppKit's window
        // transitions filling the worker pool needed by later OpenGL tests.
        // The hosted view still runs its own navigation and artwork animations.
        window.animationBehavior = .none
        if accessibility?.increasedContrast == true {
            window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        }
        if windowStyle.contains(.fullSizeContentView) {
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
        }
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        controller.view.frame = NSRect(origin: .zero, size: size)
        return (controller, window)
    }

    /// Shares the measured SwiftUI root's bounds so AppKit's title-bar buttons
    /// and the SwiftUI controls can be compared in the same window coordinates.
    private struct NativeCoordinateAnchor: NSViewRepresentable {
        let report: (NSView) -> Void

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            report(view)
            return view
        }

        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    @MainActor
    private func settle(_ view: NSView) async throws {
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        view.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func settleNavigationChange(_ view: NSView) async throws {
        try await settle(view)
        // Exercise the settled result even if a nested value-animation creates
        // its own transaction inside the offscreen host's animation override.
        try await Task.sleep(for: .milliseconds(220))
        view.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func waitUntil(_ message: String, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    @MainActor
    private func nativeTextFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { nativeTextFields(in: $0) }
    }

    @MainActor
    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    @MainActor
    private func heroInput(in view: NSView) -> HomeCarouselScrollInput.Probe? {
        (view as? HomeCarouselScrollInput.Probe) ?? view.subviews.lazy.compactMap { self.heroInput(in: $0) }.first
    }

    @MainActor
    private func loadingHomeScroll(in view: NSView) -> NSScrollView? {
        // The carousel input doesn't exist yet. Only Home has two wide placeholder rails.
        scrollViews(in: view).first { scroll in
            guard let document = scroll.documentView, document.bounds.height > scroll.bounds.height else { return false }
            return scrollViews(in: document).filter {
                ($0.documentView?.bounds.width ?? 0) > $0.bounds.width + 10
            }.count >= 2
        }
    }

    @MainActor
    private func homeScroll(in view: NSView) -> NSScrollView? {
        // Anchor this lookup in the actual home banner. The sidebar and hidden
        // library can both overflow at the same window size.
        heroInput(in: view)?.enclosingScrollView
    }

    @MainActor
    private func libraryScroll(in view: NSView) -> NSScrollView? {
        scrollViews(in: view).filter { ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 400 }
            .max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }
    }

    @MainActor
    private func detailScroll(in view: NSView, excluding ids: Set<ObjectIdentifier>) -> NSScrollView? {
        scrollViews(in: view).first { !ids.contains(ObjectIdentifier($0)) }
    }

    @MainActor
    private func assertVerticalScrollDocumentsFit(_ view: NSView, route: String, file: StaticString = #filePath, line: UInt = #line) {
        for scroll in scrollViews(in: view) {
            guard let document = scroll.documentView, document.bounds.height > scroll.contentView.bounds.height + 1 else { continue }
            XCTAssertLessThanOrEqual(document.frame.width, scroll.contentView.bounds.width + 1,
                                     "\(route) vertical content must fit its viewport without horizontal clipping", file: file, line: line)
        }
    }

    @MainActor
    private func menuItems(in element: NSObject) -> [(name: String, frame: CGRect)] {
        func attribute(_ name: String) -> Any? {
            element.responds(to: NSSelectorFromString(name)) ? element.value(forKey: name) : nil
        }
        let children = attribute("accessibilityChildren") as? [NSObject] ?? []
        var items = children.flatMap { menuItems(in: $0) }
        if let role = attribute("accessibilityRole") as? String, ["AXMenuButton", "AXPopUpButton"].contains(role) {
            let name = ["accessibilityLabel", "accessibilityTitle"]
                .compactMap { attribute($0) as? String }.first { !$0.isEmpty }
            if let name, let frame = attribute("accessibilityFrame") as? NSValue {
                items.append((name, frame.rectValue))
            }
        }
        return items
    }

    // SwiftUI's AX objects implement the AppKit selectors without always
    // declaring conformance to NSAccessibilityProtocol in hosted windows.
    @MainActor
    private func nodes(in view: NSObject) -> [NSObject] {
        let children = view.responds(to: NSSelectorFromString("accessibilityChildren"))
            ? view.value(forKey: "accessibilityChildren") as? [NSObject] ?? [] : []
        return [view] + children.flatMap(nodes)
    }
    @MainActor
    private func name(_ element: NSObject) -> String {
        for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] where element.responds(to: NSSelectorFromString(key)) {
            if let value = element.value(forKey: key) as? String, !value.isEmpty { return value }
        }
        return ""
    }

    @MainActor
    private final class ToolbarMenuSelection: NSObject {
        let title: String
        var performed = false
        var entries: [String] = []

        init(title: String) { self.title = title }

        private weak var trackingMenu: NSMenu?

        @objc func menuOpened(_ note: Notification) {
            trackingMenu = note.object as? NSMenu
            RunLoop.main.perform(inModes: [.eventTracking, .common, .default]) {
                MainActor.assumeIsolated {
                    guard let menu = self.trackingMenu else { return }
                    defer { menu.cancelTracking() }
                    self.entries = menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
                    guard let item = menu.item(withTitle: self.title), !item.isHidden, item.isEnabled else { return }
                    menu.performActionForItem(at: menu.index(of: item))
                    self.performed = true
                }
            }
        }
    }

    @MainActor
    @discardableResult
    private func chooseToolbarAction(_ title: String, in view: NSView, menuID: String = "toolbar-more") async throws -> [String] {
        let picker = ToolbarMenuSelection(title: title)
        let center = NotificationCenter.default
        center.addObserver(picker, selector: #selector(ToolbarMenuSelection.menuOpened(_:)),
                           name: NSMenu.didBeginTrackingNotification, object: nil)
        defer { center.removeObserver(picker) }
        try pressAction(menuID, in: view)
        try await waitUntil("Expected enabled menu item \(title)") { picker.performed || !picker.entries.isEmpty }
        XCTAssertTrue(picker.performed, "Expected \(title), got \(picker.entries)")
        return picker.entries
    }

    @MainActor
    private func pressAction(_ identifier: String, in view: NSView) throws {
        let control = try XCTUnwrap(nodes(in: view).first { node in
            node.responds(to: NSSelectorFromString("accessibilityPerformPress")) &&
            node.responds(to: NSSelectorFromString("accessibilityIdentifier")) &&
            node.value(forKey: "accessibilityIdentifier") as? String == identifier
        }, identifier)
        XCTAssertTrue((control as AnyObject).accessibilityPerformPress?() == true, identifier)
    }

    @MainActor
    private func accessibilityIdentifiers(in view: NSView) -> Set<String> {
        var visited: Set<ObjectIdentifier> = []
        var identifiers: Set<String> = []
        func walk(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            // Hosted SwiftUI nodes can implement the accessibility selectors
            // without declaring NSAccessibilityProtocol conformance.
            if element.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               let identifier = element.value(forKey: "accessibilityIdentifier") as? String {
                identifiers.insert(identifier)
            }
            if element.responds(to: NSSelectorFromString("accessibilityChildren")),
               let children = element.value(forKey: "accessibilityChildren") as? [NSObject] {
                children.forEach(walk)
            }
        }
        walk(view)
        return identifiers
    }

    @MainActor
    private func savePreviewIfRequested(_ view: NSView, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["SEATSIX_UI_PREVIEW_DIRECTORY"], !directory.isEmpty else { return }
        guard directory.hasPrefix("/") else { throw BrowseFixtureError.previewDirectoryMustBeAbsolute }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: url.appendingPathComponent(name + ".png"), options: .atomic)
    }

    private func renderedContrast(_ bitmap: NSBitmapImageRep, in region: NSRect, viewSize: NSSize,
                                  darkGlyphs: Bool = false) throws -> Double {
        let luminances = try renderedLuminances(bitmap, in: region, viewSize: viewSize)
        // Compare the median fill with the bright or dark core of the glyphs.
        let ink = luminances[Int(Double(luminances.count - 1) * (darkGlyphs ? 0.02 : 0.98))]
        let fill = luminances[luminances.count / 2]
        return darkGlyphs ? (fill + 0.05) / (ink + 0.05) : (ink + 0.05) / (fill + 0.05)
    }

    private func renderedLuminances(_ bitmap: NSBitmapImageRep, in region: NSRect, viewSize: NSSize) throws -> [Double] {
        let scaleX = Double(bitmap.pixelsWide) / viewSize.width
        let scaleY = Double(bitmap.pixelsHigh) / viewSize.height
        var luminances: [Double] = []
        let pixels = try sRGBPixels(bitmap)
        func linear(_ component: Double) -> Double {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        for y in Int(region.minY * scaleY)..<Int(region.maxY * scaleY) {
            for x in Int(region.minX * scaleX)..<Int(region.maxX * scaleX) {
                let offset = (y * bitmap.pixelsWide + x) * 4
                luminances.append(0.2126 * linear(Double(pixels[offset]) / 255)
                                  + 0.7152 * linear(Double(pixels[offset + 1]) / 255)
                                  + 0.0722 * linear(Double(pixels[offset + 2]) / 255))
            }
        }
        return luminances.sorted()
    }

    private func renderedColor(_ bitmap: NSBitmapImageRep, at point: CGPoint, viewSize: NSSize) throws -> NSColor {
        let x = Int(point.x * Double(bitmap.pixelsWide) / viewSize.width)
        let y = Int(point.y * Double(bitmap.pixelsHigh) / viewSize.height)
        let pixels = try sRGBPixels(bitmap)
        let offset = (y * bitmap.pixelsWide + x) * 4
        return NSColor(srgbRed: Double(pixels[offset]) / 255, green: Double(pixels[offset + 1]) / 255,
                       blue: Double(pixels[offset + 2]) / 255, alpha: Double(pixels[offset + 3]) / 255)
    }

    /// Read the rendered image through a tagged sRGB buffer. AppKit colorAt can
    /// return calibrated RGB even for a tagged bitmap, changing measured gamma.
    private func sRGBPixels(_ bitmap: NSBitmapImageRep) throws -> [UInt8] {
        let image = try XCTUnwrap(bitmap.cgImage)
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: image.width * image.height * 4)
        return Array(UnsafeBufferPointer(start: data, count: image.width * image.height * 4))
    }

    private func assertSameColor(_ actual: NSColor, _ expected: NSColor, _ message: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.01, message, file: file, line: line)
        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.01, message, file: file, line: line)
        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.01, message, file: file, line: line)
    }
}

@MainActor
private final class BrowseArtworkSelection: ObservableObject {
    @Published var currentID: String
    init(currentID: String) { self.currentID = currentID }
}

private struct BrowseArtworkPreloadFixture: View {
    @ObservedObject var model: ApplicationModel
    let items: [MediaItem]
    @ObservedObject var selection: BrowseArtworkSelection
    var body: some View {
        ZStack {
            ForEach(items, id: \.id) { item in
                MediaPoster(model: model, item: item, role: .landscape, requestWidth: 1600,
                            reportsHomeArtwork: true, contributesHomeArtwork: item.id == selection.currentID)
                    .opacity(item.id == selection.currentID ? 1 : 0)
                    .allowsHitTesting(false)
            }
        }.frame(width: 400, height: 240)
    }
}

private final class BrowseFixtureStorage: ApplicationPersisting {
    private var value: SavedApplication
    var rejectWrites = false
    init(_ value: SavedApplication) { self.value = value }
    func load() throws -> SavedApplication { value }
    func save(_ data: SavedApplication) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        value = data
    }
}

private enum BrowseFixtureError: Error {
    case credentialsUnavailable
    case previewDirectoryMustBeAbsolute
}

/// A closed synthetic transport: even an unrecognized request is answered here,
/// never passed to a real HTTP stack or to user-configured connections.
private final class BrowseLayoutURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        let body: [String: Any]
        var status = 200
        var delay: TimeInterval = 0.04
        var deliveryQueue: DispatchQueue = .global()
        var imageData: Data?
        var didComplete: (() -> Void)?
        var didCancel: (() -> Void)?
    }
    static var handler: ((URLRequest) -> Reply)?
    private let lock = NSLock()
    private var cancelled = false
    private var didCancel: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let response = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        lock.lock(); didCancel = response.didCancel; lock.unlock()
        response.deliveryQueue.asyncAfter(deadline: .now() + response.delay) { [self] in
            lock.lock(); let stopped = cancelled; lock.unlock()
            guard !stopped else { return }
            do {
                let data = try response.imageData ?? JSONSerialization.data(withJSONObject: response.body)
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: nil,
                                                                  headerFields: ["Content-Type": response.imageData == nil ? "application/json" : "image/png"])!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
                response.didComplete?()
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
    override func stopLoading() {
        lock.lock()
        cancelled = true
        let callback = didCancel
        didCancel = nil
        lock.unlock()
        callback?()
    }
}

private final class BrowseLayoutServer: @unchecked Sendable {
    private let lock = NSLock()
    private var unknown: [String] = []
    private var catalogFailure = false
    private var resumeCount = 0
    private var resumeDelay: TimeInterval = 0.04
    private var resumeStatus = 200
    private var resumeDeliveryQueue: DispatchQueue = .global()
    private var artworkData: Data?
    private var artworkByItem: [String: [MediaArtworkSource.ImageType: (data: Data, delay: TimeInterval)]] = [:]
    private var artworkRequestCounts: [String: [MediaArtworkSource.ImageType: [Int: Int]]] = [:]
    private var completedHeroArtwork: Set<String> = []
    var heroArtworkRequestsByItem: [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return artworkRequestCounts.compactMapValues { $0[.backdrop]?[1600] }
    }
    func artworkRequestCount(_ type: MediaArtworkSource.ImageType, itemID: String, width: Int? = nil) -> Int {
        lock.lock(); defer { lock.unlock() }
        if let width { return artworkRequestCounts[itemID]?[type]?[width] ?? 0 }
        return artworkRequestCounts[itemID]?[type]?.values.reduce(0, +) ?? 0
    }
    var completedHeroArtworkIDs: Set<String> { lock.lock(); defer { lock.unlock() }; return completedHeroArtwork }
    func setMovieResumePosition(_ ticks: Int64) {
        lock.lock(); defer { lock.unlock() }
        for index in movies.indices {
            movies[index]["UserData"] = ["PlaybackPositionTicks": ticks, "Played": false]
        }
    }
    func configureArtwork(_ data: Data) { lock.lock(); artworkData = data; lock.unlock() }
    func configureArtwork(_ data: Data, itemID: String, delay: TimeInterval, type: MediaArtworkSource.ImageType = .backdrop) {
        lock.lock(); artworkByItem[itemID, default: [:]][type] = (data, delay); lock.unlock()
    }
    var unexpectedPaths: [String] { lock.lock(); defer { lock.unlock() }; return unknown }
    func setCatalogFailure(_ value: Bool) { lock.lock(); catalogFailure = value; lock.unlock() }
    func configureResume(count: Int, delay: TimeInterval, status: Int = 200, deliveryQueue: DispatchQueue = .global()) {
        lock.lock(); defer { lock.unlock() }
        resumeCount = count; resumeDelay = delay; resumeStatus = status; resumeDeliveryQueue = deliveryQueue
    }
    let series: [String: Any]
    init(seriesOverview: String? = nil, longMovieCopy: Bool = false) {
        series = ["Id": "long-series", "Name": "合成长篇剧集", "Type": "Series", "ProductionYear": 2026,
                  "Overview": seriesOverview ?? "此剧集包含两季合成分集，用于验证返回时保留选季和浏览位置。"]
        if longMovieCopy {
            movies = movies.map { item in
                var longItem = item
                longItem["Name"] = "横版推荐长标题，用于检查十部推荐在紧凑窗口中的影片信息排版"
                longItem["Overview"] = String(repeating: "很长的合成简介用于确保标题和故事介绍在紧凑窗口中仍有清晰的阅读空间。", count: 8)
                return longItem
            }
        }
    }
    private var movies: [[String: Any]] = (0..<80).map { index in
        ["Id": "movie-\(index)", "Name": String(format: "合成电影 %03d", index), "Type": "Movie", "ProductionYear": 2026,
         "RunTimeTicks": 54_000_000_000 as Int64, "DateCreated": "2026-10-24T12:00:00Z", "Overview": "用于界面验收的合成电影。",
         "BackdropImageTags": ["synthetic-backdrop-\(index)"]]
    }
    private let seasons: [[String: Any]] = (1...2).map { number in
        ["Id": "season-\(number)", "Name": "第 \(number) 季", "Type": "Season", "IndexNumber": number,
         "SeriesId": "long-series", "ParentId": "long-series"]
    }
    private let episodes: [[String: Any]] = (1...2).flatMap { season in
        (1...60).map { number in
            ["Id": "episode-\(season)-\(number)", "Name": String(format: "合成分集 %02d-%02d", season, number), "Type": "Episode",
             "SeriesId": "long-series", "SeriesName": "合成长篇剧集", "SeasonId": "season-\(season)", "ParentId": "season-\(season)",
             "ParentIndexNumber": season, "IndexNumber": number, "RunTimeTicks": 24_000_000_000 as Int64,
             "Overview": "用于验证选季和分集返回位置的合成单集。"]
        }
    }

    func reply(to request: URLRequest) -> BrowseLayoutURLProtocol.Reply {
        let path = request.url?.path ?? ""
        let query = Dictionary((URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        let components = path.split(separator: "/")
        if components.count >= 4, components[0] == "Items", components[2] == "Images",
           let type = MediaArtworkSource.ImageType(rawValue: String(components[3])) {
            let itemID = String(components[1])
            let width = Int(query["MaxWidth"] ?? "") ?? 0
            lock.lock()
            let artwork = artworkByItem[itemID]?[type]?.data ?? artworkData
            let delay = artworkByItem[itemID]?[type]?.delay ?? 0.04
            artworkRequestCounts[itemID, default: [:]][type, default: [:]][width, default: 0] += 1
            lock.unlock()
            return .init(body: [:], status: artwork == nil ? 404 : 200, delay: delay, imageData: artwork,
                         didComplete: { [weak self] in
                guard type == .backdrop, width == 1600, let self else { return }
                self.lock.lock(); self.completedHeroArtwork.insert(itemID); self.lock.unlock()
            })
        }
        if path == "/Users/fixture-user/Views" {
            return .init(body: ["Items": [["Id": "movies", "Name": "合成电影库", "CollectionType": "movies"]]])
        }
        if path == "/Users/fixture-user/Items/Resume" {
            lock.lock()
            let count = resumeCount, delay = resumeDelay, status = resumeStatus, queue = resumeDeliveryQueue
            lock.unlock()
            let rows = movies.prefix(count).map { item in
                var item = item
                item["UserData"] = ["PlaybackPositionTicks": 12_000_000_000 as Int64, "Played": false]
                return item
            }
            return .init(body: ["Items": rows, "TotalRecordCount": rows.count], status: status, delay: delay, deliveryQueue: queue)
        }
        if path == "/Users/fixture-user/Items" {
            lock.lock(); let failed = catalogFailure; lock.unlock()
            return failed ? .init(body: [:], status: 500) : page(movies, query: query)
        }
        if path == "/Shows/long-series/Seasons" { return page(seasons, query: query) }
        if path == "/Shows/long-series/Episodes" { return page(episodes, query: query) }
        if path == "/Users/fixture-user/Items/long-series" { return .init(body: series) }
        if path.hasPrefix("/Users/fixture-user/Items/"),
           let item = (movies + episodes).first(where: { $0["Id"] as? String == request.url?.lastPathComponent }) {
            return .init(body: item)
        }
        lock.lock(); unknown.append(path); lock.unlock()
        return .init(body: [:], status: 404)
    }

    private func page(_ rows: [[String: Any]], query: [String: String]) -> BrowseLayoutURLProtocol.Reply {
        let offset = max(0, Int(query["StartIndex"] ?? "0") ?? 0)
        let limit = max(1, Int(query["Limit"] ?? "100") ?? 100)
        return .init(body: ["Items": Array(rows.dropFirst(offset).prefix(limit)), "StartIndex": offset, "TotalRecordCount": rows.count])
    }
}
