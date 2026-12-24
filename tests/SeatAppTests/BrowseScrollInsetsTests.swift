import AppKit
import XCTest
@testable import SeatApp

final class BrowseScrollInsetsTests: XCTestCase {
    private final class Document: NSView {
        var onLayout: (() -> Void)?
        override var isFlipped: Bool { true }
        override func layout() {
            super.layout()
            let callback = onLayout
            onLayout = nil
            callback?()
        }
    }

    @MainActor
    private final class Page {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let probe = BrowseScrollRestoration.Probe(frame: .zero)
        let memory = BrowseScrollMemory()
        let coordinator = BrowseScrollRestoration.Coordinator()
        var clip: NSClipView { scroll.contentView }

        init(top: CGFloat, bottom: CGFloat = 0, height: CGFloat = 1500) {
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
            let document = Document(frame: NSRect(x: 0, y: 0, width: 400, height: height))
            document.addSubview(probe)
            scroll.documentView = document
            scroll.layoutSubtreeIfNeeded()
            coordinator.attach(probe)
        }

        func show(_ scope: String, provisional: String? = nil, ready: Bool = true) async {
            coordinator.configure(memory: memory, scope: scope, provisionalScope: provisional,
                                  ready: { ready }, visible: { true })
            // Drain the coordinator's queued restore after the simulated SwiftUI update.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        func move(to y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
        }
    }

    @MainActor
    func testNewAndSavedPagesUseNativeClipLimitsIncludingToolbarAndBottomInset() async throws {
        _ = NSApplication.shared
        for top: CGFloat in [0, 52] {
            let page = Page(top: top, bottom: 12)
            let bounds = page.clip.bounds
            let first = page.clip.constrainBoundsRect(bounds.offsetBy(dx: 0, dy: -2000)).minY
            let last = page.clip.constrainBoundsRect(bounds.offsetBy(dx: 0, dy: 2000)).minY
            XCTAssertEqual(first, -top)
            page.move(to: 120)
            await page.show("new")
            XCTAssertEqual(page.clip.bounds.minY, first)

            for y in [first, first + 18, first + 420, last] {
                page.move(to: 140)
                page.move(to: y)
                XCTAssertEqual(try XCTUnwrap(page.memory.position(for: "new")), y - first)
                await page.show("another")
                XCTAssertEqual(page.clip.bounds.minY, first)
                await page.show("new")
                XCTAssertEqual(page.clip.bounds.minY, y)
            }
        }
    }

    @MainActor
    func testTopRestoreChecksPendingClipLayoutWithoutRepositioningALaterGesture() async throws {
        _ = NSApplication.shared
        for top: CGFloat in [0, 52] {
            let page = Page(top: top)
            let document = try XCTUnwrap(page.scroll.documentView as? Document)
            page.move(to: -top)
            let next = 52 - top
            document.onLayout = {
                page.scroll.contentInsets = NSEdgeInsets(top: next, left: 0, bottom: 0, right: 0)
                page.move(to: 120)
            }
            document.needsLayout = true
            await page.show("destination")
            XCTAssertNil(document.onLayout)
            XCTAssertEqual(page.clip.bounds.minY, -next)
            page.move(to: 86 - next)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: page.scroll)
            await page.show("destination")
            XCTAssertEqual(page.clip.bounds.minY, 86 - next)
            XCTAssertEqual(page.memory.position(for: "destination"), 86)
        }
    }

    @MainActor
    func testLayoutDuringTopRestorePreservesNewRevealAndScopeRequests() async throws {
        _ = NSApplication.shared
        for reveal in [true, false] {
            let page = Page(top: 52)
            let document = try XCTUnwrap(page.scroll.documentView as? Document)
            page.probe.setFrameOrigin(NSPoint(x: 0, y: 320))
            page.move(to: -52)
            page.memory.record(432, for: "saved")
            document.onLayout = {
                if reveal {
                    page.coordinator.revealTop(of: page.probe, request: 1, inset: 52)
                } else {
                    page.coordinator.configure(memory: page.memory, scope: "saved", provisionalScope: nil,
                                               ready: { true }, visible: { true })
                }
            }
            document.needsLayout = true
            await page.show("initial")
            XCTAssertNil(document.onLayout)
            // Drain any follow-up the synchronous layout requested.
            await page.show(reveal ? "initial" : "saved")
            XCTAssertEqual(page.clip.bounds.minY, (reveal ? 320 : 432) - 52)
        }
    }

    @MainActor
    func testLiveGestureBeforeLibraryDiscoverySurvivesInsetChange() async throws {
        _ = NSApplication.shared
        let page = Page(top: 52)
        await page.show("pending", ready: false)
        page.move(to: -32)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: page.scroll)
        page.scroll.contentInsets = NSEdgeInsets(top: 36, left: 0, bottom: 0, right: 0)
        page.scroll.layoutSubtreeIfNeeded()
        await page.show("resolved", provisional: "pending")
        XCTAssertEqual(try XCTUnwrap(page.memory.position(for: "resolved")), 20)
        XCTAssertEqual(page.clip.bounds.minY, -16)
    }

    @MainActor
    func testRevealAccountsForToolbarOnlyOnceAndClampsShortDocuments() async throws {
        _ = NSApplication.shared
        for top: CGFloat in [0, 52] {
            let page = Page(top: top)
            page.probe.setFrameOrigin(NSPoint(x: 0, y: 320))
            await page.show("detail")
            page.coordinator.revealTop(of: page.probe, request: 1, inset: 52)
            await page.show("detail")
            XCTAssertEqual(page.clip.bounds.minY, 320 - 52)
            XCTAssertEqual(try XCTUnwrap(page.memory.position(for: "detail")), 320 - 52 + top)

            let short = Page(top: top, height: 100)
            await short.show("short")
            short.coordinator.revealTop(of: short.probe, request: 1, inset: 52)
            await short.show("short")
            XCTAssertEqual(short.clip.bounds.minY, -top)
        }
    }
}
