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
        XCTAssertEqual(MediaDetailInformation.versionTitle(one), "院线版 · MKV · 1920 × 1080")
        XCTAssertTrue(MediaDetailInformation.VersionChoice.all(item.mediaSources)[0].caption.contains("1:30:00"))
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

    func testVersionTitleDistinguishesMatchingNamesWithoutDuplicatingFileExtension() throws {
        let film = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"film","Type":"Movie","MediaSources":[
          {"Id":"mkv","Name":"影院版","Container":"mkv"},
          {"Id":"mp4","Name":"影院版","Container":"mp4"},
          {"Id":"file","Name":"影院版.Mp4","Container":" mp4 "},
          {"Id":"tagged","Name":"影院版 [mKv] 1920X1080","Container":"mkv",
           "MediaStreams":[{"Type":"Video","Width":1920,"Height":1080}]},
          {"Id":"different","Name":"影院版 1920×1080","Container":"mkv",
           "MediaStreams":[{"Type":"Video","Width":3840,"Height":2160}]}]}
        """#.utf8))
        XCTAssertEqual(film.mediaSources.map(MediaDetailInformation.versionTitle),
                       ["影院版 · MKV", "影院版 · MP4", "影院版.Mp4",
                        "影院版 [mKv] 1920X1080", "影院版 1920×1080 · MKV · 3840 × 2160"])
    }

    func testVersionCardsUseOnlyTheirOwnTracksAndRetainExplicitSourceIDs() throws {
        let film = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"film","Type":"Movie","MediaStreams":[{"Type":"Video","Codec":"wrong"}],
         "MediaSources":[
           {"Id":"one","Name":"影院版","Container":"mkv","Size":987654,
            "MediaStreams":[{"Type":"Video","Width":1920,"Height":1080,"Codec":"hevc"},
                            {"Type":"Audio","Codec":"aac"},{"Type":"Audio","Codec":"ac3","IsDefault":true}]},
           {"Id":"two","Name":"影院版","Container":"mp4","Size":-1,
            "MediaStreams":[{"Type":"Audio","Codec":"aac"},{"Type":"Audio","Codec":"dts"}],
            "Path":"https://never-request.invalid?secret=hidden"},
           {"Id":"three","Name":"影院版.HEVC.mkv","Container":"mkv","RunTimeTicks":900000000,
            "MediaStreams":[{"Type":"Video","Codec":"hevc"}]}]}
        """#.utf8))
        let choices = MediaDetailInformation.VersionChoice.all(film.mediaSources)
        XCTAssertEqual(choices.compactMap(\.selectionID), ["one", "two", "three"])
        let size = ByteCountFormatter.string(fromByteCount: 987654, countStyle: .file)
        XCTAssertEqual(choices[0].title, "1080p · HEVC · \(size)")
        XCTAssertEqual(choices[0].summary, "影院版 · MKV · AC3")
        XCTAssertTrue(choices[0].caption.contains("AC3"))
        XCTAssertEqual(choices[1].title, "影院版 · MP4")
        XCTAssertTrue(choices[1].summary.isEmpty, "Do not guess a default track or borrow another version's fields")
        XCTAssertEqual(choices[2].title, "HEVC · 01:30")
        XCTAssertEqual(choices[2].summary, "影院版.HEVC.mkv")
    }

    func testWidescreenCutsLeadWithQualityAndKeepTheFullNameForAccessibility() throws {
        let film = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"film","Type":"Movie","MediaSources":[
          {"Id":"one","Name":"The.Movie.2024.International.Special.Collectors.Cut.A.mkv","Size":37260000000,
           "MediaStreams":[{"Type":"Video","Width":3840,"Height":1600,"Codec":"HEVC"},{"Type":"Subtitle"}]},
          {"Id":"two","Name":"The.Movie.2024.International.Special.Collectors.Cut.B.mkv","Size":10920000000,
           "MediaStreams":[{"Type":"Video","Width":1920,"Height":816,"Codec":"h264"},{"Type":"Subtitle"},{"Type":"Subtitle"}]},
          {"Id":"three","Name":"导演版","Path":"private","MediaStreams":[{"Type":"Video","Width":800,"Height":600}]}]}
        """#.utf8))
        let choices = MediaDetailInformation.VersionChoice.all(film.mediaSources)
        XCTAssertEqual(choices.map(\.title), [
            "4K · HEVC · " + ByteCountFormatter.string(fromByteCount: 37260000000, countStyle: .file),
            "1080p · H.264 · " + ByteCountFormatter.string(fromByteCount: 10920000000, countStyle: .file),
            "800 × 600"
        ])
        XCTAssertEqual(choices[2].summary, "导演版")
        for (i, choice) in choices.enumerated() {
            let source = film.mediaSources[i]
            XCTAssertEqual(source.id, choice.selectionID)
            XCTAssertTrue(choice.caption.hasPrefix("版本 \(i + 1) · \(choice.title)"))
            let name = try XCTUnwrap(source.name)
            XCTAssertTrue(choice.caption.contains(name))
            XCTAssertFalse(choice.caption.contains("private"))
            XCTAssertTrue(MediaDetailInformation.details(item: film, source: source)
                .contains { $0.label == "版本" && $0.value.hasPrefix(name) })
            XCTAssertEqual(MediaDetailInformation.streams(item: film, source: source).filter { $0.type == "Subtitle" }.count,
                           [1, 2, 0][i])
        }

        let displayOnly = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"display","Type":"Movie","MediaStreams":[{"Type":"Video","Width":1280,"Height":720}],
         "MediaSources":[
          {"Id":"a","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Codec":"hevc","DisplayTitle":" 4K HEVC "}]},
          {"Id":"b","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Codec":"hevc","DisplayTitle":"1080p HEVC"}]},
          {"Id":"c","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Codec":"h264","DisplayTitle":"1080p H264"}]},
          {"Id":"d","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Codec":"hevc","DisplayTitle":"720p"}]}]}
        """#.utf8))
        let displayChoices = MediaDetailInformation.VersionChoice.all(displayOnly.mediaSources)
        for (i, title) in ["4K HEVC", "1080p HEVC", "1080p H264", "720p · HEVC"].enumerated() {
            let card = displayChoices[i]
            XCTAssertEqual(card.title, title)
            XCTAssertEqual(card.caption, "版本 \(i + 1) · \(title) · 影院版 · MKV")
        }
    }

    func testMatchingQualityLabelsKeepExactDimensionsInCardsAndMenus() throws {
        let film = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"film","Type":"Movie","MediaSources":[
          {"Id":"a","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Width":1920,"Height":816,"Codec":"h264"}]},
          {"Id":"b","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Width":1920,"Height":1080,"Codec":"h264"}]},
          {"Id":"c","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Width":3840,"Height":1600,"Codec":"hevc"}]},
          {"Id":"d","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Width":4096,"Height":2160,"Codec":"hevc"}]},
          {"Id":"e","Name":"影院版","Container":"mkv","MediaStreams":[{"Type":"Video","Width":1280,"Height":720,"Codec":"hevc"}]}]}
        """#.utf8))
        for sources in [Array(film.mediaSources.prefix(2)), film.mediaSources] {
            let choices = MediaDetailInformation.VersionChoice.all(sources)
            for (i, dimensions) in ["1920 × 816", "1920 × 1080", "3840 × 1600", "4096 × 2160"].prefix(sources.count).enumerated() {
                let choice = choices[i]
                XCTAssertTrue(choice.title.contains(i < 2 ? "1080p" : "4K"))
                XCTAssertTrue((choice.title + choice.summary).contains(dimensions))
                XCTAssertTrue(choice.caption.contains(dimensions))
            }
        }
        let unique = MediaDetailInformation.VersionChoice.all(film.mediaSources)[4]
        XCTAssertEqual(unique.title, "720p · HEVC")
        XCTAssertEqual(unique.summary, "影院版 · MKV")
        XCTAssertTrue(DetailHeroFacts(item: film, selectedID: "a").format.contains("H.264"))
        let stream = try XCTUnwrap(film.mediaSources[0].mediaStreams?.first)
        XCTAssertEqual(MediaDetailInformation.fields(stream).first { $0.label == "编码" }?.value, "H264")
    }

    func testLocalizedMetadataCombinesRolesOnlyForMatchingReliableIdentities() throws {
        var film = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"film","Type":"Movie","Genres":["Other","Fantasy"," 动画 ","Animation"," DRAMA ","Custom"],
         "People":[
           {"Id":"person","Name":"林 海","Type":"Director"},
           {"Id":"person","Name":"林 海","Type":"Actor","Role":"学生","PrimaryImageTag":"portrait"},
           {"Id":"person","Name":"林 海","Role":" Director "},
           {"Id":"person","Name":"夏月","Type":"Writer"},
           {"Id":"other","Name":"林 海","Type":"Actor","Role":"老师"},
           {"Name":"林 海","Type":"Actor"},{"Name":"林 海","Type":"Producer"},
           {"Name":"高桥","Id":"../bad","Type":"Actor"},{"Name":"高桥","Id":"../bad","Type":"Director"},
           {"Name":"Ada Example","Type":"Crew","Role":"Director of Photography"}]}
        """#.utf8))
        XCTAssertEqual(MediaDetailInformation.headline(film), ["奇幻 · 动画 · 剧情 · Custom"])
        film.genres = [" Other "]
        XCTAssertEqual(MediaDetailInformation.headline(film), ["其他"])
        let credits = MediaDetailInformation.credits(film.people)
        XCTAssertEqual(credits.map(\.name), ["林 海", "夏月", "林 海", "林 海", "林 海", "高桥", "高桥", "Ada Example"])
        XCTAssertEqual(credits[0].roles, ["导演", "饰 学生"])
        XCTAssertEqual(credits[0].person.portraitSource?.tag, "portrait")
        XCTAssertEqual(credits[1].roles, ["编剧"])
        XCTAssertEqual(credits[2].roles, ["饰 老师"])
        XCTAssertNil(credits[5].person.personID)
        XCTAssertEqual(credits[5].initials, "高桥")
        XCTAssertEqual(credits[7].initials, "AE")
        XCTAssertEqual(credits[7].roles, ["摄影指导"])
    }

    func testVersionCardsRejectAmbiguousAndUnsupportedVersionsWithoutSelectingAnotherCut() throws {
        let film = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"film","Type":"Movie","MediaSources":[
          {"Id":"same","Name":"影院版"},{"Id":"same","Name":"导演版"},
          {"Id":"remote","RequiresOpening":true},{"Id":" "},{"Id":"valid"}]}
        """#.utf8))
        var selection = PlaybackVersionSelection()
        selection.update(sources: film.mediaSources)
        let choices = MediaDetailInformation.VersionChoice.all(film.mediaSources)
        for index in 0..<4 {
            let card = choices[index]
            XCTAssertNil(card.selectionID)
            XCTAssertEqual(card.summary, "不可用")
        }
        XCTAssertTrue(selection.requiresChoice)
        let card = choices[4]
        selection.select(try XCTUnwrap(card.selectionID))
        selection.update(sources: Array(film.mediaSources.reversed()))
        XCTAssertFalse(selection.requiresChoice)
        XCTAssertEqual(selection.id, "valid")
        selection.update(sources: Array(film.mediaSources.dropLast()))
        XCTAssertTrue(selection.requiresChoice)
        XCTAssertTrue(selection.id.isEmpty)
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

    func testDisclosureSummaryCountsOnlyTracksFromTheChosenVersion() throws {
        let movie = try JSONDecoder().decode(MediaItem.self, from: Data(#"""
        {"Id":"film","Type":"Movie","MediaStreams":[{"Type":"Audio"}],
          "MediaSources":[
            {"Id":"one","MediaStreams":[{"Type":"Subtitle"},{"Type":"Video"},{"Type":"Audio"},
                                       {"Type":"Attachment"},{"Type":"Subtitle"}]},
            {"Id":"two","MediaStreams":[{"Type":"Audio"},{"Type":"Audio"}]}]}
        """#.utf8))
        func summary(_ source: MediaSource?) -> String {
            MediaDetailInformation.streamSummary(MediaDetailInformation.streams(item: movie, source: source))
        }
        XCTAssertEqual(summary(nil), "")
        XCTAssertEqual(summary(movie.mediaSources[0]), "视频 1 · 音频 1 · 字幕 2")
        XCTAssertEqual(summary(movie.mediaSources[1]), "音频 2")
        var stale = movie.mediaSources[0]
        stale.id = "removed"
        XCTAssertEqual(summary(stale), "")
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
        XCTAssertEqual(item.people.compactMap(MediaDetailInformation.creditRole), ["饰 Lead", "导演"])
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
