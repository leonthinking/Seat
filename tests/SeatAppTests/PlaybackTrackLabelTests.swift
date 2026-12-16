import XCTest
import SeatCore
@testable import SeatApp

final class PlaybackTrackLabelTests: XCTestCase {
    func testTrackMenusDescribeVersionScopeAndPlaybackStartDefaults() throws {
        var item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"movie","Type":"Movie","Name":"示例"}"#.utf8))
        var defaults = ApplicationPreferences()
        defaults.preferredAudioLanguage = .japanese
        defaults.subtitleMode = .preferredLanguage
        defaults.preferredSubtitleLanguage = .chinese
        let movie = PlaybackTrackMenuPresentation(item: item, defaults: defaults)
        defaults.preferredAudioLanguage = nil
        defaults.subtitleMode = .off
        item.type = "Episode"
        let episode = PlaybackTrackMenuPresentation(item: item, defaults: defaults)
        XCTAssertEqual(movie.scope, "本片当前版本")
        XCTAssertEqual(episode.scope, "本集当前版本")
        XCTAssertEqual(movie.audioDefault, "跟随应用默认（日语）")
        XCTAssertEqual(movie.subtitleDefault, "跟随应用默认（中文）")
        XCTAssertEqual(episode.audioDefault, "跟随应用默认（媒体默认）")
        XCTAssertEqual(episode.subtitleDefault, "跟随应用默认（关闭）")
        defaults.subtitleMode = .mediaDefault
        XCTAssertEqual(PlaybackTrackMenuPresentation(item: item, defaults: defaults).subtitleDefault, "跟随应用默认（媒体默认）")
    }

    func testSubtitleTypeUsesCodecRatherThanIncorrectServerTextFlag() {
        XCTAssertEqual(PlaybackTrackLabel.text(id: 4, kind: .subtitle, title: nil, language: "chi", codec: "hdmv_pgs_subtitle", channels: nil, external: false, forced: false), "中文 · PGS")
        XCTAssertEqual(PlaybackTrackLabel.text(id: 2, kind: .subtitle, title: "验证字幕", language: nil, codec: "subrip", channels: nil, external: true, forced: false), "验证字幕 · SRT · 外挂")
    }

    func testAudioLanguageAndChannelsAndSubtitleFallbackRemainDistinguishable() {
        XCTAssertEqual(PlaybackTrackLabel.text(id: 2, kind: .audio, title: "中文配音", language: "zho", codec: "ac3", channels: 6, external: false, forced: false), "中文配音 · AC-3 · 6 声道")
        XCTAssertEqual(PlaybackTrackLabel.text(id: 3, kind: .subtitle, title: "  ", language: "und", codec: "ass", channels: nil, external: false, forced: true), "字幕 3 · ASS · 强制")
        XCTAssertEqual(PlaybackTrackLabel.text(id: 7, kind: .audio, title: nil, language: "hin", codec: "aac", channels: 6, external: false, forced: false), "印地语 · AAC · 6 声道")
    }
}
