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

    private func cardStatus(_ item: MediaItem, kind: ServerKind, compatible: Bool = false) -> BrowsePresentation.ContinueStatus {
        let connection = ServerConnection(kind: kind, name: "Fixture", baseURL: URL(string: "https://media.example")!,
                                          serverID: "server", userID: "user", username: "viewer", compatibilityMode: compatible)
        return BrowsePresentation.continueStatus(item, compatibilityMode: connection.compatibilityMode)
    }

    func testShelfPageAccountsForPartialCardsAtBothEdgesAndElasticScrolling() {
        func page(_ offset: CGFloat, width: CGFloat = 330, count: Int = 10) -> ShelfPage {
            ShelfPage(offset: offset, width: width, count: count, cardWidth: 100, spacing: 10)
        }
        XCTAssertNil(page(-50).previous)
        XCTAssertEqual(page(0).next, 3)
        XCTAssertEqual(page(330).previous, 0)
        XCTAssertEqual(page(330).next, 6)
        XCTAssertEqual(page(66, width: 118).next, 1, "Do not skip the next partially visible card")
        XCTAssertEqual(page(760).previous, 4)
        XCTAssertNil(page(760).next)
        XCTAssertNil(page(800).next)
        XCTAssertNil(page(0, width: 320, count: 3).next)
        XCTAssertNil(page(.nan).previous)
        XCTAssertNil(page(0, width: 0).next)
    }

    func testPosterAndListKeyboardColumnsAndMissingYearFallbacks() throws {
        XCTAssertEqual(MediaDisplayMode.posters.columnCount(width: 520, minimum: 150), 3)
        XCTAssertEqual(MediaDisplayMode.list.columnCount(width: 520, minimum: 150), 1)
        XCTAssertEqual(MediaDisplayMode.posters.columnCount(width: 0, minimum: 150), 1)
        XCTAssertEqual(BrowsePresentation.posterSubtitle(try item()), "电影")
        XCTAssertEqual(BrowsePresentation.posterSubtitle(try item(type: "Series")), "剧集")
        XCTAssertTrue(BrowsePresentation.posterSubtitle(try item(type: "Episode")).contains("第 4 集"))
    }

    func testEpisodeCardDistinguishesSeriesWithoutRepeatingTheEpisodeNumber() throws {
        func make(_ title: String, series: String? = "林间来信") throws -> MediaItem {
            var row: [String: Any] = ["Id": "episode", "Type": "Episode",
                "ParentIndexNumber": 2, "IndexNumber": 4, "Name": title, "CommunityRating": 8.1,
                "UserData": ["Played": true, "IsFavorite": true]]
            row["SeriesName"] = series
            return try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let item = try make("钟声")
        XCTAssertEqual(BrowsePresentation.posterTitle(item), "林间来信")
        XCTAssertEqual(BrowsePresentation.detailName(item), "林间来信 · 第 2 季 · 第 4 集 · 钟声")
        XCTAssertEqual(BrowsePresentation.detailName(try make("第4集")), "林间来信 · 第 2 季 · 第 4 集")
        let seasonal = try make("第4集", series: "林间来信 第 2 季")
        XCTAssertEqual(BrowsePresentation.detailName(seasonal), "林间来信 第 2 季 · 第 4 集")
        XCTAssertEqual(BrowsePresentation.detailName(try make("钟声", series: "林间来信 第2季")), "林间来信 第2季 · 第 4 集 · 钟声")
        XCTAssertEqual(BrowsePresentation.detailName(try make("钟声", series: "林间来信 第12季")), "林间来信 第12季 · 第 2 季 · 第 4 集 · 钟声")
        let numbered = try make("第4集", series: nil)
        XCTAssertEqual(BrowsePresentation.posterTitle(numbered), "第 2 季 · 第 4 集")
        XCTAssertEqual(BrowsePresentation.posterSubtitle(numbered), "")
        XCTAssertEqual(BrowsePresentation.detailName(numbered), "第 2 季 · 第 4 集")
        XCTAssertFalse(BrowsePresentation.continueStatus(numbered).subtitle.contains("第 4 集"))
        XCTAssertEqual(BrowsePresentation.detailName(try make(" 钟声 ", series: "  ")), "钟声 · 第 2 季 · 第 4 集")
        XCTAssertTrue(BrowsePresentation.accessibilityStatus(item).contains("已收藏，已看"))
        XCTAssertTrue(BrowsePresentation.accessibilityStatus(item).contains("评分"))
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
            XCTAssertEqual(status.subtitle, "自动定位续播集")
            XCTAssertNil(status.progressClock)
            XCTAssertEqual(status.progress, 0)
        }
        XCTAssertEqual(cardStatus(try item(ticks: 600_000_000), kind: .emby).subtitle, "剩余 29:00")
    }

    func testUGREENResumeShowsSavedPositionWhenCatalogDurationDrifts() throws {
        for duration: Int64 in [9_970_000_000, 10_000_000_000, 0] {
            let movie = try item(ticks: 3_700_000_000, duration: duration)
            let status = cardStatus(movie, kind: .ugreen)
            XCTAssertEqual(status.subtitle, "已观看 06:10")
            XCTAssertNil(status.progressClock)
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

    func testCompatibilityResumeKeepsSeasonAndVersionClockConsistent() throws {
        var episode = try item(type: "Episode", ticks: 3_700_000_000, duration: 9_970_000_000,
                               sources: [["Id": "v1", "RunTimeTicks": 10_000_000_000]])
        episode.seriesName = "林间来信 第2季"
        for status in [cardStatus(episode, kind: .ugreen), cardStatus(episode, kind: .emby, compatible: true)] {
            XCTAssertEqual(status.subtitle, "第 4 集 · 剩余 10:30")
            XCTAssertEqual(status.progressClock, "06:10 / 16:40")
            XCTAssertEqual(status.progress, 0.37, accuracy: 0.000001)
        }
        let standard = cardStatus(episode, kind: .plex)
        XCTAssertEqual(standard.subtitle, "第 4 集 · 剩余 10:27")
        XCTAssertEqual(standard.progressClock, "06:10 / 16:37")
        episode.mediaSources = []
        let approximate = cardStatus(episode, kind: .ugreen)
        XCTAssertEqual(approximate.subtitle, "第 4 集 · 已观看 06:10")
        XCTAssertNil(approximate.progressClock)
        XCTAssertEqual(approximate.progress, 370.0 / 997, accuracy: 0.000001)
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
            XCTAssertNil(status.progressClock)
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

    func testEpisodeContinuationUsesAnExplicitEpisodeAndItsActualClock() throws {
        var episode = try item(type: "Episode", ticks: 600_000_000)
        episode.seriesName = "林间来信 第 2 季"
        XCTAssertEqual(BrowsePresentation.continueStatus(episode).subtitle, "第 4 集 · 剩余 29:00")
        XCTAssertEqual(BrowsePresentation.continueStatus(episode).progressClock, "01:00 / 30:00")
        episode.seriesName = "林间来信"
        XCTAssertEqual(BrowsePresentation.continueStatus(episode).subtitle, "第 2 季 · 第 4 集 · 剩余 29:00")
        episode.runTimeTicks = nil
        XCTAssertEqual(BrowsePresentation.continueStatus(episode).subtitle, "第 2 季 · 第 4 集 · 看到 01:00")
        XCTAssertNil(BrowsePresentation.continueStatus(episode).progressClock)
    }

    func testProgressClockUsesOnlyAnUnfinishedPlayableTimeline() throws {
        XCTAssertEqual(BrowsePresentation.continueStatus(try item(ticks: 600_000_000)).progressClock, "01:00 / 30:00")
        XCTAssertEqual(BrowsePresentation.continueStatus(try item(type: "Episode", ticks: 150_000_000)).progressClock, "00:15 / 30:00")
        XCTAssertNil(BrowsePresentation.continueStatus(try item(type: "Series", ticks: 600_000_000)).progressClock)
        XCTAssertNil(BrowsePresentation.continueStatus(try item(played: true, ticks: 600_000_000)).progressClock)
        XCTAssertNil(BrowsePresentation.continueStatus(try item(ticks: 0)).progressClock)
        XCTAssertNil(BrowsePresentation.continueStatus(try item(ticks: 18_000_000_000)).progressClock)
        XCTAssertNil(BrowsePresentation.continueStatus(try item(ticks: 19_000_000_000)).progressClock)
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
