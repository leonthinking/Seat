import Foundation
import XCTest
@testable import SeatCore

final class PlexMetadataTests: XCTestCase {
    private func container(_ fields: [String: Any]) throws -> PlexContainer {
        try JSONDecoder().decode(PlexContainer.self, from: JSONSerialization.data(withJSONObject: ["MediaContainer": fields]))
    }

    private func item(_ fields: [String: Any]) throws -> MediaItem {
        let metadata = try container(["Metadata": [fields]]).metadata
        return try XCTUnwrap(metadata.first).mediaItem()
    }

    func testServerIdentityAndVideoSectionsKeepRawCount() throws {
        let root = try container(["machineIdentifier": "pms-fixture", "friendlyName": "影院",
                                  "Directory": [["key": "library", "title": "Library"]]])
        XCTAssertEqual(root.machineIdentifier, "pms-fixture")
        XCTAssertEqual(root.friendlyName, "影院")
        XCTAssertTrue(root.libraries.isEmpty)
        let sections = try container(["size": 3, "Directory": [
            ["key": "1", "type": "movie", "title": "电影"],
            ["key": 2, "type": "artist", "title": "音乐"],
            ["key": 3, "type": "show", "title": "电视剧"]
        ]])
        XCTAssertEqual(sections.directoryCount, 3)
        XCTAssertEqual(sections.size, 3)
        XCTAssertEqual(sections.libraries, [
            MediaLibrary(id: "1", name: "电影", collectionType: "movies"),
            MediaLibrary(id: "3", name: "电视剧", collectionType: "tvshows")
        ])
        XCTAssertNil(try container([:]).directoryCount)
        XCTAssertEqual(try container(["Directory": []]).directoryCount, 0)
        XCTAssertThrowsError(try container(["Directory": [
            ["type": "movie", "key": "1", "title": "电影"], ["type": "show", "key": 1, "title": "剧集"]
        ]]))
        XCTAssertThrowsError(try container(["Directory": [["type": "movie", "key": "../1", "title": "电影"]]]))
        XCTAssertThrowsError(try JSONDecoder().decode(PlexContainer.self, from: Data("{}".utf8)))
    }

    func testMovieDetailsMapSecondsMillisecondsAndOptionalTags() throws {
        let results = try container(["size": 1, "offset": 2, "totalSize": 5, "librarySectionID": 4, "Metadata": [[
            "librarySectionID": "4", "type": "movie", "ratingKey": "12", "title": "电影", "titleSort": "Movie",
            "summary": "内容", "contentRating": "PG", "addedAt": 1_700_000_000, "originallyAvailableAt": "2020-02-29",
            "year": 2020, "duration": 3_650_090, "viewOffset": 120_003, "rating": 8.5, "audienceRating": 9.2,
            "thumb": "/library/metadata/12/thumb/1", "art": "/library/metadata/12/art/2",
            "Genre": [["tag": " 剧情 "], ["tag": 4], NSNull(), ["tag": "音乐"]],
            "Director": [["tag": "导演甲"]], "Role": [["tag": "演员乙", "role": "主角"], ["tag": " "]]
        ]]])
        XCTAssertEqual(results.size, 1)
        XCTAssertEqual(results.offset, 2)
        XCTAssertEqual(results.totalSize, 5)
        XCTAssertEqual(results.librarySectionID, "4")
        let row = try XCTUnwrap(results.metadata.first)
        XCTAssertEqual(row.librarySectionID, "4")
        let movie = try row.mediaItem()
        XCTAssertEqual(movie.id, "12")
        XCTAssertEqual(movie.name, "电影")
        XCTAssertEqual(movie.type, "Movie")
        XCTAssertEqual(movie.sortName, "Movie")
        XCTAssertEqual(movie.overview, "内容")
        XCTAssertEqual(movie.officialRating, "PG")
        XCTAssertEqual(movie.productionYear, 2020)
        XCTAssertEqual(movie.dateCreated?.timeIntervalSince1970, 1_700_000_000)
        XCTAssertEqual(movie.premiereDate?.formatted(.iso8601.year().month().day()), "2020-02-29")
        XCTAssertEqual(movie.runTimeTicks, 36_500_900_000)
        XCTAssertEqual(movie.userData.playbackPositionTicks, 1_200_030_000)
        XCTAssertFalse(movie.userData.isFavoriteKnown)
        XCTAssertEqual(movie.communityRating, 9.2)
        XCTAssertEqual(movie.genres, ["剧情", "音乐"])
        XCTAssertEqual(movie.people.map(\.name), ["演员乙", "导演甲"])
        XCTAssertEqual(movie.people.map(\.type), ["Actor", "Director"])
        XCTAssertEqual(movie.people.first?.role, "主角")
        XCTAssertEqual(movie.artworkSources(for: .poster).map(\.tag), ["/library/metadata/12/thumb/1"])
        XCTAssertEqual(movie.landscapeArtworkSources.map(\.tag), ["/library/metadata/12/art/2"])
    }

    func testPlexCreditsWithoutPersonIdentifiersKeepNamesAndRolesSeparate() throws {
        let movie = try item(["type": "movie", "ratingKey": "21", "title": "电影",
                              "Role": [["tag": "林海", "role": "医生"], ["tag": "林海", "role": "教师"]],
                              "Director": [["tag": "林海"]]])
        XCTAssertEqual(movie.people.map(\.name), ["林海", "林海", "林海"])
        XCTAssertEqual(movie.people.map(\.role), ["医生", "教师", nil])
        XCTAssertEqual(movie.people.map(\.type), ["Actor", "Actor", "Director"])
        XCTAssertTrue(movie.people.allSatisfy { $0.personID == nil && $0.portraitSource == nil })
    }

    func testEpisodeHierarchyAndSeriesOwnedArtDriveSeasonSelection() throws {
        let season = try item(["ratingKey": 125, "type": "season", "title": "第一季", "index": 1,
                               "parentTitle": "剧集", "parentRatingKey": 100])
        let episode = try item(["ratingKey": 321, "type": "episode", "title": "序曲", "index": 2,
                                "parentRatingKey": "125", "grandparentRatingKey": 100, "parentIndex": 1,
                                "grandparentTitle": "剧集", "viewCount": 2,
                                "thumb": "/library/metadata/321/thumb/4", "art": "/library/metadata/100/art/5"])
        XCTAssertEqual(season.type, "Season")
        XCTAssertEqual(season.indexNumber, 1)
        XCTAssertEqual(season.seriesID, "100")
        XCTAssertEqual(season.parentID, "100")
        XCTAssertEqual(episode.type, "Episode")
        XCTAssertEqual(episode.seasonID, "125")
        XCTAssertEqual(episode.parentID, "125")
        XCTAssertEqual(episode.seriesID, "100")
        XCTAssertEqual(episode.seriesName, "剧集")
        XCTAssertEqual(episode.indexNumber, 2)
        XCTAssertEqual(episode.parentIndexNumber, 1)
        XCTAssertTrue(episode.userData.played)
        XCTAssertEqual(episode.landscapeArtworkSources.map(\.itemID), ["321", "100"])
        XCTAssertEqual(episode.landscapeArtworkSources.map(\.type), [.thumb, .backdrop])
        XCTAssertNil(episode.primaryImageAspectRatio)
        let sequence = EpisodeSequence(seriesID: "100", episodes: [episode], seasons: [season])
        XCTAssertEqual(sequence.episodes(in: "125"), [episode])
    }

    func testWatchedCountsAndOmittedZeroesDoNotTreatRatingsAsFavorites() throws {
        var show: [String: Any] = ["ratingKey": 50, "type": "show", "title": "系列", "viewCount": 1,
                                   "leafCount": 3, "viewedLeafCount": 1, "userRating": 10]
        XCTAssertFalse(try item(show).userData.played)
        show["viewedLeafCount"] = 3
        let complete = try item(show)
        XCTAssertEqual(complete.type, "Series")
        XCTAssertTrue(complete.userData.played)
        XCTAssertFalse(complete.userData.isFavoriteKnown)
        XCTAssertNil(complete.communityRating)
        let sparse = try item(["ratingKey": "12", "type": "movie", "title": "电影"])
        XCTAssertFalse(sparse.userData.played)
        XCTAssertTrue(sparse.userData.playedKnown)
        XCTAssertTrue(sparse.userData.playbackPositionKnown)
        XCTAssertEqual(sparse.userData.playbackPositionTicks, 0)
        XCTAssertNil(sparse.runTimeTicks)
        XCTAssertNil(sparse.dateCreated)
    }

    func testMalformedIdentifiersCannotBecomePlaybackTargetsOrEscapeScope() throws {
        let values: [Any] = ["", " 1", "+1", "../1", "7?token=secret", "1/2", "无效", "01", 1.5, -1, 0, false]
        for value in values {
            XCTAssertThrowsError(try item(["ratingKey": value, "type": "movie", "title": "电影"]))
            XCTAssertThrowsError(try item(["ratingKey": 18, "type": "episode", "title": "剧集", "parentRatingKey": value]))
            XCTAssertThrowsError(try container(["librarySectionID": value]))
        }
        XCTAssertThrowsError(try item(["ratingKey": "12", "type": "movie"]))
        XCTAssertThrowsError(try item(["ratingKey": "12", "type": "track", "title": "音乐"]))
        XCTAssertThrowsError(try item(["type": "movie", "title": "电影"]))
    }

    func testUnsafeArtworkAndOverflowedProgressDoNotMasqueradeAsValidData() throws {
        let movie = try item(["type": "movie", "ratingKey": 11, "title": "电影", "rating": 11,
                              "viewOffset": Int64.max, "duration": Int64.max, "viewCount": -1, "addedAt": Int64.max,
                              "thumb": "https://other.invalid/image", "art": "/library/metadata/11/art/1?token=secret",
                              "originallyAvailableAt": "2026-02-30"])
        XCTAssertNil(movie.runTimeTicks)
        XCTAssertNil(movie.dateCreated)
        XCTAssertNil(movie.premiereDate)
        XCTAssertNil(movie.communityRating)
        XCTAssertFalse(movie.userData.playbackPositionKnown)
        XCTAssertFalse(movie.userData.playedKnown)
        XCTAssertTrue(movie.artworkSources(for: .poster).isEmpty)
        XCTAssertTrue(movie.landscapeArtworkSources.isEmpty)
    }

    func testPlexVersionsKeepSinglePartURLsAndFallbackCodecMetadata() throws {
        let movie = try item(["ratingKey": 10, "type": "movie", "title": "电影", "Media": [
            ["id": 5, "videoCodec": "h264", "audioCodec": "aac", "width": 1920, "height": 1080,
             "container": "mp4", "audioChannels": 2,
             "Part": [["id": 1001, "key": "/library/parts/1001/1/file.mp4", "duration": 9000, "size": 6_500_000_000,
                       "file": "/Volumes/Private/电影.mp4"]]],
            ["id": 6, "Part": [["id": 600, "key": "/library/parts/600/2/file.mkv"],
                               ["id": 601, "key": "/library/parts/601/2/file.mkv"]]],
            ["id": 7, "Part": [["id": 700, "key": "/library/parts/700/2/file.mkv", "accessible": false]]],
            ["Part": [["id": "812", "key": "/library/parts/812/2/file.mkv", "container": "mkv",
                       "file": "https://files.invalid/movie?token=secret"]]]
        ]])
        XCTAssertEqual(movie.mediaSources.map(\.id), ["5", "812"])
        let mp4 = try XCTUnwrap(movie.mediaSources.first)
        XCTAssertEqual(mp4.directStreamURL, "/library/parts/1001/1/file.mp4")
        XCTAssertEqual(mp4.path, "电影.mp4")
        XCTAssertEqual(mp4.container, "mp4")
        XCTAssertEqual(mp4.runTimeTicks, 90_000_000)
        XCTAssertEqual(mp4.size, 6_500_000_000)
        XCTAssertEqual(mp4.mediaStreams?.compactMap(\.codec), ["h264", "aac"])
        XCTAssertEqual(mp4.mediaStreams?.first?.width, 1920)
        XCTAssertEqual(mp4.mediaStreams?.last?.channels, 2)
        XCTAssertNil(movie.mediaSources.last?.path)
        XCTAssertTrue(movie.mediaStreams.isEmpty)
        let cut = ["id": 1, "Part": [["id": 9, "key": "/library/parts/9/1/file.mp4"]]] as [String: Any]
        XCTAssertThrowsError(try item(["ratingKey": 10, "type": "movie", "title": "电影", "Media": [cut, cut]]))
    }

    func testAConflictingPartCannotSelectAnotherFileAndSparseTracksKeepTheirOwnDetails() throws {
        let wrongPart = ["id": 1, "Part": [["id": 8, "key": "/library/parts/88/1/file.mp4"]]] as [String: Any]
        XCTAssertThrowsError(try item(["ratingKey": 10, "type": "movie", "title": "电影", "Media": [wrongPart]]))
        let media: [String: Any] = ["id": 17, "videoCodec": "h264", "audioCodec": "aac", "audioChannels": 6,
                                    "width": 1280, "height": 720, "Part": [[
                                        "id": 8, "key": "/library/parts/8/1/file.mp4",
                                        "Stream": [["streamType": 1, "bitDepth": 8],
                                                   ["streamType": 2, "codec": "ac3", "channels": 2],
                                                   ["streamType": 2, "codec": "aac"]]
                                    ]]]
        let movie = try item(["ratingKey": 10, "type": "movie", "title": "电影", "Media": [media]])
        XCTAssertEqual(movie.mediaStreams.compactMap(\.codec), ["h264", "ac3", "aac"])
        XCTAssertEqual(movie.mediaStreams.first?.bitDepth, 8)
        XCTAssertEqual(movie.mediaStreams.first?.width, 1280)
        XCTAssertEqual(movie.mediaStreams.compactMap(\.channels), [2])
    }

    func testStreamDetailsAndSubtitleKeysStayWithTheirVersion() throws {
        let rows: [[String: Any]] = [
            ["streamType": 1, "codec": "hevc", "index": 0, "width": 3840, "height": 2160, "frameRate": 23.976,
             "bitDepth": 10, "colorSpace": "bt2020", "bitrate": 8500],
            ["streamType": 2, "codec": "ac3", "index": 1, "channels": 6, "samplingRate": 48000,
             "audioChannelLayout": "5.1", "languageCode": "zho", "default": 1],
            ["streamType": 3, "codec": "srt", "key": "/library/streams/501", "displayTitle": "简中", "forced": true],
            ["streamType": 3, "codec": "srt", "key": "/library/streams/502?token=secret"],
            ["streamType": 3, "codec": "srt", "key": "https://other.invalid/library/streams/503"],
            ["streamType": 3, "codec": "pgs", "key": "/library/streams/504"],
            ["streamType": 3, "codec": "ass", "index": 3],
            ["streamType": 4, "codec": "unknown"]
        ]
        let movie = try item(["type": "movie", "ratingKey": 9, "title": "电影", "Media": [
            ["id": 2, "videoCodec": "h264", "Part": [["id": 222, "key": "/library/parts/222/1/file.mkv",
                                                      "container": "mkv", "Stream": rows]]]
        ]])
        let streams = try XCTUnwrap(movie.mediaSources.first?.mediaStreams)
        XCTAssertEqual(streams, movie.mediaStreams)
        XCTAssertEqual(streams.compactMap(\.codec), ["hevc", "ac3", "srt", "pgs", "ass"])
        XCTAssertEqual(streams.first?.frameRate, 23.976)
        XCTAssertEqual(streams.first?.bitDepth, 10)
        XCTAssertEqual(streams.first?.bitRate, 8_500_000)
        let audio = try XCTUnwrap(streams.first { $0.type == "Audio" })
        XCTAssertEqual(audio.sampleRate, 48000)
        XCTAssertEqual(audio.language, "zho")
        XCTAssertEqual(audio.isDefault, true)
        XCTAssertEqual(streams.compactMap(\.deliveryURL), ["/library/streams/501"])
        let subtitle = try XCTUnwrap(streams.first { $0.isExternal == true && $0.isTextSubtitleStream == true })
        XCTAssertEqual(subtitle.displayTitle, "简中")
        XCTAssertEqual(subtitle.isForced, true)
        XCTAssertEqual(subtitle.index, 501)
    }
}
