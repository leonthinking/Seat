import Foundation
import XCTest
import SeatCore
@testable import SeatApp

@MainActor
final class AboutSettingsTests: XCTestCase {
    func testProjectLinksUseSeatAndNeverAttachPrivateContext() throws {
        XCTAssertEqual(SettingsPage.availablePages.last, .about)
        XCTAssertEqual(SettingsPage.about.title, "关于")
        #if DEBUG
        XCTAssertEqual(AboutSettings.buildType, "Debug")
        #else
        XCTAssertEqual(AboutSettings.buildType, "Release")
        #endif
        let seat = "https://github.com/leonthinking/Seat"
        XCTAssertEqual(SeatProject.repository.absoluteString, seat)
        XCTAssertEqual(SeatProject.license.absoluteString, "\(seat)/blob/HEAD/LICENSE")
        XCTAssertEqual(SeatProject.release(tag: "v1.2.3").absoluteString, "\(seat)/releases/tag/v1.2.3")
        for (url, prefix) in [(SeatProject.featureRequest, "[需求]"), (SeatProject.bugReport, "[Bug]")] {
            var parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let items = try XCTUnwrap(parts.queryItems)
            parts.query = nil
            XCTAssertEqual(parts.url?.absoluteString, "\(seat)/issues/new")
            XCTAssertEqual(items.map(\.name), ["title", "body"])
            XCTAssertEqual(items.first?.value, prefix + " ")
            let body = try XCTUnwrap(items.last?.value)
            XCTAssertTrue(body.contains(prefix == "[Bug]" ? "复现步骤" : "使用场景"))
            XCTAssertFalse(body.contains("://"))
            XCTAssertFalse(body.contains(SeatVersion.current))
        }
    }

    func testUpdateComparesThreeNumericComponentsAndRejectsUnexpectedTags() {
        func status(_ tag: String, current: String = "0.9.9") -> SeatSoftwareUpdate.Status {
            SeatSoftwareUpdate.compare(release(tag), current: current)
        }
        XCTAssertEqual(status("v0.9.9"), .current)
        XCTAssertEqual(status("v0.8.100"), .current)
        XCTAssertEqual(status("v0.9.10"), .available("v0.9.10"))
        XCTAssertEqual(status("v0.10.0"), .available("v0.10.0"))
        XCTAssertEqual(status("v1.0.0"), .available("v1.0.0"))
        XCTAssertEqual(status("v1.0.0", current: "unknown"), .failed)
        for tag in ["", "1.0.0", "v1.0", "v1..0", "v1.00.0", "v1.-1.0", "v1.0.0.1",
                    "v1.0.0-beta", "v1.0.0/download", "v1.0.0&token=", "v1.0.99999999999999999999999"] {
            XCTAssertEqual(status(tag), .failed, tag)
        }
        for payload in [release("v1.0.0", draft: true), release("v1.0.0", prerelease: true),
                        Data(#"{"tag_name":"v1.0.0"}"#.utf8), Data("not-json".utf8)] {
            XCTAssertEqual(SeatSoftwareUpdate.compare(payload, current: "0.9.9"), .failed)
        }
    }

    func testUpdateOnlyChecksOnRequestAndRejectsConcurrentChecks() async {
        var requests = [URLRequest]()
        weak var active: SeatSoftwareUpdate?
        let check = SeatSoftwareUpdate { request in
            requests.append(request)
            XCTAssertEqual(active?.status, .checking)
            if requests.count == 1 { await active?.check() }
            return (self.release("v\(SeatVersion.current)"), self.response())
        }
        active = check
        XCTAssertEqual(check.status, .idle)
        XCTAssertTrue(requests.isEmpty)
        await check.check()
        #if SEAT_OFFLINE_DEMO
        XCTAssertEqual(check.status, .idle)
        XCTAssertTrue(requests.isEmpty)
        #else
        XCTAssertEqual(check.status, .current)
        XCTAssertEqual(requests.count, 1)
        let request = requests.first
        XCTAssertEqual(request?.httpMethod, "GET")
        XCTAssertEqual(request?.url?.absoluteString, "https://api.github.com/repos/leonthinking/Seat/releases/latest")
        XCTAssertNil(request?.httpBody)
        XCTAssertNil(request?.httpBodyStream)
        XCTAssertEqual(request?.allHTTPHeaderFields, ["Accept": "application/vnd.github+json", "User-Agent": "Seat-macOS"])
        XCTAssertEqual(request?.cachePolicy, .reloadIgnoringLocalCacheData)
        #endif
    }

    #if !SEAT_OFFLINE_DEMO
    func testUpdateIsRetryableAfterTransportHTTPAndUnexpectedOriginFailures() async {
        var attempts = 0
        let check = SeatSoftwareUpdate { _ in
            attempts += 1
            let release = self.release("v\(SeatVersion.current)")
            switch attempts {
            case 1: throw URLError(.timedOut)
            case 2: return (release, self.response(status: 403))
            case 3: return (release, self.response(url: URL(string: "https://wrong.invalid/")!))
            case 4: return (Data(), self.response())
            default: return (release, self.response())
            }
        }
        for _ in 1...4 {
            await check.check()
            XCTAssertEqual(check.status, .failed)
        }
        await check.check()
        XCTAssertEqual(check.status, .current)
        XCTAssertEqual(attempts, 5)
    }
    #endif

    func testEmptyAndUnreadableLogsNeverCopyOrClearAndRefreshRecovers() async {
        var unreadable = true
        var lines: [SeatErrorLog.Row] = []
        let viewer = ErrorLogViewer(read: {
            if unreadable { throw CocoaError(.fileReadNoPermission) }
            return lines
        }, remove: { XCTFail("No readable rows to clear") })
        XCTAssertEqual(viewer.state, .loading)
        await viewer.refresh()
        XCTAssertEqual(viewer.state, .unreadable)
        XCTAssertNil(viewer.report)
        await viewer.clear()
        viewer.copy { _ in XCTFail("Unexpected clipboard write"); return false }
        unreadable = false
        await viewer.refresh()
        XCTAssertEqual(viewer.state, .loaded([]))
        XCTAssertNil(viewer.report)
        await viewer.clear()
        viewer.copy { _ in XCTFail("Unexpected clipboard write"); return false }
        lines = [.init(context: "19:01", issue: "播放  E02"), .init(context: "19:00", issue: "连接  E01")]
        await viewer.refresh()
        XCTAssertEqual(viewer.state, .loaded(lines))
        var copied = ""
        viewer.copy { copied = $0; return true }
        XCTAssertEqual(copied, "19:01  播放  E02\n19:00  连接  E01")
        XCTAssertEqual(viewer.report, copied, "Export and copy must use the same redacted snapshot")
        XCTAssertEqual(viewer.message, "已复制日志")
        viewer.copy { _ in false }
        XCTAssertEqual(viewer.message, "复制失败，请重试")
        unreadable = true
        await viewer.refresh()
        XCTAssertNil(viewer.report)
        XCTAssertNil(viewer.message)
    }

    func testFailedClearPreservesRowsAndNewEntriesArrivingDuringClearAreLoaded() async {
        var lines = [SeatErrorLog.Row(context: "19:01", issue: "已有记录")]
        var refuse = true
        weak var active: ErrorLogViewer?
        let viewer = ErrorLogViewer(read: { lines }, remove: {
            XCTAssertTrue(active?.isClearing == true)
            XCTAssertNil(active?.report)
            if refuse {
                lines.append(.init(context: "19:01", issue: "清空失败期间新增"))
                throw CocoaError(.fileWriteNoPermission)
            }
            lines = [.init(context: "19:02", issue: "清空期间新增")]
            await active?.refresh()
        })
        active = viewer
        await viewer.refresh()
        await viewer.clear()
        XCTAssertEqual(viewer.report, "19:01  已有记录\n19:01  清空失败期间新增")
        XCTAssertEqual(viewer.message, "未能清空日志，请重试")
        XCTAssertFalse(viewer.isClearing)
        refuse = false
        await viewer.clear()
        XCTAssertEqual(viewer.report, "19:02  清空期间新增")
        XCTAssertNil(viewer.message)
        XCTAssertFalse(viewer.isClearing)
    }

    func testDelayedReadCannotReplaceNewerRowsOrResurrectClearedLogs() async {
        var lines = [SeatErrorLog.Row(context: "19:00", issue: "旧记录")]
        var interleave: (() async -> Void)?
        let viewer = ErrorLogViewer(read: {
            let snapshot = lines
            let pending = interleave
            interleave = nil
            await pending?()
            return snapshot
        }, remove: { lines.removeAll() })
        await viewer.refresh()
        interleave = { [weak viewer] in
            lines = [.init(context: "19:01", issue: "新记录")]
            await viewer?.refresh()
        }
        await viewer.refresh()
        XCTAssertEqual(viewer.report, "19:01  新记录")
        interleave = { [weak viewer] in await viewer?.clear() }
        await viewer.refresh()
        XCTAssertEqual(viewer.state, .loaded([]))
        XCTAssertNil(viewer.report)
    }

    private func response(url: URL = SeatProject.releaseAPI, status: Int = 200) -> URLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private func release(_ tag: String, draft: Bool = false, prerelease: Bool = false) -> Data {
        Data(#"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(prerelease),"html_url":"https://wrong.invalid/"}"#.utf8)
    }
}
