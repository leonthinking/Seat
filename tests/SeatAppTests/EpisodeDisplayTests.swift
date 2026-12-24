import XCTest
@testable import SeatCore
@testable import SeatApp

final class EpisodeDisplayTests: XCTestCase {
    private func item(_ fields: [String: Any]) throws -> MediaItem {
        try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: ["Id": "sample", "Type": "Episode"].merging(fields) { _, new in new }))
    }
    func testPlexRewatchKeepsTheProgressActionAndTimeWithoutLosingWatchedState() throws {
        var episode = try item(["SeriesId": "33", "ParentIndexNumber": 1, "IndexNumber": 3, "RunTimeTicks": 1_800_000_000])
        episode.userData = MediaUserData(playbackPositionTicks: 700_000_000, played: true)
        XCTAssertEqual(EpisodeDisplay.playAction(episode), "重看本集")
        XCTAssertEqual(EpisodeDisplay.locateAction(episode), "定位播放集")
        XCTAssertNil(BrowsePresentation.continueStatus(episode).progressClock)
        episode.userData.permitsRewatchProgress = true
        XCTAssertTrue(episode.userData.played)
        XCTAssertEqual(EpisodeDisplay.playAction(episode), "续播本集")
        XCTAssertEqual(EpisodeDisplay.locateAction(episode), "定位续播集")
        let status = BrowsePresentation.continueStatus(episode)
        XCTAssertEqual(status.progressClock, "01:10 / 03:00")
        XCTAssertEqual(status.progress, 70.0 / 180, accuracy: 0.000001)
        XCTAssertTrue(BrowsePresentation.playbackTitle(episode).contains("继续"))
        XCTAssertTrue(EpisodeDisplay.status(episode)?.contains("01:10") == true)
        let sequence = EpisodeSequence(seriesID: "33", episodes: [episode], seasons: [])
        XCTAssertEqual(BrowseResumeSelection.target(in: sequence, rawEpisodes: [episode])?.id, episode.id)
    }

    func testEmptyCompatibilitySeasonNameUsesMetadataAndSpecialsStayExplicit() throws {
        XCTAssertEqual(EpisodeDisplay.season(try item(["Name": "", "IndexNumber": 2])), "第 2 季")
        XCTAssertEqual(EpisodeDisplay.season(try item(["Name": "", "IndexNumber": 0])), "特别篇")
        XCTAssertEqual(EpisodeDisplay.season(try item(["Name": "  "])), "未编号季")
    }
    func testAllEpisodesAndEpisodeContextOnlyDropMatchingSeasonSuffixes() throws {
        let season = try item(["Type": "Season", "Id": "s", "IndexNumber": 1])
        let special = try item(["Type": "Season", "Id": "special", "IndexNumber": 0])
        let episode = try item(["ParentIndexNumber": 1, "IndexNumber": 3, "IndexNumberEnd": 4])
        func title(_ name: String, id: String = "s") -> String {
            EpisodeDisplay.allEpisodesTitle(series: name, seasons: [season, special], selectedSeasonID: id, hasSeasonPicker: true)
        }
        XCTAssertEqual(title("林间来信 第 1 季"), "林间来信 第 1 季 · 全部分集")
        XCTAssertEqual(title("林间来信 第1季"), "林间来信 第1季 · 全部分集")
        XCTAssertEqual(title("林间来信 第11季"), "林间来信 第11季 · 第 1 季 · 全部分集")
        XCTAssertEqual(title("第1季的故事"), "第1季的故事 · 第 1 季 · 全部分集")
        XCTAssertEqual(title("林间来信", id: "special"), "林间来信 · 特别篇 · 全部分集")
        XCTAssertEqual(title("林间来信", id: ""), "林间来信 · 全部季 · 全部分集")
        XCTAssertEqual(EpisodeDisplay.allEpisodesTitle(series: "林间来信", seasons: [], selectedSeasonID: "", hasSeasonPicker: false),
                       "林间来信 · 全部分集")
        XCTAssertEqual(EpisodeDisplay.allEpisodesTitle(series: "林间来信 第1季", seasons: [season], selectedSeasonID: "", hasSeasonPicker: false),
                       "林间来信 第1季 · 全部分集")
        XCTAssertEqual(EpisodeDisplay.allEpisodesTitle(series: "林间来信", seasons: [season], selectedSeasonID: "", hasSeasonPicker: false),
                       "林间来信 · 第 1 季 · 全部分集")
        XCTAssertEqual(EpisodeDisplay.allEpisodesTitle(series: "林间来信", seasons: [season], selectedSeasonID: "", hasSeasonPicker: true),
                       "林间来信 · 全部季 · 全部分集")
        XCTAssertEqual(EpisodeDisplay.number(episode, following: "林间来信 第1季"), "第 3–4 集")
        XCTAssertEqual(EpisodeDisplay.number(episode, following: "林间来信 第11季"), "第 1 季 · 第 3–4 集")

        func titleWithoutIndex(_ series: String, seasonName: String) throws -> String {
            let unnumbered = try item(["Type": "Season", "Id": "s", "Name": seasonName])
            let child = try item(["SeasonId": "s", "IndexNumber": 3])
            XCTAssertNil(EpisodeDisplay.seasonNumber(child, seasons: [unnumbered]))
            return EpisodeDisplay.allEpisodesTitle(series: series, seasons: [unnumbered], selectedSeasonID: "s", hasSeasonPicker: true)
        }
        XCTAssertEqual(try titleWithoutIndex("林间来信 第 1 季", seasonName: "第1季"), "林间来信 第 1 季 · 全部分集")
        XCTAssertEqual(try titleWithoutIndex("林间来信 特别篇", seasonName: "特别篇"), "林间来信 特别篇 · 全部分集")
        XCTAssertEqual(try titleWithoutIndex("林间来信 第11季", seasonName: "第1季"), "林间来信 第11季 · 第1季 · 全部分集")
        XCTAssertEqual(try titleWithoutIndex("林间来信 春季", seasonName: "春季"), "林间来信 春季 · 春季 · 全部分集")
        XCTAssertEqual(try titleWithoutIndex("林间来信 第1季彩蛋", seasonName: "第1季彩蛋"), "林间来信 第1季彩蛋 · 第1季彩蛋 · 全部分集")
    }

    func testUnknownEpisodeNumbersAreNotInferredFromTitle() throws {
        XCTAssertEqual(EpisodeDisplay.number(try item(["Name": "第99集"])), "未编号单集")
        XCTAssertEqual(EpisodeDisplay.number(try item(["ParentIndexNumber": 0, "IndexNumber": 3])), "特别篇 · 第 3 集")
    }

    func testOnlyTitlesThatRepeatTheWholeEpisodeNumberAreOmitted() throws {
        let number = "第 1 季 · 第 1 集"
        var episode = try item(["ParentIndexNumber": 1, "IndexNumber": 1])
        for duplicate in ["第1集", " 第 1 集 ", "第1季 · 第1集", "  "] {
            episode.name = duplicate
            XCTAssertNil(EpisodeDisplay.distinctTitle(episode, number: number))
        }
        for name in ["第 1 集的故事", "第 2 集", "第 1 集 · 归途", "序章"] {
            episode.name = name
            XCTAssertEqual(EpisodeDisplay.distinctTitle(episode, number: number), name)
        }
        episode.indexNumber = nil
        episode.name = "第1集"
        XCTAssertEqual(EpisodeDisplay.distinctTitle(episode, number: EpisodeDisplay.number(episode)), "第1集")
    }

    func testBatchLabelsUseRealSeasonAndMergedEpisodeBoundsAcrossGapsAndSpecials() throws {
        let season = try item(["Type": "Season", "Id": "s2", "IndexNumber": 2])
        let special = try item(["ParentIndexNumber": 0, "IndexNumber": 8])
        let first = try item(["SeasonId": "s2", "IndexNumber": 13])
        let last = try item(["ParentIndexNumber": 2, "IndexNumber": 18, "IndexNumberEnd": 20])
        XCTAssertEqual(EpisodeDisplay.number(first, seasons: [season]), "第 2 季 · 第 13 集")
        XCTAssertEqual(EpisodeDisplay.number(last), "第 2 季 · 第 18–20 集")
        XCTAssertEqual(EpisodeDisplay.batchTitle([first, last], index: 1, seasons: [season]), "第 2 季 · 第 13–20 集")
        XCTAssertEqual(EpisodeDisplay.batchTitle([special], index: 0, seasons: []), "特别篇 · 第 8 集")
        XCTAssertEqual(EpisodeDisplay.batchTitle([special, first, last], index: 0, seasons: [season]),
                       "特别篇 · 第 8 集 至 第 2 季 · 第 20 集")
    }

    func testAmbiguousOrMissingEpisodeCoordinatesUseGroupNumberInstead() throws {
        let season = try item(["Type": "Season", "Id": "s2", "IndexNumber": 2])
        let first = try item(["ParentIndexNumber": 2, "IndexNumber": 13, "IndexNumberEnd": 15])
        for invalid in try [
            item(["ParentIndexNumber": 2, "Name": "第 17 集"]),
            item(["ParentIndexNumber": 2, "IndexNumber": 15]),
            item(["ParentIndexNumber": 2, "IndexNumber": 17, "IndexNumberEnd": 16]),
            item(["SeasonId": "s2", "ParentIndexNumber": 3, "IndexNumber": 17]),
            item(["SeasonId": "s2", "ParentId": "s1", "IndexNumber": 17]),
            item(["IndexNumber": 17])
        ] {
            XCTAssertEqual(EpisodeDisplay.batchTitle([first, invalid], index: 1, seasons: [season]), "第 2 组")
        }
    }

    func testPreviewUsesEpisodeProgressAndDoesNotInventUnknownWatchState() throws {
        var episode = try item(["RunTimeTicks": 1_800_000_000])
        XCTAssertEqual(EpisodeDisplay.status(episode), "时长 03:00")
        XCTAssertEqual(EpisodeDisplay.playAction(episode), "播放本集")
        episode.userData = MediaUserData(playbackPositionTicks: 600_000_000)
        XCTAssertEqual(EpisodeDisplay.playAction(episode), "续播本集")
        XCTAssertEqual(EpisodeDisplay.status(episode), "看到 01:00 / 03:00")
        episode.userData.played = true
        XCTAssertEqual(EpisodeDisplay.playAction(episode), "重看本集")
        XCTAssertEqual(EpisodeDisplay.status(episode), "已看 · 03:00")
    }

    func testCardCaptionKeepsWatchStatusForNamedEpisodes() {
        XCTAssertEqual(EpisodeDisplay.cardCaption(number: "第 1 集", hasDistinctTitle: true, status: "已看"),
                       "第 1 集 · 已看")
        XCTAssertEqual(EpisodeDisplay.cardCaption(number: "第 1 集", hasDistinctTitle: false, status: "未看"), "未看")
        XCTAssertEqual(EpisodeDisplay.cardCaption(number: "第 1 集", hasDistinctTitle: true, status: nil), "第 1 集")
        XCTAssertNil(EpisodeDisplay.cardCaption(number: "第 1 集", hasDistinctTitle: false, status: nil))
    }

    func testLocateActionOnlyPromisesResumeForUnfinishedProgress() throws {
        var episode = try item([:])
        XCTAssertEqual(EpisodeDisplay.locateAction(episode), "定位播放集")
        episode.userData = MediaUserData(playbackPositionTicks: 600_000_000)
        XCTAssertEqual(EpisodeDisplay.locateAction(episode), "定位续播集")
        episode.userData.played = true
        XCTAssertEqual(EpisodeDisplay.locateAction(episode), "定位播放集")
    }

    func testInvalidProgressCannotOverflowTheEpisodeBar() throws {
        XCTAssertEqual(EpisodeDisplay.progress(try item(["UserData": ["PlaybackPositionTicks": 30_000_000]])), 0)
        XCTAssertEqual(EpisodeDisplay.progress(try item(["RunTimeTicks": 10_000_000, "UserData": ["PlaybackPositionTicks": 30_000_000]])), 1)
        XCTAssertEqual(EpisodeDisplay.progress(try item(["RunTimeTicks": 10_000_000, "UserData": ["PlaybackPositionTicks": -1]])), 0)
    }
}
