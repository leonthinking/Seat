import AVFoundation
import Darwin
import Foundation
import XCTest
import SeatCore
import SeatPlayback
@testable import SeatApp

final class SeatErrorLogTests: XCTestCase {
    @MainActor
    func testClearDuringQueuedWritesNeverResurrectsOldErrorsAndQuitDrainsNewOnes() async throws {
        let log = SeatErrorLog(directory: profile)
        let recorder = SeatErrorRecorder(log: log)
        let viewer = ErrorLogViewer(diagnostics: recorder)
        await log.record(.login, error: MediaServerError.httpStatus(401))
        await viewer.refresh()
        XCTAssertTrue(viewer.hasRows)
        recorder.record(.playbackStart, error: MediaServerError.httpStatus(403), engine: .mpv)
        recorder.record(.progressStop, error: URLError(.timedOut), engine: .avPlayer)
        await viewer.clear()
        await recorder.flush()
        await viewer.refresh()
        XCTAssertEqual(viewer.state, .loaded([]))
        recorder.record(.subtitle, error: SubtitleArchiveError.invalidReference)
        recorder.record(.storage, error: SubtitleArchiveError.unavailable)
        await recorder.finish()
        recorder.record(.login, error: MediaServerError.httpStatus(401))
        await recorder.flush()
        let rows = try await SeatErrorLog(directory: profile).lines()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.first?.contains("STORAGE") == true)
        XCTAssertTrue(rows.last?.contains("SUBTITLE") == true)
    }

    @MainActor
    func testAVPlayerTimeoutIsDistinctFromUnrecognizedFormat() async throws {
        let log = SeatErrorLog(directory: nil)
        XCTAssertNil(NativePlaybackController.readinessError(status: .readyToPlay, cause: nil))
        for status in [AVPlayerItem.Status.unknown, .failed] {
            let issue = try XCTUnwrap(NativePlaybackController.readinessError(status: status, cause: nil))
            await log.record(.playbackStart, error: issue, engine: .avPlayer)
        }
        let failure = try XCTUnwrap(NativePlaybackController.readinessError(
            status: .failed, cause: URLError(.networkConnectionLost)))
        await log.record(.playbackStart, error: failure, engine: .avPlayer)
        let rows = try await log.lines()
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows[0].contains("URL -1005"))
        XCTAssertTrue(rows[1].contains("FORMAT"))
        XCTAssertTrue(rows[2].contains("URL -1001"))
    }

    private var root: URL!
    private var profile: URL { root.appendingPathComponent("SeatSix", isDirectory: true) }
    private var folder: URL { profile.appendingPathComponent("ErrorLogs", isDirectory: true) }
    private var file: URL { folder.appendingPathComponent("events-v1.json") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SeatLog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testSharedLogIsMemoryOnlyUnderXCTestAndAbsentLogsDoNotCreateFiles() async throws {
        XCTAssertNil(SeatErrorLog.shared.directory)
        let disk = SeatErrorLog(directory: profile)
        let empty = try await disk.lines()
        XCTAssertTrue(empty.isEmpty)
        try await disk.clear()
        let memory = SeatErrorLog(directory: nil)
        await memory.record(.login)
        let rows = try await memory.lines()
        XCTAssertEqual(rows.count, 1)
        try await memory.clear()
        let cleared = try await memory.lines()
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
    }

    func testPrivateStoragePersistsNewestFirstAndClearLeavesOtherDataAlone() async throws {
        let log = SeatErrorLog(directory: profile)
        await log.record(.playbackStart, error: LocalPlaybackError.decodingFailed(-13), engine: .mpv)
        await log.record(.progressWrite, error: MediaServerError.httpStatus(401), engine: .avPlayer)
        let other = profile.appendingPathComponent("connections.json")
        let marker = Data("unrelated synthetic data".utf8)
        try marker.write(to: other)
        XCTAssertEqual(try mode(folder), 0o700)
        XCTAssertEqual(try mode(file), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [file.lastPathComponent])
        let reopened = SeatErrorLog(directory: profile)
        let lines = try await reopened.lines()
        XCTAssertEqual(lines.count, 2)
        let newest = try XCTUnwrap(lines.first)
        XCTAssertTrue(newest.contains("Seat \(SeatVersion.current)  同步观看进度 · AVPlayer  HTTP 401"))
        XCTAssertTrue(try XCTUnwrap(lines.last).contains("开始播放 · mpv  MPV -13"))
        XCTAssertNotNil(newest.range(of: #"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d  "#, options: .regularExpression))
        try await reopened.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: other), marker)
        let afterClear = try await log.lines()
        XCTAssertTrue(afterClear.isEmpty)
    }

    func testOnlyKnownCodesCanReachDiskAndExportEvenWithSensitiveNSErrorFields() async throws {
        let log = SeatErrorLog(directory: profile)
        let secret = "https://fixture.invalid/PrivateFilm?token=CONFIDENTIAL"
        let fields: [String: Any] = [
            NSLocalizedDescriptionKey: secret, NSFilePathErrorKey: "/private/USER-HOME/media.mkv",
            NSURLErrorFailingURLErrorKey: URL(string: secret)!,
            NSUnderlyingErrorKey: NSError(domain: "PrivateServer", code: 123456789)
        ]
        await log.record(.refresh, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: fields))
        await log.record(.playbackInterrupted, error: NSError(domain: AVFoundationErrorDomain,
                          code: AVError.decoderNotFound.rawValue, userInfo: fields), engine: .avPlayer)
        await log.record(.detail, error: NSError(domain: "PrivateServer", code: 123456789, userInfo: fields))
        await log.record(.login, error: NSError(domain: NSURLErrorDomain, code: 123456789, userInfo: fields))
        await log.record(.trackSelection, error: LocalPlaybackError.decodingFailed(123456789))
        await log.record(.subtitle, error: MediaServerError.httpStatus(123456789))
        await log.record(.storage, error: ApplicationPersistenceError.saveFailed)
        await log.record(.episode, error: MediaServerError.certificate(.certificateExpired))
        let lines = try await log.lines()
        XCTAssertEqual(lines.count, 8)
        let text = lines.joined(separator: "\n")
        XCTAssertTrue(text.contains("URL -1001"))
        XCTAssertTrue(text.contains("AV \(AVError.decoderNotFound.rawValue)"))
        XCTAssertTrue(text.contains("UNKNOWN"))
        XCTAssertTrue(text.contains("STORAGE"))
        XCTAssertTrue(text.contains("TLS"))
        let bytes = try String(contentsOf: file, encoding: .utf8)
        for secret in ["PrivateServer", "123456789", "fixture.invalid", "CONFIDENTIAL", "PrivateFilm", "USER-HOME", "media.mkv"] {
            XCTAssertFalse(bytes.contains(secret), "Unexpected persisted field")
            XCTAssertFalse(text.contains(secret), "Unexpected exported field")
        }
    }

    func testEveryEventHasAReadableStageAndKnownErrorsRemainActionable() async throws {
        let log = SeatErrorLog(directory: nil)
        let cases: [(SeatErrorLog.Event, any Error, String)] = [
            (.playbackStart, LocalPlaybackError.decodingFailed(-12), "MPV -12"),
            (.playbackInterrupted, PlaybackRelayError.failedToStart, "RELAY"),
            (.progressStart, MediaServerError.httpStatus(403), "HTTP 403"),
            (.progressWrite, MediaServerError.network, "NETWORK"),
            (.progressStop, MediaServerError.reportingUncertain, "PROGRESS"),
            (.trackSelection, LocalPlaybackError.invalidTrack, "TRACK"),
            (.seek, LocalPlaybackError.timeout, "TIMEOUT"),
            (.subtitle, MediaServerError.subtitleTooLarge, "SUBTITLE"),
            (.episode, MediaServerError.directPlayUnavailable, "FORMAT"),
            (.playbackPreparation, MediaServerError.invalidAddress, "ADDRESS"),
            (.refresh, URLError(.networkConnectionLost), "URL -1005"),
            (.detail, MediaServerError.httpStatus(404), "HTTP 404"),
            (.storage, CredentialStoreError.saveFailed, "STORAGE"),
            (.login, PlexAccountError.denied, "AUTH")
        ]
        XCTAssertEqual(Set(cases.map(\.0)), Set(SeatErrorLog.Event.allCases))
        for (event, error, _) in cases { await log.record(event, error: error) }
        let lines = try await log.lines()
        XCTAssertEqual(lines.count, cases.count)
        for ((event, _, code), line) in zip(cases.reversed(), lines) {
            XCTAssertTrue(line.contains("\(event.title)  \(code) · "), line)
        }
    }

    func testNormalCancellationAndSupersededPlaybackAreSilent() async throws {
        let log = SeatErrorLog(directory: profile)
        let cancelled: [any Error] = [
            CancellationError(), URLError(.cancelled), URLError(.userCancelledAuthentication),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled), CocoaError(.userCancelled),
            LocalPlaybackError.closed, LocalPlaybackError.superseded, PlaybackRelayError.stopped,
            NSError(domain: AVFoundationErrorDomain, code: AVError.operationCancelled.rawValue)
        ]
        for error in cancelled { await log.record(.playbackStart, error: error) }
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await log.record(.playbackPreparation, error: MediaServerError.network)
        }
        await cancelledTask.value
        let lines = try await log.lines()
        XCTAssertTrue(lines.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testRecordAndClearPublishOnMainThread() async throws {
        let log = SeatErrorLog(directory: profile)
        let changes = expectation(description: "Record and clear are both observable")
        changes.expectedFulfillmentCount = 2
        let token = NotificationCenter.default.addObserver(forName: .seatErrorLogDidChange, object: nil, queue: nil) { note in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertNil(note.object)
            XCTAssertNil(note.userInfo)
            changes.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }
        await log.record(.storage)
        try await log.clear()
        await fulfillment(of: [changes], timeout: 2)
    }

    func testConcurrentInstancesKeepAllRowsUpToLimitAndRotateOldest() async throws {
        let stores = [SeatErrorLog(directory: profile), SeatErrorLog(directory: profile)]
        let count = SeatErrorLog.maximumEntries
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                group.addTask {
                    await stores[index % 2].record(.detail, error: MediaServerError.httpStatus(400 + index))
                }
            }
        }
        let lines = try await stores[0].lines()
        XCTAssertEqual(lines.count, count)
        for index in 0..<count {
            XCTAssertEqual(lines.filter { $0.contains("HTTP \(400 + index) ·") }.count, 1)
        }
        let oldest = try XCTUnwrap(lines.last)
        await stores[1].record(.progressStop, error: MediaServerError.reportingUncertain)
        let rotated = try await stores[0].lines()
        XCTAssertEqual(rotated.count, count)
        XCTAssertFalse(rotated.contains(oldest))
        XCTAssertTrue(try XCTUnwrap(rotated.first).contains("结束同步进度"))
        XCTAssertLessThan(try Data(contentsOf: file).count, SeatErrorLog.maximumBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [file.lastPathComponent])
    }

    func testExpiredFutureAndInjectedFieldsAreExcludedFromVisibleAndRewrittenRows() async throws {
        let epoch = Date(timeIntervalSince1970: 1_800_000_000)
        let log = SeatErrorLog(directory: profile, now: { epoch })
        await log.record(.playbackPreparation, error: MediaServerError.httpStatus(404))
        var entry = try XCTUnwrap(try storedRows().first)
        entry["untrusted"] = "token=DO-NOT-DISPLAY"
        var future = entry
        future["time"] = Int64.max
        var expired = entry
        expired["time"] = Int64.min
        var injectedVersion = entry
        injectedVersion["version"] = [192, 168, 1, 99]
        var injectedCode = entry
        injectedCode["cause"] = ["http": ["_0": 123456789]]
        try writeJSON([future, expired, injectedCode, injectedVersion, entry])
        let lines = try await log.lines()
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(try XCTUnwrap(lines.first).contains("HTTP 404"))
        XCTAssertFalse(lines.joined().contains("DO-NOT-DISPLAY"))
        XCTAssertFalse(lines.joined().contains("123456789"))
        XCTAssertEqual(try storedRows().count, 1)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("DO-NOT-DISPLAY"))
        let later = SeatErrorLog(directory: profile, now: {
            epoch.addingTimeInterval(Double(SeatErrorLog.retentionSeconds + 1))
        })
        let stale = try await later.lines()
        XCTAssertTrue(stale.isEmpty)
        XCTAssertTrue(try storedRows().isEmpty)
    }

    func testMalformedAndOversizedLogsNeverExposeRawTextAndRecoverOnNextError() async throws {
        let log = SeatErrorLog(directory: profile)
        await log.record(.detail)
        var row = try XCTUnwrap(try storedRows().first)
        row["event"] = "https://private.invalid/wrong-event"
        try writeJSON([row])
        await assertUnreadable(log)
        await log.record(.seek, error: LocalPlaybackError.timeout)
        let recovered = try await log.lines()
        XCTAssertEqual(recovered.count, 1)
        XCTAssertTrue(try XCTUnwrap(recovered.first).contains("TIMEOUT"))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(SeatErrorLog.maximumBytes + 1))
        try handle.close()
        await assertUnreadable(log)
        await log.record(.refresh, error: MediaServerError.invalidResponse)
        let safe = try await log.lines()
        XCTAssertEqual(safe.count, 1)
        XCTAssertTrue(try XCTUnwrap(safe.first).contains("RESPONSE"))
    }

    func testSymlinkedProfileDirectoryAncestorAndLogFileCannotEscape() async throws {
        let fm = FileManager.default
        let target = root.appendingPathComponent("target", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: target)
        await assertBlocked(SeatErrorLog(directory: alias.appendingPathComponent("SeatSix")))
        await assertBlocked(SeatErrorLog(directory: alias))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
        try fm.createDirectory(at: profile, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createSymbolicLink(at: folder, withDestinationURL: target)
        let log = SeatErrorLog(directory: profile)
        await assertBlocked(log)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
        try fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let outside = target.appendingPathComponent("unrelated")
        let marker = Data("do not touch".utf8)
        try marker.write(to: outside)
        XCTAssertEqual(chmod(outside.path, 0o600), 0)
        try fm.createSymbolicLink(at: file, withDestinationURL: outside)
        await assertBlocked(log)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: file.path), outside.path)
        XCTAssertEqual(try Data(contentsOf: outside), marker)
    }

    func testUnsafeModesHardLinksAndPipesAreRejectedWithoutModification() async throws {
        let log = SeatErrorLog(directory: profile)
        await log.record(.detail)
        let original = try Data(contentsOf: file)
        XCTAssertEqual(chmod(folder.path, 0o755), 0)
        await assertBlocked(log)
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        await assertBlocked(log)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        let other = root.appendingPathComponent("linked")
        try FileManager.default.linkItem(at: file, to: other)
        await assertBlocked(log)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: other), original)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        await assertBlocked(log)
        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFIFO)
    }

    func testExtendedACLIsRejectedEvenWhenPOSIXPermissionsArePrivate() async throws {
        let log = SeatErrorLog(directory: profile)
        await log.record(.playbackStart)
        let original = try Data(contentsOf: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", "everyone allow read,readattr,readextattr,readsecurity", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try mode(file), 0o600)
        await assertBlocked(log)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    private func storedRows() throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
    }

    private func writeJSON(_ rows: [[String: Any]]) throws {
        try JSONSerialization.data(withJSONObject: rows).write(to: file)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
    }

    private func assertUnreadable(_ log: SeatErrorLog, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await log.lines()
            XCTFail("Expected a protected read failure", file: file, line: line)
        } catch {}
    }

    private func assertBlocked(_ log: SeatErrorLog, file: StaticString = #filePath, line: UInt = #line) async {
        await assertUnreadable(log, file: file, line: line)
        await log.record(.refresh)
        do {
            try await log.clear()
            XCTFail("Unsafe clear must fail", file: file, line: line)
        } catch {}
    }
}
