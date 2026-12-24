import XCTest
@testable import SeatApp

final class LocalSubtitleSpeechTests: XCTestCase {
    typealias Cue = LocalSubtitleSpeech.Cue

    func testEnglishTimedRunsKeepWordSpacesAndZeroLengthPunctuation() {
        let cues = LocalSubtitleSpeech.segment([
            Cue(start: 0.48, end: 1.23, text: "Good morning "),
            Cue(start: 1.32, end: 2.1, text: "everyone "),
            Cue(start: 2.19, end: 3.45, text: "welcome to the cinema"),
            Cue(start: 3.54, end: 3.54, text: ". "),
            Cue(start: 3.54, end: 4.41, text: "This is a test "),
            Cue(start: 4.41, end: 5.88, text: "of automatic subtitles"),
            Cue(start: 6.41, end: 6.41, text: ".")
        ], duration: 6.41)
        XCTAssertEqual(cues, [
            Cue(start: 0.48, end: 3.54, text: "Good morning everyone welcome to the cinema."),
            Cue(start: 3.54, end: 6.41, text: "This is a test of automatic subtitles.")
        ])
    }

    func testMandarinTimedRunsTrimSpacesBeforePunctuationAndBreakAtPauses() {
        let cues = LocalSubtitleSpeech.segment([
            Cue(start: 0.42, end: 1.14, text: "大家好"),
            Cue(start: 1.14, end: 1.62, text: " ，"),
            Cue(start: 1.62, end: 3.12, text: "欢迎来到电影院"),
            Cue(start: 3.12, end: 3.54, text: " ，"),
            Cue(start: 3.54, end: 6.06, text: "今天我们一起欣赏这部电影"),
            Cue(start: 6.06, end: 6.48, text: " ，"),
            Cue(start: 6.48, end: 8.7, text: "请把手机调到静音模式"),
            Cue(start: 8.7, end: 9.06, text: "。")
        ], duration: 9.4)
        XCTAssertEqual(cues, [
            Cue(start: 0.42, end: 3.54, text: "大家好，欢迎来到电影院，"),
            Cue(start: 3.54, end: 6.48, text: "今天我们一起欣赏这部电影，"),
            Cue(start: 6.48, end: 9.06, text: "请把手机调到静音模式。")
        ])
    }

    func testLongContinuousSpeechKeepsWordTimesAndGaps() {
        let words = (0..<25).map { index in
            Cue(start: Double(index) / 2, end: Double(index + 1) / 2, text: "word ")
        } + [Cue(start: 14, end: 15, text: "after")]
        let cues = LocalSubtitleSpeech.segment(words, duration: 14.4)
        XCTAssertEqual(cues.map(\.start), [0, 6, 12, 14])
        XCTAssertEqual(cues.map(\.end), [6, 12, 12.5, 14.4])
        XCTAssertEqual(cues.map(\.text).joined(separator: " "), String(repeating: "word ", count: 25) + "after")
    }

    func testOversizedSingleRunIsReadableAndKeepsOriginalEndpoints() throws {
        let text = String(repeating: "连续的对话", count: 18)
        let cues = LocalSubtitleSpeech.segment([Cue(start: 0.5, end: 10.5, text: text)], duration: 12)
        XCTAssertEqual(cues.map(\.text).joined(), text)
        XCTAssertTrue(cues.allSatisfy { $0.text.count <= 36 && $0.end - $0.start <= 6 })
        XCTAssertEqual(try XCTUnwrap(cues.first).start, 0.5)
        XCTAssertEqual(try XCTUnwrap(cues.last).end, 10.5)
        for (first, next) in zip(cues, cues.dropFirst()) {
            XCTAssertEqual(first.end, next.start, accuracy: 0.001)
        }
    }

    func testNearZeroAndWhitespaceRunsCannotProduceEmptyCaptions() {
        let words = [
            Cue(start: 0, end: 0.75, text: "Hello"),
            Cue(start: 0.75, end: 0.9, text: String(repeating: " ", count: 80) + "world!"),
            Cue(start: 1, end: 1.0.nextUp, text: String(repeating: "长文本", count: 25))
        ]
        let cues = LocalSubtitleSpeech.segment(words, duration: 2)
        XCTAssertFalse(cues.isEmpty)
        XCTAssertTrue(cues.allSatisfy { $0.start < $0.end && !$0.text.isEmpty })
        XCTAssertTrue(zip(cues, cues.dropFirst()).allSatisfy { $0.end <= $1.start })
    }

    func testRejectsInvalidRangesAndKeepsCuesInsideTheInput() {
        let words = [
            Cue(start: .nan, end: 3, text: "invalid"),
            Cue(start: 0.1, end: .infinity, text: "invalid"),
            Cue(start: 1, end: 0.4, text: "invalid"),
            Cue(start: -1.5, end: -0.3, text: "before"),
            Cue(start: -0.1, end: 1, text: " One!"),
            Cue(start: 0.95, end: 1.9, text: "Two"),
            Cue(start: 3, end: 4, text: "after")
        ]
        XCTAssertEqual(LocalSubtitleSpeech.segment(words, duration: 1.6), [
            Cue(start: 0, end: 1, text: "One!"),
            Cue(start: 1, end: 1.6, text: "Two")
        ])
        for duration in [0, -1, .nan, .infinity] {
            XCTAssertTrue(LocalSubtitleSpeech.segment(words, duration: duration).isEmpty)
        }
        let noSpeech = [Cue(start: 0, end: 0.5, text: "  \n"), Cue(start: 0.5, end: 1, text: "。")]
        XCTAssertTrue(LocalSubtitleSpeech.segment(noSpeech, duration: 1).isEmpty)
    }

    func testEmptyEOFAndInvalidPCMDoNotRequireSpeechAssets() async throws {
        let locale = Locale(identifier: "en-US")
        let eof = try await LocalSubtitleSpeech.transcribe(pcm: Data(), locale: locale)
        XCTAssertTrue(eof.isEmpty)
        for invalid in [Data([0x7f]), Data(count: 30 * 32_000 + 2)] {
            do {
                _ = try await LocalSubtitleSpeech.transcribe(pcm: invalid, locale: locale)
                XCTFail("Invalid audio must fail before consulting the model")
            } catch {
                XCTAssertEqual(error as? LocalSubtitleSpeech.Failure, .audio)
            }
        }
    }

    func testDigitalSilenceSkipsRecognizerForEntireSpeechWindows() async throws {
        for seconds in [1, 18, 19, 20, 30] {
            let cues = try await LocalSubtitleSpeech.recognizeNonSilent(Data(count: seconds * 32_000)) { _ in
                XCTFail("A silent window must never be passed to the speech model")
                return [Cue(start: 0, end: 0.18, text: "我")]
            }
            XCTAssertTrue(cues.isEmpty)
        }
    }

    func testSingleNonzeroPCMByteAnywherePreservesEntireQuietWindow() async throws {
        var pcm = Data(count: 20 * 32_000)
        let expected = [Cue(start: 1.5, end: 2, text: "轻声")]
        for index in [0, pcm.count / 2, pcm.count - 2, pcm.count - 1] {
            pcm[index] = 1
            let cues = try await LocalSubtitleSpeech.recognizeNonSilent(pcm) { received in
                XCTAssertEqual(received, pcm)
                return expected
            }
            XCTAssertEqual(cues, expected)
            pcm[index] = 0
        }
    }

    func testUnknownLanguageDoesNotFallThroughToAnInstalledModel() async {
        let locale = Locale(identifier: "zz-XX")
        let status = await LocalSubtitleSpeech.availability(locale: locale)
        XCTAssertTrue(status == .unsupported || status == .unavailable)
        do {
            _ = try await LocalSubtitleSpeech.transcribe(pcm: Data(count: 32_000), locale: locale)
            XCTFail("Unknown languages must not be guessed")
        } catch let error as LocalSubtitleSpeech.Failure {
            XCTAssertTrue(error == .unsupported || error == .unavailable)
        } catch {
            XCTFail("Unexpected system error")
        }
    }

    func testCancelledTaskCannotStartRecognitionOrInstall() async {
        let locale = Locale(identifier: "en-US")
        for installing in [false, true] {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                if installing {
                    try await LocalSubtitleSpeech.install(locale: locale)
                } else {
                    _ = try await LocalSubtitleSpeech.transcribe(pcm: Data(count: 32_000), locale: locale)
                }
            }
            do {
                try await task.value
                XCTFail("Cancellation must propagate")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }
    }
}
