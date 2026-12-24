import AppKit
import SwiftUI
import XCTest
import SeatCore
@testable import SeatApp

final class PlaybackEpisodeNavigationTests: XCTestCase {
    func testPlaybackSeasonLabelsUseOnlyUnambiguousSeasonMetadata() throws {
        let episode = try item(#"{"Id":"episode","Name":"归来","Type":"Episode","SeasonId":"season","IndexNumber":1,"SeriesId":"show"}"#)
        let season = try item(#"{"Id":"season","Name":"第二季","Type":"Season","IndexNumber":2,"SeriesId":"show"}"#)
        var conflict = season
        conflict.indexNumber = 5
        var unrelated = conflict
        unrelated.seriesID = "other"
        func label(_ seasons: [MediaItem]) -> String {
            let sequence = EpisodeSequence(seriesID: "show", episodes: [episode], seasons: seasons)
            return EpisodeNavigationPresentation(for: episode, in: sequence).number(episode)
        }
        XCTAssertEqual(label([unrelated, season]), "第 2 季 · 第 1 集")
        XCTAssertEqual(label([season, conflict]), "第 1 集", "Picker deduplication must not conceal a conflicting season number")
        XCTAssertEqual(label([unrelated]), "第 1 集")
    }

    func testOpeningPickerSelectsCurrentSeasonUsingResolvedMembership() throws {
        let special = try item(#"{"Id":"special","Type":"Season","Name":"Specials","IndexNumber":0,"SeriesId":"series"}"#)
        let season = try item(#"{"Id":"season-one","Type":"Season","Name":"Season 1","IndexNumber":1,"SeriesId":"series"}"#)
        let specialEpisode = try item(#"{"Id":"special-ep","Type":"Episode","Name":"Special","ParentIndexNumber":0,"IndexNumber":1,"SeriesId":"series"}"#)
        let regular = try item(#"{"Id":"regular-ep","Type":"Episode","Name":"Regular","SeasonId":"season-one","IndexNumber":1,"SeriesId":"series"}"#)
        let sequence = EpisodeSequence(seriesID: "series", episodes: [regular, specialEpisode], seasons: [season, special])
        XCTAssertEqual(EpisodeNavigationPresentation.seasonID(for: specialEpisode.id, in: sequence), special.id)
        XCTAssertEqual(EpisodeNavigationPresentation.seasonID(for: regular.id, in: sequence), season.id)
        XCTAssertEqual(EpisodeNavigationPresentation.episodes(in: sequence, selectedSeasonID: season.id).map(\.id), [regular.id])
    }

    func testUnknownSeasonAndUnknownCurrentEpisodeFallBackToCompleteList() throws {
        let first = try item(#"{"Id":"ep1","Type":"Episode","Name":"Episode 1","ParentIndexNumber":1,"IndexNumber":1,"SeriesId":"series"}"#)
        let second = try item(#"{"Id":"ep2","Type":"Episode","Name":"Episode 2","ParentIndexNumber":1,"IndexNumber":2,"SeriesId":"series"}"#)
        let sequence = EpisodeSequence(seriesID: "series", episodes: [second, first])
        XCTAssertEqual(EpisodeNavigationPresentation.seasonID(for: "not-in-sequence", in: sequence), "")
        XCTAssertEqual(EpisodeNavigationPresentation.episodes(in: sequence, selectedSeasonID: "stale-season").map(\.id), [first.id, second.id])
        XCTAssertEqual(EpisodeNavigationPresentation.episodes(in: sequence, selectedSeasonID: "").map(\.id), [first.id, second.id])
    }

    func testEmptyKnownSeasonRemainsEmptyInsteadOfShowingAnotherSeason() throws {
        let empty = try item(#"{"Id":"season-empty","Type":"Season","Name":"Empty","IndexNumber":2,"SeriesId":"series"}"#)
        let episode = try item(#"{"Id":"ep1","Type":"Episode","Name":"Episode 1","ParentIndexNumber":1,"IndexNumber":1,"SeriesId":"series"}"#)
        let sequence = EpisodeSequence(seriesID: "series", episodes: [episode], seasons: [empty])
        XCTAssertTrue(EpisodeNavigationPresentation.episodes(in: sequence, selectedSeasonID: empty.id).isEmpty)
        XCTAssertEqual(EpisodeNavigationPresentation.seasonID(for: episode.id, in: sequence), "")
    }

    func testOnlyUnambiguousFullSeasonCanReplaceThePicker() throws {
        let season = try item(#"{"Id":"s1","Type":"Season","Name":"Season 1","IndexNumber":1}"#)
        let regular = try item(#"{"Id":"one","Type":"Episode","SeasonId":"s1","IndexNumber":1}"#)
        let indexed = try item(#"{"Id":"two","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2}"#)
        let special = try item(#"{"Id":"special","Type":"Episode","ParentIndexNumber":0,"IndexNumber":1}"#)
        let unknown = try item(#"{"Id":"unknown","Type":"Episode"}"#)
        let foreignID = try item(#"{"Id":"foreign","Type":"Episode","SeasonId":"s2","ParentIndexNumber":1}"#)
        let conflict = try item(#"{"Id":"conflict","Type":"Episode","SeasonId":"s1","ParentIndexNumber":2}"#)
        let mismatchedIDs = try item(#"{"Id":"mismatched","Type":"Episode","SeasonId":"s1","ParentId":"s2"}"#)
        func sequence(_ episodes: [MediaItem], seasons: [MediaItem]? = nil) -> EpisodeSequence {
            EpisodeSequence(seriesID: "show", episodes: episodes, seasons: seasons ?? [season])
        }
        let complete = sequence([regular, indexed])
        XCTAssertTrue(complete.hasSingleCompleteSeason)
        XCTAssertEqual(complete.episodes(in: season.id).map(\.id), complete.orderedEpisodes.map(\.id))
        for extra in [regular, special, unknown, foreignID, conflict, mismatchedIDs] {
            XCTAssertFalse(sequence([regular, extra]).hasSingleCompleteSeason, extra.id)
        }
        XCTAssertFalse(sequence([]).hasSingleCompleteSeason)
        XCTAssertFalse(sequence([regular], seasons: []).hasSingleCompleteSeason)
        XCTAssertFalse(sequence([regular], seasons: [season, season]).hasSingleCompleteSeason)
        var extras = season
        extras.id = "s0"
        extras.indexNumber = 0
        XCTAssertFalse(sequence([regular], seasons: [extras, season]).hasSingleCompleteSeason)
        XCTAssertTrue(sequence([special], seasons: [extras]).hasSingleCompleteSeason)
    }

    func testRecoveryTimeClampsInvalidNegativeTicksAndTruncatesSubseconds() {
        XCTAssertEqual(EpisodeNavigationPresentation.recoveryTime(ticks: -1), "00:00")
        XCTAssertEqual(EpisodeNavigationPresentation.recoveryTime(ticks: 0), "00:00")
        XCTAssertEqual(EpisodeNavigationPresentation.recoveryTime(ticks: 101_999_999), "00:10")
        XCTAssertEqual(EpisodeNavigationPresentation.recoveryTime(ticks: 36_619_999_999), "1:01:01")
        XCTAssertEqual(EpisodeNavigationPresentation.recoveryTime(ticks: .max), "256204778:48:05")
    }

    @MainActor
    func testLocalEpisodeActionsShareOneCompactToolbar() throws {
        let controller = try makeController()
        controller.configureSeriesSkip(.init(load: { .init() }, save: { _ in }))
        let host = NSHostingView(rootView: PlaybackEpisodeNavigation(
            controller: controller, interaction: PlaybackInteractionController(), showsTransport: false)
            .fixedSize(horizontal: true, vertical: false))
        let size = host.fittingSize
        XCTAssertGreaterThan(size.width, 100)
        XCTAssertGreaterThanOrEqual(size.height, 22)
        XCTAssertLessThanOrEqual(size.width, 280, "Leave room for the header margins in a 320-point window")
        XCTAssertLessThanOrEqual(size.height, 26, "Keep the episode options on one row")
    }

    @MainActor
    func testChangingSeasonHighlightsOnlyAnEpisodeInThatSeason() throws {
        let controller = try makeController()
        let sequence = try XCTUnwrap(controller.episodeSequence)
        func highlighted(_ season: String) -> String? {
            let items = EpisodeNavigationPresentation.episodes(in: sequence, selectedSeasonID: season)
            return EpisodeNavigationPresentation.highlightedID(for: controller.item.id, in: items)
        }
        XCTAssertEqual(highlighted("s1"), "s1e25")
        XCTAssertEqual(highlighted("s2"), "s2e1")
        XCTAssertEqual(highlighted(""), "s1e25")
        XCTAssertNil(EpisodeNavigationPresentation.highlightedID(for: controller.item.id, in: []))
    }

    @MainActor
    func testSingleSeasonSummaryKeepsNativeKeyboardSelection() async throws {
        let controller = try makeController()
        let sequence = try XCTUnwrap(controller.episodeSequence)
        let season = try XCTUnwrap(sequence.displaySeasons.first)
        controller.episodeSequence = EpisodeSequence(seriesID: sequence.seriesID,
            episodes: sequence.episodes(in: season.id), seasons: [season])
        var selections: [String] = []
        controller.onSelectEpisode = { id, restart in
            XCTAssertFalse(restart)
            selections.append(id)
        }
        try await withPicker(controller, accessibility: true) { window, list, interaction in
            let contents = try XCTUnwrap(window.contentView)
            XCTAssertNil(element(in: contents, endingIn: "选集季"))
            XCTAssertNotNil(element(in: contents, endingIn: "第 1 季 · 30 集"))
            XCTAssertEqual(list.numberOfRows, 30)
            XCTAssertEqual(list.selectedRow, 24)
            XCTAssertTrue(window.firstResponder === list)
            try await send(125, "\u{F701}", to: window)
            XCTAssertEqual(list.selectedRow, 25)
            XCTAssertTrue(selections.isEmpty)
            try await send(36, "\r", to: window)
            XCTAssertEqual(selections, ["s1e26"])
            XCTAssertFalse(interaction.showEpisodePicker)
        }
    }

    @MainActor
    func testKeyboardBrowsingOnlyCommitsOnReturnAndScrollsCurrentEpisodeIntoView() async throws {
        let controller = try makeController()
        var selections: [String] = []
        controller.onSelectEpisode = { id, fromBeginning in
            XCTAssertFalse(fromBeginning)
            selections.append(id)
        }
        try await withPicker(controller) { window, list, interaction in
            XCTAssertEqual(list.numberOfRows, 30)
            XCTAssertEqual(list.selectedRow, 24)
            XCTAssertTrue(list.visibleRect.intersects(list.rect(ofRow: 24)))
            XCTAssertTrue(window.firstResponder === list, "Opening the picker must allow browsing without a click")
            try await send(125, "\u{F701}", to: window)
            XCTAssertEqual(list.selectedRow, 25)
            try await send(126, "\u{F700}", to: window)
            XCTAssertEqual(list.selectedRow, 24)
            XCTAssertTrue(interaction.showEpisodePicker)
            XCTAssertTrue(selections.isEmpty)
            try await send(36, "\r", to: window)
            XCTAssertTrue(selections.isEmpty, "Confirming the playing row must not restart it")
            try await send(125, "\u{F701}", to: window)
            try await send(36, "\r", to: window)
            XCTAssertEqual(selections, ["s1e26"])
            XCTAssertFalse(interaction.showEpisodePicker)
        }
    }

    @MainActor
    func testSingleClickKeepsTheEpisodeAndStartOverActionsDistinct() async throws {
        for restart in [false, true] {
            let controller = try makeController()
            var selections: [String] = []
            controller.onSelectEpisode = { id, fromBeginning in
                XCTAssertEqual(fromBeginning, restart)
                selections.append(id)
            }
            try await withPicker(controller) { window, list, interaction in
                let row = restart ? 24 : 25
                let cell = list.frameOfCell(atColumn: 0, row: row)
                let point = NSPoint(x: restart ? cell.maxX - 22 : cell.midX, y: cell.midY)
                XCTAssertTrue(list.visibleRect.contains(point))
                let location = list.convert(point, to: nil)
                let windowNumber = window.windowNumber
                func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
                }
                let down = try mouse(.leftMouseDown)
                let up = try mouse(.leftMouseUp)
                // A native button can enter a nested tracking loop during mouseDown.
                NSApp.postEvent(up, atStart: true)
                window.sendEvent(down)
                if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true) {
                    window.sendEvent(release)
                }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(selections, [restart ? "s1e25" : "s1e26"])
                XCTAssertFalse(interaction.showEpisodePicker)
            }
        }
    }

    @MainActor
    func testCurrentEpisodeIsReadableStatusWithSeparateRestartAndCanReplayAfterFailure() async throws {
        let controller = try makeController()
        var selections: [String] = []
        controller.onSelectEpisode = { id, fromBeginning in
            XCTAssertFalse(fromBeginning)
            selections.append(id)
        }
        try await withPicker(controller, accessibility: true) { window, list, interaction in
            @MainActor func currentRole(_ title: String) throws -> NSAccessibility.Role? {
                let row = try XCTUnwrap(list.rowView(atRow: 24, makeIfNecessary: false))
                let item = try XCTUnwrap(element(in: row, endingIn: title), title)
                return (item as AnyObject).accessibilityRole?()
            }
            XCTAssertEqual(try currentRole("，当前集"), .staticText)
            XCTAssertEqual(try currentRole("，从头播放"), .button)
            try await send(125, "\u{F701}", to: window)
            XCTAssertEqual(try currentRole("，当前集"), .staticText)
            try await send(126, "\u{F700}", to: window)
            controller.errorMessage = "播放中断"
            try await settle(list)
            XCTAssertEqual(try currentRole("，重新播放当前集"), .button)
            try await send(36, "\r", to: window)
            XCTAssertEqual(selections, ["s1e25"])
            XCTAssertFalse(interaction.showEpisodePicker)
        }
    }

    @MainActor
    func testSeasonActivationHandsKeyboardFocusBackToTheEpisodeList() async throws {
        let controller = try makeController()
        var selections: [String] = []
        controller.onSelectEpisode = { id, _ in selections.append(id) }
        try await withPicker(controller, accessibility: true) { window, list, interaction in
            let contents = try XCTUnwrap(window.contentView)
            let season = try XCTUnwrap(element(in: contents, endingIn: "选集季"))
            let center = NotificationCenter.default
            let token = center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let menu = note.object as? NSMenu else { return }
                    // Select the enabled item in the real popup. A sequence of
                    // queued arrows also depends on the live pointer highlight.
                    let chooseSeason: @MainActor @Sendable () -> Void = { [weak menu] in
                        guard let menu else { return }
                        defer { menu.cancelTracking() }
                        guard let target = menu.item(withTitle: "第 2 季"), !target.isHidden, target.isEnabled else {
                            return XCTFail("The episode picker must offer the second season")
                        }
                        menu.performActionForItem(at: menu.index(of: target))
                    }
                    RunLoop.main.perform(inModes: [.eventTracking, .common]) {
                        MainActor.assumeIsolated { chooseSeason() }
                    }
                }
            }
            defer { center.removeObserver(token) }
            XCTAssertTrue((season as AnyObject).accessibilityPerformPress?() == true)
            for _ in 0..<30 where list.selectedRow != 0 || window.firstResponder !== list {
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertNotNil(element(in: season, endingIn: "第 2 季"))
            XCTAssertEqual(list.selectedRow, 0)
            XCTAssertTrue(list.visibleRect.intersects(list.rect(ofRow: 0)))
            XCTAssertTrue(window.firstResponder === list)
            XCTAssertTrue(interaction.showEpisodePicker)
            XCTAssertTrue(selections.isEmpty, "Season menu navigation must not activate an episode")
            try await send(125, "\u{F701}", to: window)
            XCTAssertEqual(list.selectedRow, 1)
            XCTAssertTrue(selections.isEmpty, "Moving to the second row must not start playback")
            try await send(36, "\r", to: window)
            XCTAssertEqual(selections, ["s2e2"])
        }
    }

    @MainActor
    private func element(in view: NSObject, endingIn title: String) -> NSObject? {
        func value(_ key: String) -> Any? {
            view.responds(to: NSSelectorFromString(key)) ? view.value(forKey: key) : nil
        }
        let strings = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { value($0) as? String }
        if strings.contains(where: { $0.hasSuffix(title) }) { return view }
        let children = value("accessibilityChildren") as? [NSObject] ?? []
        for child in children {
            if let item = element(in: child, endingIn: title) { return item }
        }
        return nil
    }

    @MainActor
    func testChangingEpisodeWhileBrowsingDismissesTheStalePicker() async throws {
        let controller = try makeController()
        controller.onSelectEpisode = { _, _ in XCTFail("An outstanding list must not switch the episode a second time") }
        try await withPicker(controller) { window, list, interaction in
            try await send(125, "\u{F701}", to: window)
            XCTAssertEqual(list.selectedRow, 25)
            _ = controller.beginEpisodeSwitch()
            defer { controller.cancelEpisodeSwitch() }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(interaction.showEpisodePicker)
        }
    }

    @MainActor
    func testEscapeClosesEpisodeListWithoutActivatingHighlightedRow() async throws {
        let controller = try makeController()
        controller.onSelectEpisode = { _, _ in XCTFail("Dismissing the picker must not play a different episode") }
        try await withPicker(controller) { window, list, interaction in
            try await send(125, "\u{F701}", to: window)
            XCTAssertEqual(list.selectedRow, 25)
            try await send(53, "\u{1b}", to: window)
            XCTAssertFalse(interaction.showEpisodePicker)
        }
    }

    @MainActor
    func testReturnInSkipDurationSavesOneValidDraftAndIgnoresInvalidInput() async throws {
        let controller = try makeController()
        var saved: [SeriesSkipSettings] = []
        controller.configureSeriesSkip(.init(load: { .init() }, save: { saved.append($0) }))
        let host = NSHostingController(rootView: PlaybackEpisodeSkipSettings(controller: controller))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        window.animationBehavior = .none
        window.orderFront(nil)
        try await settle(host.view)
        func fields(in view: NSView) -> [NSTextField] {
            if let field = view as? NSTextField, field.isEditable { return [field] }
            return view.subviews.flatMap(fields)
        }
        let editable = fields(in: host.view)
        XCTAssertEqual(editable.count, 2)
        let intro = try XCTUnwrap(editable.first)
        for value in ["1801", "12"] {
            XCTAssertTrue(window.makeFirstResponder(intro))
            let editor = try XCTUnwrap(intro.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(value, replacementRange: editor.selectedRange())
            try await settle(host.view)
            try await send(36, "\r", to: window)
            if value == "1801" { XCTAssertTrue(saved.isEmpty) }
        }
        XCTAssertEqual(saved, [.init(introSeconds: 12, outroSeconds: 0)])
        XCTAssertEqual(controller.seriesSkipSettings, saved.first)
    }

    @MainActor
    private func withPicker(_ controller: NativePlaybackController, accessibility: Bool = false,
                            perform: (NSWindow, NSTableView, PlaybackInteractionController) async throws -> Void) async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = accessibility && app.accessibilityAttributeValue(attribute) as? Bool == true
        if accessibility { app.accessibilitySetValue(true, forAttribute: attribute) }
        defer { if accessibility { app.accessibilitySetValue(previous, forAttribute: attribute) } }
        let interaction = PlaybackInteractionController()
        let host = NSHostingController(rootView: PlaybackEpisodeHeader(controller: controller, interaction: interaction)
            .frame(width: 560, height: 400))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        window.animationBehavior = .none
        window.orderFront(nil)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.animationBehavior, .none)
        try await settle(host.view)
        let oldWindows = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        interaction.showEpisodePicker = true
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(30))
            for panel in NSApp.windows where panel.isVisible && !oldWindows.contains(ObjectIdentifier(panel)) {
                guard let content = panel.contentView, let list = findList(in: content) else { continue }
                try await settle(content)
                guard panel.firstResponder === list else { continue }
                try await perform(panel, list, interaction)
                return
            }
        }
        XCTFail("Opening the episode picker must focus its native list without an extra click")
    }

    @MainActor
    private func findList(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = findList(in: child) { return table }
        }
        return nil
    }

    @MainActor
    private func settle(_ view: NSView) async throws {
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @MainActor
    private static func key(_ code: UInt16, _ characters: String, windowNumber: Int) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: (125...126).contains(code) ? [.numericPad, .function] : [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }

    @MainActor
    private func send(_ code: UInt16, _ characters: String, to window: NSWindow) async throws {
        let event = try XCTUnwrap(Self.key(code, characters, windowNumber: window.windowNumber))
        window.sendEvent(event)
        try await Task.sleep(for: .milliseconds(80))
    }

    @MainActor
    private func makeController() throws -> NativePlaybackController {
        _ = NSApplication.shared
        let seasons = try (1...2).map { season in
            try item(#"{"Id":"s\#(season)","Type":"Season","IndexNumber":\#(season),"SeriesId":"show"}"#)
        }
        let episodes = try (1...2).flatMap { season in
            try (1...30).map { index in
                try item(#"{"Id":"s\#(season)e\#(index)","Name":"片名","Type":"Episode","SeasonId":"s\#(season)","IndexNumber":\#(index),"SeriesId":"show"}"#)
            }
        }
        let connection = ServerConnection(kind: .emby, name: "Fixture", baseURL: URL(string: "https://example.test")!,
                                          serverID: "server", userID: "user", username: "test")
        let controller = NativePlaybackController(item: episodes[24], connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture")) { _, _ in true }
        controller.episodeSequence = EpisodeSequence(seriesID: "show", episodes: episodes, seasons: seasons)
        controller.preparing = false
        return controller
    }

    private func item(_ json: String) throws -> MediaItem {
        try JSONDecoder().decode(MediaItem.self, from: Data(json.utf8))
    }
}
