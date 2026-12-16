import XCTest
import SeatCore
@testable import SeatApp

final class MediaDetailInformationTests: XCTestCase {
    func testHeadlineKeepsYearAndMovesFullDateAndSelectedVersionFactsToDetails() throws {
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"movie","Type":"Movie","PremiereDate":"2020-02-29T00:00:00Z","OfficialRating":"PG",
         "Genres":["剧情","冒险"],"RunTimeTicks":54000000000,"CommunityRating":8.8,
         "UserData":{"Played":true,"IsFavorite":true},
         "MediaSources":[{"Id":"one","Name":"  院线版 ","Size":987654,"Container":"mkv","RunTimeTicks":54000000000,
            "MediaStreams":[{"Type":"Video","Width":1920,"Height":1080,"Codec":"hevc"}]},
            {"Id":"two","Name":" ","Container":"mp4","Path":"https://never-request.invalid/content?secret=hidden"}]}
        """#.utf8))
        let headline = MediaDetailInformation.headline(item)
        XCTAssertEqual(headline.first, "2020")
        XCTAssertTrue(headline.dropFirst().first?.hasPrefix("★ ") == true)
        XCTAssertEqual(Array(headline.dropFirst(2)), ["90 分钟", "剧情 · 冒险", "PG"])
        let unconfirmed = MediaDetailInformation.details(item: item, source: nil)
        XCTAssertEqual(unconfirmed, [.init(label: "上映日期", value: "2020-02-29")])
        let one = item.mediaSources[0], two = item.mediaSources[1]
        XCTAssertEqual(MediaDetailInformation.versionTitle(one), "院线版 · 1920 × 1080")
        XCTAssertTrue(MediaDetailInformation.versionOption(one, index: 0).contains("1:30:00"))
        XCTAssertEqual(MediaDetailInformation.versionTitle(two), "MP4")
        let first = MediaDetailInformation.details(item: item, source: one)
        XCTAssertEqual(first.map(\.label), ["上映日期", "版本", "封装格式", "版本时长", "文件大小"])
        XCTAssertEqual(first.first { $0.label == "封装格式" }?.value, "MKV")
        let second = MediaDetailInformation.details(item: item, source: two)
        XCTAssertFalse(second.contains { $0.label == "文件大小" || $0.value.contains("hidden") })
        var wrong = one
        wrong.id = "unrelated"
        XCTAssertEqual(MediaDetailInformation.details(item: item, source: wrong), unconfirmed)
    }

    func testBlankAndDuplicateVersionIDsCannotSupplyAnotherCutsTechnicalFields() throws {
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"movie","Type":"Movie","MediaSources":[
            {"Id":"duplicate","Name":"第一版","MediaStreams":[{"Type":"Video","Codec":"h264"}]},
            {"Id":"safe","Name":"第三版","MediaStreams":[{"Type":"Video","DisplayTitle":"4K"}]},
            {"Id":" ","Name":"无编号"},
            {"Id":"bad cut","Name":"非法编号"},
            {"Id":"needs-open","RequiresOpening":true},
            {"Id":"duplicate","Name":"第二版","MediaStreams":[{"Type":"Video","Codec":"hevc"}]}]}
        """#.utf8))
        for source in item.mediaSources where source.id != "safe" {
            XCTAssertNil(MediaDetailInformation.versionIndex(id: source.id, sources: item.mediaSources))
            XCTAssertTrue(MediaDetailInformation.details(item: item, source: source).isEmpty)
            XCTAssertTrue(MediaDetailInformation.streams(item: item, source: source).isEmpty)
        }
        XCTAssertEqual(MediaDetailInformation.versionIndex(id: "safe", sources: item.mediaSources), 1)
        XCTAssertEqual(MediaDetailInformation.versionTitle(item.mediaSources[1]), "第三版 · 4K")
        XCTAssertTrue(MediaServerClient.validPlaybackIdentifier(String(repeating: "A", count: 253) + "0-_"))
        XCTAssertFalse(MediaServerClient.validPlaybackIdentifier(String(repeating: "A", count: 257)))
        var selection = PlaybackVersionSelection()
        selection.update(sources: item.mediaSources)
        XCTAssertTrue(selection.requiresChoice, "Never silently substitute the only valid version in a mixed list")
        selection.select("safe")
        selection.update(sources: item.mediaSources)
        XCTAssertFalse(selection.requiresChoice)
        var unavailable = item.mediaSources[1]
        unavailable.requiresOpening = true
        selection.update(sources: [unavailable])
        XCTAssertTrue(selection.requiresChoice)
        selection.update(sources: [item.mediaSources[1]])
        XCTAssertTrue(selection.requiresChoice, "Restoring a previously invalidated version still requires confirmation")
        selection.select("safe")
        selection.update(sources: [item.mediaSources[1]])
        XCTAssertEqual(selection.id, "safe")
    }

    func testRealCreditsAndStreamPropertiesFollowChosenVersion() throws {
        let json = #"""
        {"Id":"movie","Type":"Movie","PremiereDate":"2020-02-29T00:00:00Z","OfficialRating":"PG",
        "People":[{"Id":"actorA","PrimaryImageTag":"portrait-v2","Name":"Alpha","Type":"Actor","Role":"Lead"},{"Id":"../other","PrimaryImageTag":"x","Name":"Beta","Type":"Director"},null,{"Name":17}],
        "MediaStreams":[{"Type":"Audio","Codec":"old"}],
        "MediaSources":[{"Id":"cut-a","Size":987654,"MediaStreams":[{"Type":"Video","Codec":"h264","Width":1920,"Height":1080,"RealFrameRate":23.976,"AspectRatio":"16:9","BitDepth":10},{"Type":"Audio","Codec":"aac","Channels":2,"SampleRate":48000},{"Type":"Subtitle","Codec":"srt","IsDefault":true}]},{"Id":"cut-b","Size":"unavailable"}]}
        """#
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(json.utf8))
        XCTAssertNotNil(item.premiereDate)
        XCTAssertEqual(item.officialRating, "PG")
        XCTAssertEqual(item.people.compactMap(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(item.people[0].portraitSource, MediaArtworkSource(itemID: "actorA", type: .primary, tag: "portrait-v2"))
        XCTAssertNil(item.people[1].portraitSource)
        XCTAssertEqual(item.people.compactMap(MediaDetailInformation.creditRole), ["Lead", "导演"])
        XCTAssertTrue(MediaDetailInformation.streams(item: item, source: nil).isEmpty)
        XCTAssertNil(item.mediaSources[1].size)
        XCTAssertTrue(MediaDetailInformation.streams(item: item, source: item.mediaSources[1]).isEmpty)
        var anotherSource = item.mediaSources[0]
        anotherSource.id = "a-cut-from-another-title"
        XCTAssertTrue(MediaDetailInformation.streams(item: item, source: anotherSource).isEmpty)
        XCTAssertEqual(item.mediaSources[0].size, 987654)
        let tracks = MediaDetailInformation.streams(item: item, source: item.mediaSources[0])
        XCTAssertEqual(tracks.compactMap(MediaDetailInformation.kind), ["视频", "音频", "字幕"])
        XCTAssertEqual(MediaDetailInformation.fields(tracks[0]).first { $0.label == "分辨率" }?.value, "1920 × 1080")
        XCTAssertEqual(MediaDetailInformation.fields(tracks[1]).first { $0.label == "采样率" }?.value, "48000 Hz")
        XCTAssertEqual(MediaDetailInformation.fields(tracks[2]).first { $0.label == "默认" }?.value, "是")
        var subtitle = tracks[2]
        subtitle.index = 4
        subtitle.isExternal = true
        subtitle.isForced = true
        subtitle.deliveryURL = "https://never-request.invalid/sub?secret=hidden"
        let subtitleFields = MediaDetailInformation.fields(subtitle)
        XCTAssertTrue(subtitleFields.contains(.init(label: "轨道编号", value: "4")))
        XCTAssertTrue(subtitleFields.contains(.init(label: "来源", value: "外挂")))
        XCTAssertTrue(subtitleFields.contains(.init(label: "强制字幕", value: "是")))
        XCTAssertFalse(subtitleFields.contains { $0.value.contains("hidden") })
    }
}
