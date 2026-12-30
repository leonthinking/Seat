import XCTest
import TinyASR
@testable import SeatApp

final class TinySubtitleSpeechTests: XCTestCase {
    func testPreferInstalledPackOtherwiseUseSystemForSameSource() async throws {
        let request = SubtitleSpeechRequest(language: .traditional, preferTinyASR: true)
        let installed = try await request.engine(tiny: { language in
            XCTAssertEqual(language, .traditional)
            return .installed
        }, system: { _ in
            XCTFail("Installed TinyASR must not depend on the Apple inventory")
            return .unsupported
        })
        XCTAssertEqual(installed, .tiny)
        for status in [LocalSubtitleSpeech.Availability.downloadable, .downloading] {
            let fallback = try await request.engine(tiny: { _ in status }, system: { locale in
                XCTAssertEqual(locale.identifier, "zh-TW")
                return .installed
            })
            XCTAssertEqual(fallback, .system)
        }
        let manual = SubtitleSpeechRequest(language: .english, preferTinyASR: false)
        let chosen = try await manual.engine(tiny: { _ in
            XCTFail("System-only mode must not access TinyASR")
            return .installed
        }, system: { _ in .installed })
        XCTAssertEqual(chosen, .system)
    }

    func testEverySourceHasAnExplicitPinnedPackAndSharedFilesKeepDistinctScripts() throws {
        let names = CaptionLanguage.allCases.map(TinySpeechAsset.pack)
        XCTAssertEqual(Set(names.map(\.file)).count, 15)
        XCTAssertEqual(TinySpeechAsset.pack(for: .simplified), TinySpeechAsset.pack(for: .traditional))
        XCTAssertNotEqual(TinySpeechAsset.pack(for: .simplified), TinySpeechAsset.pack(for: .cantonese))
        XCTAssertEqual(TinySpeechAsset.pack(for: .english), TinySpeechAsset.pack(for: .ukrainian))
        XCTAssertEqual(TinySpeechAsset.pack(for: .russian), TinySpeechAsset.pack(for: .english))
        XCTAssertEqual(TinyASR.Model.nativeVersion, 10)
        for asset in names + [.vad] {
            XCTAssertEqual(asset.url.scheme, "https")
            XCTAssertEqual(asset.url.host, "raw.githubusercontent.com")
            XCTAssertEqual(asset.url.lastPathComponent, asset.file + ".gz")
            XCTAssertEqual(asset.digest.count, 64)
            XCTAssertTrue(asset.digest.allSatisfy(\.isHexDigit))
            XCTAssertTrue((1...60_000_000).contains(asset.bytes))
        }
    }

    func testBoundedExtractionRejectsTruncationWrongDigestAndExcessOutput() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data([31,139,8,0,0,0,0,0,0,255,43,75,45,202,76,203,76,77,1,0,25,255,69,15,8,0,0,0])
        let digest = "1c34f88707b55e6104c4eb20e71ffa3d33e414b71ef689a15fad0640d0ac58cb"
        func asset(_ bytes: Int, _ hash: String) -> TinySpeechAsset {
            .init(file: "test", compressedBytes: data.count, bytes: bytes, digest: hash)
        }
        try data.write(to: url)
        XCTAssertEqual(try asset(8, digest).unpack(url), Data("verified".utf8))
        XCTAssertThrowsError(try asset(8, String(repeating: "f", count: 64)).unpack(url))
        XCTAssertThrowsError(try asset(7, digest).unpack(url))
        try data.dropLast().write(to: url)
        XCTAssertThrowsError(try asset(8, digest).unpack(url))
    }

    func testNoImplicitDownloadAndFailedInstallCannotPublishOrPoisonRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let temp = directory.appendingPathExtension("part")
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = TinySubtitleSpeech(directory: directory) { asset in
            XCTAssertEqual(asset, .vad)
            try Data([1, 2]).write(to: temp, options: .withoutOverwriting)
            return (temp, HTTPURLResponse(url: asset.url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let status = await store.availability(.english)
        XCTAssertEqual(status, .downloadable)
        let window = try XCTUnwrap(SubtitleSpeechWindow(position: 0, nextStart: nil, duration: 20))
        let silent = try await store.transcribe(Data(count: 19 * 32_000), language: .english, window: window)
        XCTAssertTrue(silent.isEmpty)
        for _ in 0..<2 {
            do {
                try await store.install(.english)
                XCTFail("Wrong-size downloads must never be published")
            } catch {
                XCTAssertEqual(error as? LocalSubtitleSpeech.Failure, .installation)
            }
            let retry = await store.availability(.russian)
            XCTAssertEqual(retry, .downloadable)
            XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @MainActor
    func testOneJobPerPackAndCancelRestoresDownloadButton() async throws {
        let store = TinySubtitleSpeech(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)) { _ in
            try await Task.sleep(for: .seconds(10))
            throw LocalSubtitleSpeech.Failure.installation
        }
        let downloads = TinySpeechDownloads(store: store)
        downloads.start(.english)
        downloads.start(.russian)
        XCTAssertEqual(downloads.jobs.count, 1)
        let job = try XCTUnwrap(downloads.jobs.values.first)
        job.cancel()
        await job.value
        XCTAssertTrue(downloads.jobs.isEmpty)
        XCTAssertTrue(downloads.failures.isEmpty)
        let status = await store.availability(.english)
        XCTAssertEqual(status, .downloadable)
    }

    func testSeekKeepsLeadingSpeechAndBoundsTotalRead() throws {
        let window = try XCTUnwrap(SubtitleSpeechWindow(position: 14, nextStart: nil, duration: 60))
        XCTAssertEqual(window.readStart, 10)
        XCTAssertEqual(window.readDuration, 20)
        let words = try JSONDecoder().decode([TinyASR.Word].self, from: Data(
            #"[{"text":"空を飛べる。.","start":2.1,"end":5.1}]"#.utf8))
        let cues = window.absolute(TinySubtitleSpeech.segment(words, duration: 20, window: window))
        XCTAssertEqual(cues, [.init(start: 14, end: 15.1, text: "空を飛べる。")])
    }

    func testWordJoinPausesAndWindowOverlapKeepEachWordOnce() throws {
        let first = try XCTUnwrap(SubtitleSpeechWindow(position: 0, nextStart: nil, duration: 40))
        let second = try XCTUnwrap(SubtitleSpeechWindow(position: 17, nextStart: 18, duration: 40))
        func cues(_ json: String, _ window: SubtitleSpeechWindow) throws -> [LocalSubtitleSpeech.Cue] {
            let words = try JSONDecoder().decode([TinyASR.Word].self, from: Data(json.utf8))
            return window.absolute(TinySubtitleSpeech.segment(words, duration: window.readDuration, window: window))
        }
        let start = try cues(#"[{"text":"Good","start":1,"end":1.3},{"text":"morning.","start":1.3,"end":2},{"text":"你","start":17.3,"end":17.7},{"text":"好","start":17.7,"end":18.1,"join":true},{"text":"呀","start":18.1,"end":18.4,"join":true}]"#, first)
        let end = try cues(#"[{"text":"你","start":0.3,"end":0.7},{"text":"好","start":0.7,"end":1.1,"join":true},{"text":"呀","start":1.1,"end":1.4,"join":true}]"#, second)
        XCTAssertEqual(start.map(\.text), ["Good morning.", "你好"])
        XCTAssertEqual(start.last?.end, 18)
        XCTAssertEqual(end.map(\.text), ["呀"])
        XCTAssertEqual(try XCTUnwrap(end.first).start, 18.1, accuracy: 0.001)
    }
}
