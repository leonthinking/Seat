import XCTest
import SeatCore
@testable import SeatApp

final class BrowsePresentationTests: XCTestCase {
    private func item(type: String = "Movie", played: Bool = false, ticks: Int64 = 0,
                      duration: Int64 = 18_000_000_000, sources: [[String: Any]] = []) throws -> MediaItem {
        let json: [String: Any] = ["Id": "item", "Name": "Fixture", "Type": type,
            "ParentIndexNumber": 2, "IndexNumber": 4, "RunTimeTicks": duration, "MediaSources": sources,
            "UserData": ["Played": played, "PlaybackPositionTicks": ticks]]
        return try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func cardStatus(_ item: MediaItem, kind: ServerKind, compatible: Bool = false) -> (subtitle: String, progress: Double) {
        let connection = ServerConnection(kind: kind, name: "Fixture", baseURL: URL(string: "https://media.example")!,
                                          serverID: "server", userID: "user", username: "viewer", compatibilityMode: compatible)
        return BrowsePresentation.continueStatus(item, compatibilityMode: connection.compatibilityMode)
    }

    func testWatchedItemWithResidualProgressIsOfferedAsRewatch() throws {
        let media = try item(played: true, ticks: 600_000_000)
        XCTAssertEqual(BrowsePresentation.playbackTitle(media), "重新观看")
        XCTAssertFalse(BrowsePresentation.playbackTitle(media).contains("继续"))
    }

    func testEpisodePrimaryActionIdentifiesTheActualEpisodeAndPosition() throws {
        let media = try item(type: "Episode", ticks: 600_000_000)
        let title = BrowsePresentation.playbackTitle(media)
        XCTAssertTrue(title.contains("第 2 季")); XCTAssertTrue(title.contains("第 4 集"))
        XCTAssertTrue(title.contains("01:00")); XCTAssertTrue(title.contains("继续"))
    }

    func testSeriesSummaryDoesNotPresentParentTicksAsAnEpisodeClock() throws {
        let series = try item(type: "Series", ticks: 600_000_000)
        for kind in ServerKind.allCases {
            let status = cardStatus(series, kind: kind)
            XCTAssertEqual(status.subtitle, "确认分集后继续观看")
            XCTAssertEqual(status.progress, 0)
        }
        XCTAssertEqual(cardStatus(try item(ticks: 600_000_000), kind: .emby).subtitle, "剩余 29:00")
    }

    func testUGREENResumeShowsSavedPositionWhenCatalogDurationDrifts() throws {
        for duration: Int64 in [9_970_000_000, 10_000_000_000, 0] {
            let movie = try item(ticks: 3_700_000_000, duration: duration)
            let status = cardStatus(movie, kind: .ugreen)
            XCTAssertEqual(status.subtitle, "已观看 06:10")
            XCTAssertEqual(cardStatus(movie, kind: .emby, compatible: true).subtitle, status.subtitle)
            XCTAssertEqual(BrowsePresentation.playbackTitle(movie), "继续播放 · 06:10")
            XCTAssertEqual(status.progress, EpisodeDisplay.progress(movie))
        }
    }

    func testUGREENResumeUsesSingleVersionForClockAndProgress() throws {
        let source: [String: Any] = ["Id": "v1", "RunTimeTicks": 10_000_000_000]
        let movie = try item(ticks: 3_700_000_000, duration: 9_970_000_000, sources: [source])
        let status = cardStatus(movie, kind: .ugreen)
        XCTAssertEqual(status.subtitle, "剩余 10:30")
        XCTAssertEqual(status.progress, 0.37, accuracy: 0.000001)
        for kind in ServerKind.allCases where kind != .ugreen {
            let other = cardStatus(movie, kind: kind)
            XCTAssertEqual(other.subtitle, "剩余 10:27")
            XCTAssertEqual(other.progress, 370.0 / 997, accuracy: 0.000001)
        }
    }

    func testUGREENResumeNeverGuessesWhichCutOrUsesInvalidRuntime() throws {
        let source: [String: Any] = ["Id": "v1", "RunTimeTicks": 10_000_000_000]
        let alternatives: [[[String: Any]]] = [
            [source, ["Id": "v2", "RunTimeTicks": 12_000_000_000]],
            [["Id": "v1"]], [["Id": "v1", "RunTimeTicks": 0]],
            [["Id": "v1", "RunTimeTicks": 10_000_000_000, "RequiresOpening": true]],
            [["Id": "v1", "RunTimeTicks": 10_000_000_000, "SupportsDirectPlay": false]],
            [["Id": "v1", "RunTimeTicks": 3_700_000_000]]
        ]
        for sources in alternatives {
            let episode = try item(type: "Episode", ticks: 3_700_000_000, sources: sources)
            let status = cardStatus(episode, kind: .ugreen)
            XCTAssertEqual(status.subtitle, "第 2 季 · 第 4 集 · 已观看 06:10")
            XCTAssertTrue((0...1).contains(status.progress))
        }
    }

    func testResumeClockKeepsFractionalProgressAndSubtractsTicksBeforeFormatting() throws {
        let movie = try item(ticks: 3_769_600_000, duration: 9_970_000_000)
        let reported = cardStatus(movie, kind: .ugreen)
        XCTAssertEqual(reported.subtitle, "已观看 06:16")
        XCTAssertEqual(reported.progress, 376.96 / 997, accuracy: 0.000001)
        // In floating point, 1024.1 - 1023.1 is just under one second.
        let lastSecond = try item(ticks: 10_231_000_000, duration: 10_241_000_000,
                                  sources: [["Id": "v1", "RunTimeTicks": 10_241_000_000]])
        for kind in [ServerKind.ugreen, .emby, .jellyfin] {
            XCTAssertEqual(cardStatus(lastSecond, kind: kind).subtitle, "剩余 00:01")
        }
    }

    func testCollapsedFiltersDiscloseEveryActiveConstraintAndSort() {
        let summary = BrowsePresentation.filterSummary(query: " space ", year: 2024, genre: "剧情",
            watched: .unwatched, favoritesOnly: true, sort: .yearDescending)
        for value in ["搜索：space", "2024", "剧情", "未看", "只看收藏", "年份从新到旧"] {
            XCTAssertTrue(summary.contains(value), "A collapsed panel must not hide \(value)")
        }
    }

    func testSingleVersionSummaryDoesNotCountAsExplicitMultiVersionChoice() {
        var selection = PlaybackVersionSelection()
        selection.update(sourceIDs: ["A"])
        XCTAssertEqual(selection.id, "A")
        selection.update(sourceIDs: ["A", "B"])
        XCTAssertEqual(selection.id, "")
        XCTAssertTrue(selection.requiresChoice)
        selection.select("B")
        selection.update(sourceIDs: ["A", "B"])
        XCTAssertEqual(selection.id, "B")
        XCTAssertFalse(selection.requiresChoice)
    }

    func testVanishedExplicitVersionCannotSilentlySwitchToRemainingCut() {
        var selection = PlaybackVersionSelection()
        selection.select("B")
        selection.update(sourceIDs: ["A"])
        selection.update(sourceIDs: ["A"])
        XCTAssertEqual(selection.id, "")
        XCTAssertTrue(selection.requiresChoice)
        selection.select("A")
        selection.update(sourceIDs: ["A"])
        XCTAssertFalse(selection.requiresChoice)
    }
}
