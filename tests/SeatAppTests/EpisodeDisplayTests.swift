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
        episode.userData.permitsRewatchProgress = true
        XCTAssertTrue(episode.userData.played)
        XCTAssertEqual(EpisodeDisplay.playAction(episode), "续播本集")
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
        XCTAssertEqual(EpisodeDisplay.status(episode), "已看 01:00 / 03:00")
        episode.userData.played = true
        XCTAssertEqual(EpisodeDisplay.playAction(episode), "重看本集")
        XCTAssertEqual(EpisodeDisplay.status(episode), "已看 · 03:00")
    }

    func testInvalidProgressCannotOverflowTheEpisodeBar() throws {
        XCTAssertEqual(EpisodeDisplay.progress(try item(["UserData": ["PlaybackPositionTicks": 30_000_000]])), 0)
        XCTAssertEqual(EpisodeDisplay.progress(try item(["RunTimeTicks": 10_000_000, "UserData": ["PlaybackPositionTicks": 30_000_000]])), 1)
        XCTAssertEqual(EpisodeDisplay.progress(try item(["RunTimeTicks": 10_000_000, "UserData": ["PlaybackPositionTicks": -1]])), 0)
    }
}
