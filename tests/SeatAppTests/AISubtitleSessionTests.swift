import XCTest
import SeatPlayback
import Translation
@testable import SeatApp

@MainActor
final class AISubtitleSessionTests: XCTestCase {
    private let movie = URL(fileURLWithPath: "/synthetic/film.mkv")
    private let audio = LocalPlaybackTrack(id: 1, kind: .audio, language: "eng")
    private let text = LocalPlaybackTrack(id: 1, kind: .subtitle, language: "en-US")
    private typealias Cue = LocalSubtitleSpeech.Cue

    private func translating() -> ApplicationPreferences {
        var defaults = ApplicationPreferences()
        defaults.aiSubtitles.translateByDefault = true
        return defaults
    }

    private func session(recognize: @escaping AISubtitleSession.Recognize = { _, _, _, _ in
        XCTFail("Text captions must not decode audio")
        return []
    }) -> AISubtitleSession {
        let value = AISubtitleSession(defaults: translating(), recognize: recognize, checkTranslation: { pair in
            pair.source == pair.target ? .sameLanguage : .installed
        })
        value.attach(to: movie)
        return value
    }

    private func eventually(_ test: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await test()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for a subtitle state transition", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func request(_ session: AISubtitleSession, file: StaticString = #filePath,
                         line: UInt = #line) async throws -> SubtitleTranslationRequest {
        try await eventually({ session.translationRequest != nil }, file: file, line: line)
        return try XCTUnwrap(session.translationRequest, file: file, line: line)
    }

    func testLegacyAndPartlyInvalidPreferencesDoNotEnableSpeechOrDiscardOtherFields() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(ApplicationPreferences.self, from: Data(#"{"preferredSubtitleLanguage":"japanese"}"#.utf8))
        let selection = AISubtitleSelection(defaults: legacy)
        XCTAssertFalse(selection.enabled)
        XCTAssertTrue(selection.preferTinyASR)
        XCTAssertEqual(selection.target, .japanese)
        let broken = Data(#"{"posterSize":"large","aiSubtitles":{"translateByDefault":"yes","target":"zz","fallbackLanguage":"de","preferQuality":true}}"#.utf8)
        var saved = try decoder.decode(ApplicationPreferences.self, from: broken)
        XCTAssertEqual(saved.posterSize, .large)
        XCTAssertFalse(saved.aiSubtitles.translateByDefault)
        XCTAssertNil(saved.aiSubtitles.target)
        XCTAssertEqual(saved.aiSubtitles.fallbackLanguage, .german)
        XCTAssertTrue(saved.aiSubtitles.preferQuality)
        saved.aiSubtitles.target = .traditional
        saved.aiSubtitles.translateByDefault = true
        saved.aiSubtitles.preferTinyASR = false
        let roundTrip = try decoder.decode(ApplicationPreferences.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(saved, roundTrip)
        var local = AISubtitleSelection(defaults: saved)
        local.preferTinyASR = true
        local.transcribe = true
        local.source = .french
        local.target = .english
        let fresh = AISubtitleSelection(defaults: saved)
        XCTAssertFalse(fresh.preferTinyASR)
        XCTAssertFalse(fresh.transcribe)
        XCTAssertNil(fresh.source)
        XCTAssertEqual(fresh.target, .traditional)
        XCTAssertTrue(fresh.translate)
    }

    func testLanguageResolutionUsesTheSameMetadataForStatusAndTranslation() async throws {
        for (tag, expected) in [("zh_TW", CaptionLanguage.traditional), ("ZH-hant-HK", .traditional),
                                ("chi", .simplified), ("zh-Hans-HK", .simplified), ("zh-yue-HK", .cantonese),
                                ("yue", .cantonese), ("eng", .english), ("jpn", .japanese), ("ger", .german),
                                ("fre", .french), ("tha", .thai), ("dut", .dutch), ("pt-BR", .portuguese)] {
            XCTAssertEqual(CaptionLanguage.declared(tag), expected, tag)
        }
        for language in CaptionLanguage.allCases {
            XCTAssertEqual(CaptionLanguage.declared(language.rawValue), language)
            XCTAssertEqual(CaptionLanguage.declared(language.speechLocale.identifier), language)
        }
        XCTAssertEqual(CaptionSource(track: "und", server: "eng"), .language(.english))
        XCTAssertEqual(CaptionSource(track: "jpn", server: "und"), .language(.japanese))
        XCTAssertEqual(CaptionSource(track: "jpn", server: "eng"), .language(.japanese))
        XCTAssertEqual(CaptionSource(track: " UND ", server: " "), .untagged)
        XCTAssertEqual(CaptionSource(track: "und-Latn"), .untagged)
        XCTAssertEqual(CaptionSource(track: "UND_US", server: "und"), .untagged)
        XCTAssertEqual(CaptionSource(track: "UND_US", server: "ita"), .language(.italian))
        XCTAssertEqual(CaptionSource(track: "undetermined"), .unknown)
        XCTAssertNil(CaptionSource(track: "xx-ZZ").resolved(fallback: .english))
        let value = session()
        let track = LocalPlaybackTrack(id: 3, kind: .subtitle, language: "jpn", isExternal: true)
        value.consume(.init(seconds: 0, subtitle: track, serverTag: "eng", text: "あした"))
        let actual = try await request(value)
        XCTAssertEqual(actual.pair.source, .japanese)
    }

    func testTranslationConfigurationPreservesScriptAndOnlyOptsIntoHighQualityOnRequest() async {
        guard #available(macOS 15, *) else {
            XCTAssertFalse(SubtitleLanguagePair.canPreferQuality)
            return
        }
        for preferQuality in [false, true] {
            let pair = SubtitleLanguagePair(source: .english, target: .traditional, preferQuality: preferQuality)
            let configuration = pair.configuration
            XCTAssertEqual(configuration.source, CaptionLanguage.english.translationLanguage)
            XCTAssertEqual(configuration.target, CaptionLanguage.traditional.translationLanguage)
            #if compiler(>=6.3)
            if #available(macOS 26.4, *) {
                XCTAssertEqual(configuration.preferredStrategy, preferQuality ? .highFidelity : .lowLatency)
            }
            #endif
        }
        let identical = SubtitleLanguagePair(source: .english, target: .english, preferQuality: false)
        let status = await identical.availability()
        XCTAssertEqual(status, .sameLanguage)
    }

    func testUnknownTagRequiresOverrideAndEachInputKeepsItsOwnOverride() async throws {
        let value = session()
        let unknown = LocalPlaybackTrack(id: 4, kind: .subtitle, language: "xx")
        value.consume(.init(seconds: 1, subtitle: unknown, text: "Hello"))
        XCTAssertNil(value.translationRequest)
        XCTAssertNotNil(value.translationProblem)
        var options = value.selection
        options.source = .english
        value.configure(options)
        let actual = try await request(value)
        XCTAssertEqual(actual.pair.source, .english)
        options.transcribe = true
        XCTAssertNil(options.source)
        options.source = .french
        options.transcribe = false
        XCTAssertEqual(options.source, .english)
    }

    func testPausedFrameIsDeduplicatedAndTranslationCacheIsScopedToOneTrack() async throws {
        let value = session()
        let frame = AISubtitleFrame(seconds: 2, subtitle: text, text: "  Hello\n")
        value.consume(frame)
        let first = try await request(value)
        XCTAssertEqual(first.text, "Hello")
        for _ in 0..<60 { value.consume(frame) }
        XCTAssertEqual(value.translationRequest, first)
        value.finish(first, result: "  你好  ")
        value.consume(frame)
        XCTAssertEqual(value.translatedText, "你好")
        value.consume(.init(seconds: 2.1, subtitle: text))
        XCTAssertNil(value.translatedText)
        value.consume(frame)
        XCTAssertEqual(value.translatedText, "你好")
        XCTAssertNil(value.translationRequest)
        let other = LocalPlaybackTrack(id: 2, kind: .subtitle, language: "eng")
        value.consume(.init(seconds: 2, subtitle: other, text: "Hello"))
        XCTAssertNil(value.translatedText)
        let next = try await request(value)
        XCTAssertNotEqual(first.id, next.id)
    }

    func testLateTranslationsCannotSurviveCueChangeSeekTargetChangeOrStop() async throws {
        let value = session()
        value.consume(.init(seconds: 0, subtitle: text, text: "Earlier"))
        let earlier = try await request(value)
        value.consume(.init(seconds: 2, subtitle: text, text: "Now"))
        let now = try await request(value)
        value.finish(earlier, result: "旧句")
        XCTAssertNil(value.translatedText)
        value.consume(.init(seconds: 42, subtitle: text, text: "Now"))
        let afterJump = try await request(value)
        XCTAssertNotEqual(now.id, afterJump.id)
        value.finish(now, result: "跳转前")
        XCTAssertNil(value.translatedText)
        var changed = value.selection
        changed.target = .italian
        changed.preferQuality = true
        value.configure(changed)
        let other = try await request(value)
        XCTAssertEqual(other.pair.target, .italian)
        XCTAssertTrue(other.pair.preferQuality)
        value.finish(afterJump, result: "错误的目标语言")
        XCTAssertNil(value.translatedText)
        value.stop()
        value.finish(other, result: "adesso")
        value.attach(to: movie)
        value.consume(.init(seconds: 1, subtitle: text, text: "Next movie"))
        XCTAssertNil(value.translationRequest)
        XCTAssertNil(value.translatedText)
    }

    func testSingleSentenceFailureDoesNotRetryEveryFrameOrBlockTheNextSentence() async throws {
        let value = session()
        let first = AISubtitleFrame(seconds: 0, subtitle: text, text: "Hello")
        value.consume(first)
        let failed = try await request(value)
        value.finish(failed, result: " \n")
        XCTAssertNotNil(value.translationProblem)
        for _ in 0..<30 { value.consume(first) }
        XCTAssertNil(value.translationRequest)
        value.consume(.init(seconds: 1, subtitle: text, text: "Next"))
        let next = try await request(value)
        XCTAssertNil(value.translationProblem)
        value.finish(next, result: "下一句")
        XCTAssertEqual(value.translatedText, "下一句")
        value.consume(.init(seconds: 2, subtitle: text, text: String(repeating: "z", count: 8_193)))
        XCTAssertNil(value.translatedText)
        XCTAssertNil(value.translationRequest)
    }

    func testColdLanguageInventoryIsRecheckedOnceEvenWhenPaused() async throws {
        let probe = LanguageProbe()
        let value = AISubtitleSession(defaults: translating(), checkTranslation: { _ in await probe.next() })
        let frame = AISubtitleFrame(seconds: 0, subtitle: text, text: "A")
        value.consume(frame)
        try await eventually { await probe.count == 1 }
        XCTAssertNil(value.translationProblem)
        for _ in 0..<60 { value.consume(frame) }
        let resumed = try await request(value)
        XCTAssertEqual(resumed.text, "A")
        let count = await probe.count
        XCTAssertEqual(count, 2)
        value.finish(resumed, result: "甲")
        value.resourcesReady(speech: false, translation: true)
        XCTAssertEqual(value.translatedText, "甲")
    }

    func testChangingTargetCancelsPendingResourceConfirmation() async throws {
        let probe = LanguageProbe()
        let value = AISubtitleSession(defaults: translating(), checkTranslation: { pair in
            if pair.target == .japanese { return .installed }
            return await probe.next()
        })
        value.consume(.init(seconds: 0, subtitle: text, text: "A"))
        try await eventually { await probe.count == 1 }
        var settings = value.selection
        settings.target = .japanese
        value.configure(settings)
        let japanese = try await request(value)
        XCTAssertEqual(japanese.pair.target, .japanese)
        try await Task.sleep(for: .milliseconds(500))
        let count = await probe.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(japanese, value.translationRequest)
    }

    func testDownloadablePairWaitsForExplicitRefreshAndNeverQueuesEveryCue() async throws {
        let probe = LanguageProbe(missingCount: 2)
        let value = AISubtitleSession(defaults: translating(), checkTranslation: { _ in await probe.next() })
        value.consume(.init(seconds: 0, subtitle: text, text: "A"))
        try await eventually { value.translationProblem != nil }
        value.consume(.init(seconds: 1, subtitle: text, text: "B"))
        XCTAssertNil(value.translationRequest)
        let before = await probe.count
        XCTAssertEqual(before, 2)
        value.retry()
        let resumed = try await request(value)
        XCTAssertEqual(resumed.text, "B")
        let after = await probe.count
        XCTAssertEqual(after, 3)
    }

    func testLanguagePanelCanResumeTranslationAfterExternalInstallation() async throws {
        let probe = LanguageProbe(missingCount: 2)
        let value = AISubtitleSession(defaults: translating(), checkTranslation: { _ in await probe.next() })
        value.consume(.init(seconds: 0, subtitle: text, text: "A"))
        try await eventually { value.translationProblem != nil }
        value.resourcesReady(speech: true, translation: false)
        XCTAssertNotNil(value.translationProblem)
        value.resourcesReady(speech: false, translation: true)
        let resumed = try await request(value)
        XCTAssertEqual(resumed.text, "A")
        XCTAssertNil(value.translationProblem)
    }

    func testNoSubtitleBitmapAndSameLanguageDoNotProduceBogusTranslations() async throws {
        let value = session()
        value.consume(.init(seconds: 0, subtitle: text, text: "Before"))
        let stale = try await request(value)
        value.consume(.init(seconds: 0, text: "Previous cue"))
        value.finish(stale, result: "旧句")
        XCTAssertNil(value.translationRequest)
        XCTAssertNil(value.translatedText)
        let image = LocalPlaybackTrack(id: 3, kind: .subtitle, language: "en", codec: "dvd_subtitle")
        value.consume(.init(seconds: 0, subtitle: image, text: "Old", bitmap: true))
        XCTAssertTrue(value.translationProblem?.contains("图片字幕") == true)
        XCTAssertNil(value.translationRequest)
        let chinese = LocalPlaybackTrack(id: 4, kind: .subtitle, language: "chi")
        value.consume(.init(seconds: 1, subtitle: chinese, text: "你好"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(value.translationProblem)
        XCTAssertNil(value.translationRequest)
    }

    func testSpeechWindowsBoundReadAheadClipOverlapAndEndAtDuration() throws {
        let first = try XCTUnwrap(SubtitleSpeechWindow(position: 0, nextStart: nil, duration: 70))
        XCTAssertEqual(first.start, 0)
        XCTAssertEqual(first.readDuration, 19)
        XCTAssertNil(SubtitleSpeechWindow(position: 9.99, nextStart: first.end, duration: 70))
        let second = try XCTUnwrap(SubtitleSpeechWindow(position: 10, nextStart: first.end, duration: 70))
        XCTAssertEqual(second.readStart, 17)
        XCTAssertEqual(second.readDuration, 20)
        XCTAssertEqual(second.absolute([
            Cue(start: 0, end: 0.8, text: "before"), Cue(start: 0.9, end: 2, text: "inside"),
            Cue(start: 18, end: 20, text: "last"), Cue(start: .nan, end: 2, text: "invalid")
        ]), [Cue(start: 18, end: 19, text: "inside"), Cue(start: 35, end: 36, text: "last")])
        let tail = try XCTUnwrap(SubtitleSpeechWindow(position: 29, nextStart: second.end, duration: 37.5))
        XCTAssertEqual(tail.readDuration, 2.5)
        XCTAssertNil(SubtitleSpeechWindow(position: 37.5, nextStart: nil, duration: 37.5))
        XCTAssertNil(SubtitleSpeechWindow(position: -1, nextStart: nil, duration: nil))
        XCTAssertNil(SubtitleSpeechWindow(position: .nan, nextStart: nil, duration: 50))
    }

    func testPositiveSpeechDelayDoesNotDisplayFirstCueOrTranslationBeforeZero() async throws {
        let value = session { _, _, _, _ in [Cue(start: 0, end: 2, text: "Beginning")] }
        var settings = value.selection
        settings.transcribe = true
        value.configure(settings)
        value.consume(.init(seconds: 1, audio: audio, delay: 5))
        try await eventually { !value.preparingSpeech }
        XCTAssertNil(value.speechText)
        XCTAssertNil(value.translationRequest)
        value.consume(.init(seconds: 3, audio: audio, delay: 5))
        value.consume(.init(seconds: 5, audio: audio, delay: 5))
        let translated = try await request(value)
        XCTAssertEqual(value.speechText, "Beginning")
        value.finish(translated, result: "开始")
        value.consume(.init(seconds: 7, audio: audio, delay: 5))
        XCTAssertNil(value.speechText)
        XCTAssertNil(value.translatedText)
    }

    func testInstallAndEngineChangeReplacePausedSpeechAndRejectLateResults() async throws {
        let pending = PendingRecognition()
        let value = session { _, track, window, request in
            await pending.recognize(track: track, start: window.start,
                                    language: request.preferTinyASR ? "preferred" : "system")
        }
        var options = value.selection
        options.target = .simplified
        options.transcribe = true
        value.configure(options)
        value.consume(.init(seconds: 1, audio: audio))
        try await eventually { await pending.count == 1 }
        await pending.finish(0, text: "Before installation")
        let previous = try await request(value)
        value.speechPackInstalled(.pack(for: .french))
        XCTAssertEqual(value.speechText, "Before installation")
        // The English pack can also be installed via the Russian entry in Settings.
        value.speechPackInstalled(.pack(for: .russian))
        XCTAssertNil(value.speechText)
        value.finish(previous, result: "过期")
        XCTAssertNil(value.translatedText)
        try await eventually { await pending.count == 2 }
        options.preferTinyASR = false
        value.configure(options)
        try await eventually { await pending.count == 3 }
        await pending.finish(2, text: "System")
        try await eventually { value.speechText == "System" }
        await pending.finish(1, text: "Late")
        value.speechPackInstalled(.pack(for: .english))
        try await Task.sleep(for: .milliseconds(20))
        let calls = await pending.calls
        XCTAssertEqual(calls, ["1-1-preferred", "1-1-preferred", "1-1-system"])
        XCTAssertEqual(value.speechText, "System")
        value.stop()
    }

    func testDelayedSpeechAfterTrackSwitchSeekAndCloseIsRejected() async throws {
        let pending = PendingRecognition()
        let value = session { _, track, window, speech in
            await pending.recognize(track: track, start: window.start, language: speech.language.speechLocale.identifier)
        }
        var selection = value.selection
        selection.transcribe = true
        selection.translate = false
        value.configure(selection)
        let alternate = LocalPlaybackTrack(id: 2, kind: .audio, language: "jpn")
        value.consume(.init(seconds: 1, audio: audio))
        try await eventually { await pending.count == 1 }
        value.consume(.init(seconds: 1, audio: alternate))
        try await eventually { await pending.count == 2 }
        value.consume(.init(seconds: 40, audio: alternate))
        try await eventually { await pending.count == 3 }
        await pending.finish(2, text: "current")
        try await eventually { value.speechText == "current" }
        await pending.finish(0, text: "old audio")
        await pending.finish(1, text: "old position")
        value.consume(.init(seconds: 40, audio: alternate))
        let calls = await pending.calls
        XCTAssertEqual(calls, ["1-1-en-US", "2-1-ja-JP", "2-40-ja-JP"])
        XCTAssertEqual(value.speechText, "current")
        value.consume(.init(seconds: 75, audio: alternate))
        try await eventually { await pending.count == 4 }
        value.stop()
        await pending.finish(3, text: "closed")
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertNil(value.speechText)
        XCTAssertFalse(value.preparingSpeech)
    }

    func testPrefetchFailurePreservesCurrentCueButCannotLeaveAnExpiredTranslation() async throws {
        let value = session { _, _, window, _ in
            guard window.start == 0 else { throw LocalSubtitleSpeech.Failure.recognition }
            return [Cue(start: 9, end: 12, text: "Now")]
        }
        var options = value.selection
        options.transcribe = true
        value.configure(options)
        value.consume(.init(seconds: 0, audio: audio))
        try await eventually { !value.preparingSpeech }
        for seconds in [2.0, 4, 6, 8, 10] { value.consume(.init(seconds: seconds, audio: audio)) }
        let current = try await request(value)
        try await eventually { value.speechProblem != nil }
        XCTAssertEqual(value.speechText, "Now")
        value.consume(.init(seconds: 12.1, audio: audio))
        value.finish(current, result: "迟到")
        XCTAssertNil(value.speechText)
        XCTAssertNil(value.translatedText)
        XCTAssertNil(value.translationRequest)
    }

    func testSlowPrefetchBecomesVisibleOnlyWhenPlaybackReachesItsWindow() async throws {
        let pending = PendingRecognition()
        let value = session { _, track, window, speech in
            await pending.recognize(track: track, start: window.start, language: speech.language.speechLocale.identifier)
        }
        var options = value.selection
        options.transcribe = true
        options.translate = false
        value.configure(options)
        value.consume(.init(seconds: 0, audio: audio))
        try await eventually { await pending.count == 1 }
        await pending.finish(0, text: "First")
        try await eventually { value.speechText == "First" }
        for seconds in [2.0, 4, 6, 8, 10, 12, 14, 16, 17] {
            value.consume(.init(seconds: seconds, audio: audio))
            XCTAssertFalse(value.preparingSpeech)
        }
        try await eventually { await pending.count == 2 }
        value.consume(.init(seconds: 18, audio: audio))
        XCTAssertTrue(value.preparingSpeech)
        await pending.finish(1, text: "Second")
        try await eventually { value.speechText == "Second" }
        XCTAssertFalse(value.preparingSpeech)
    }

    func testTransientSpeechFailureSkipsOnlyTheFailedWindow() async throws {
        let value = session { _, _, window, _ in
            if window.start == 18 { throw LocalPlaybackError.timeout }
            return [Cue(start: 0, end: 6, text: "Window \(Int(window.start))")]
        }
        var options = value.selection
        options.transcribe = true
        value.configure(options)
        value.consume(.init(seconds: 0, audio: audio))
        try await eventually { value.speechText == "Window 0" }
        for seconds in stride(from: 2.0, through: 10, by: 2) { value.consume(.init(seconds: seconds, audio: audio)) }
        try await eventually { value.speechProblem != nil }
        for seconds in stride(from: 12.0, through: 26, by: 2) {
            value.consume(.init(seconds: seconds, audio: audio))
            XCTAssertNotNil(value.speechProblem)
            XCTAssertNil(value.speechText)
        }
        for seconds in stride(from: 28.0, through: 38, by: 2) { value.consume(.init(seconds: seconds, audio: audio)) }
        let current = try await request(value)
        XCTAssertEqual(current.text, "Window 36")
        XCTAssertNil(value.speechProblem)
        XCTAssertFalse(value.preparingSpeech)
    }

    func testRepeatedRecognitionFailuresAreBoundedAndMissingModelsNeverAutoRetry() async throws {
        for failure in [LocalSubtitleSpeech.Failure.recognition, .needsModel, .unsupported] {
            let probe = LanguageProbe()
            let value = session { _, _, _, _ in
                _ = await probe.next()
                throw failure
            }
            var options = value.selection
            options.transcribe = true
            options.translate = false
            value.configure(options)
            for seconds in stride(from: 0.0, through: 60, by: 2) {
                value.consume(.init(seconds: seconds, audio: audio))
                try await eventually { value.speechProblem != nil }
            }
            let count = await probe.count
            XCTAssertEqual(count, failure == .recognition ? 3 : 1)
            value.resourcesReady(speech: true, translation: false)
            try await eventually { value.speechProblem != nil }
            let refreshed = await probe.count
            XCTAssertEqual(refreshed, count + (failure == .needsModel ? 1 : 0))
        }
    }

    func testMissingAudioExternalTrackAndDisabledSessionNeverCallTheRecognizer() async throws {
        let value = session()
        var options = value.selection
        options.transcribe = true
        value.configure(options)
        value.consume(.init(seconds: 0))
        XCTAssertNotNil(value.speechProblem)
        let external = LocalPlaybackTrack(id: 1, kind: .audio, language: "eng", isExternal: true)
        value.consume(.init(seconds: 0, audio: external))
        XCTAssertNotNil(value.speechProblem)
        value.disable()
        value.consume(.init(seconds: 2, audio: audio, subtitle: text, text: "Hello"))
        XCTAssertNil(value.speechProblem)
        XCTAssertNil(value.translationRequest)
        XCTAssertNil(value.speechText)
        XCTAssertFalse(value.selection.enabled)
    }
}

private actor LanguageProbe {
    private(set) var count = 0
    private let missingCount: Int
    init(missingCount: Int = 1) { self.missingCount = missingCount }
    func next() -> SubtitleLanguagePair.Availability {
        count += 1
        return count <= missingCount ? .downloadable : .installed
    }
}

private actor PendingRecognition {
    private(set) var calls = [String]()
    private var pending = [Int: CheckedContinuation<[LocalSubtitleSpeech.Cue], Never>]()
    var count: Int { calls.count }

    func recognize(track: Int, start: Double, language: String) async -> [LocalSubtitleSpeech.Cue] {
        await withCheckedContinuation { continuation in
            pending[calls.count] = continuation
            calls.append("\(track)-\(Int(start))-\(language)")
        }
    }

    func finish(_ id: Int, text: String) {
        pending.removeValue(forKey: id)?.resume(returning: [.init(start: 0, end: 5, text: text)])
    }
}
