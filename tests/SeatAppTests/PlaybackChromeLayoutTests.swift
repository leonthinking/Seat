import AppKit
import SwiftUI
import ScreenCaptureKit
import XCTest
import os
import SeatCore
import SeatPlayback
@testable import SeatApp

final class PlaybackChromeLayoutTests: XCTestCase {
    #if !SEATSIX_SYSTEM_PLAYER
    @MainActor
    private func slowStartupOrigin() async throws -> EpisodeOrigin {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi",
                             "-i", "testsrc2=size=320x180:rate=24", "-t", "24", "-c:v", "libx264",
                             "-preset", "ultrafast", "-g", "24", "-b:v", "2M", "-maxrate", "2M",
                             "-bufsize", "2M", "-x264-params", "nal-hrd=cbr", "-movflags", "+faststart", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let origin = try await EpisodeOrigin(media: Data(contentsOf: file))
        origin.serve(.slowStart)
        return origin
    }

    @MainActor
    private func waitForStartup(_ controller: NativePlaybackController) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !controller.isPrebuffering && controller.preparing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let engine = try XCTUnwrap(controller.localEngine)
        XCTAssertNil(controller.errorMessage)
        XCTAssertTrue(controller.isPrebuffering, "Expected a slow, metered direct play. \(engine.snapshot)")
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertLessThan(engine.snapshot.seconds, 0.1)
        XCTAssertFalse(engine.snapshot.statistics?.extended ?? true)
    }

    @MainActor
    func testSlowStartCanBeSkippedInThePlayerWithoutChangingPreferencesOrReportingEarly() async throws {
        let restore = enableAccessibilityTree()
        defer { restore() }
        let origin = try await slowStartupOrigin()
        defer { origin.stop() }
        let item = try await origin.client.item(id: "e2")
        var saves = 0
        let controller = NativePlaybackController(item: item, connection: origin.connection, client: origin.client) {
            _, _ in saves += 1; return true
        }
        let owner = PlaybackWindowController(controller: controller, onClosing: { _ in }, onClose: { _ in })
        let window = try XCTUnwrap(owner.window)
        defer {
            owner.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
            window.delegate = nil
            window.close()
        }
        window.setContentSize(NSSize(width: 520, height: 300))
        showForLayout(window)
        let load = Task { await controller.load(mode: .automatic, mediaSourceID: "version", startTicks: 0) }
        defer { load.cancel() }
        try await waitForStartup(controller)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(saves, 0)
        XCTAssertFalse(origin.requests.contains { $0.contains("/Sessions/Playing") })
        let view = try XCTUnwrap(window.contentView)
        let nodes = snapshot(view)
        XCTAssertEqual(nodes.filter { $0.name == "正在预缓冲" }.count, 1)
        let button = try XCTUnwrap(nodes.first { $0.name == "立即播放" }?.element)
        let buttonFrame = try XCTUnwrap((button as AnyObject).accessibilityFrame?())
        XCTAssertGreaterThan(buttonFrame.width, 40)
        XCTAssertGreaterThan(buttonFrame.height, 15)
        XCTAssertTrue(window.frame.contains(buttonFrame))
        let slider = try XCTUnwrap(nodes.first { $0.name == "播放进度" && $0.role == NSAccessibility.Role.slider.rawValue })
        let timeline = try XCTUnwrap((slider.element as AnyObject).accessibilityFrame?())
        XCTAssertGreaterThan(buttonFrame.minY, timeline.maxY, "The skip button must clear the timeline in a shallow window")
        // The OpenGL surface and its controls live in separate compositor layers.
        // AppKit bitmap caching cannot capture this synthetic window faithfully.
        if #available(macOS 14.4, *),
           let path = ProcessInfo.processInfo.environment["SEATSIX_UI_PREVIEW_DIRECTORY"], path.hasPrefix("/") {
            let windows = try await SCShareableContent.currentProcess.windows
            let own = try XCTUnwrap(windows.first { $0.windowID == window.windowNumber })
            let config = SCStreamConfiguration()
            config.width = Int(own.frame.width * window.backingScaleFactor)
            config.height = Int(own.frame.height * window.backingScaleFactor)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let bitmap = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: own), configuration: config)
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:]))
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent("adaptive-startup.png"))
        }
        let start = ContinuousClock.now
        XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
        await load.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertFalse(controller.preparing || controller.isPrebuffering)
        XCTAssertTrue(controller.interfacePreferences.playbackCache.adaptiveStartup)
        XCTAssertFalse(try XCTUnwrap(controller.localEngine).snapshot.paused)
        origin.serve(.normal)
        let deadline = ContinuousClock.now + .seconds(4)
        while !origin.requests.contains(where: { $0.contains("/Sessions/Playing") }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(origin.requests.contains { $0.contains("/Sessions/Playing") })
        XCTAssertFalse(snapshot(view).contains { $0.name == "立即播放" })
        await controller.stop()
    }

    @MainActor
    func testPrebufferOnlyReleasesAutoplayForTheCurrentUnpausedSession() async throws {
        let origin = try await slowStartupOrigin()
        defer { origin.stop() }
        let item = try await origin.client.item(id: "e2")
        enum Action: CaseIterable { case recover, play, pause, minimize, disable, cancel, stop }
        for action in Action.allCases {
            origin.serve(.slowStart)
            var settings = ApplicationPreferences()
            settings.pauseWhenMinimized = true
            let controller = NativePlaybackController(item: item, connection: origin.connection, client: origin.client,
                                                       applicationPreferences: settings) { _, _ in true }
            let load = Task { await controller.load(mode: .automatic, mediaSourceID: "version", startTicks: 0) }
            defer { load.cancel() }
            try await waitForStartup(controller)
            let engine = try XCTUnwrap(controller.localEngine)
            let start = ContinuousClock.now
            switch action {
            case .recover: origin.serve(.normal)
            case .play: controller.setPlaybackRequested(true)
            case .pause: controller.setPlaybackRequested(false)
            case .minimize: controller.setWindowMiniaturized(true)
            case .disable:
                settings.playbackCache.adaptiveStartup = false
                controller.updateInterfacePreferences(settings)
            case .cancel: load.cancel()
            case .stop: await controller.stop()
            }
            await load.value
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
            XCTAssertFalse(controller.preparing || controller.isPrebuffering)
            XCTAssertNil(controller.errorMessage)
            if action == .minimize { controller.setWindowMiniaturized(false) }
            XCTAssertEqual(engine.snapshot.paused, ![Action.recover, .play, .disable].contains(action), "\(action)")
            await controller.stop()
        }
    }
    #endif

    @MainActor
    func testPlaybackActivityUsesOneUnlabelledSpinnerAndYieldsToErrorsAndRecovery() async throws {
        let restore = enableAccessibilityTree()
        defer { restore() }
        let controller = try makeController()
        let interaction = PlaybackInteractionController()
        let host = NSHostingController(rootView: PlaybackContent(controller: controller, interaction: interaction))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        host.view.frame = NSRect(x: 0, y: 0, width: 960, height: 480)
        defer { window.contentViewController = nil; window.close() }

        func check(_ activity: String?, preserving message: String? = nil, line: UInt = #line) async throws {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let nodes = snapshot(host.view)
            let indicators = nodes.filter { ["AXBusyIndicator", "AXProgressIndicator"].contains($0.role) }
            XCTAssertEqual(indicators.map(\.name), activity.map { [$0] } ?? [], line: line)
            let captions = nodes.filter { $0.role == NSAccessibility.Role.staticText.rawValue }
            XCTAssertFalse(captions.contains { $0.name.hasPrefix("正在") || $0.value.hasPrefix("正在") }, line: line)
            if let message {
                XCTAssertTrue(captions.contains { $0.name == message || $0.value == message }, line: line)
            }
        }

        try await check("正在准备播放")
        controller.preparing = false
        try await check(nil)
        controller.stopping = true
        try await check("正在保存进度")
        controller.errorMessage = "播放中断"
        try await check(nil, preserving: "播放中断")
        controller.stopping = false
        _ = controller.beginEpisodeSwitch()
        try await check("正在切换单集")
        controller.episodeRecoveryChoice = .init(localTicks: 120_000_000, remoteTicks: 400_000_000)
        try await check(nil, preserving: "这集有两个续播位置")
        controller.cancelEpisodeSwitch()
        try await check(nil, preserving: "播放中断")
        controller.errorMessage = nil
        controller.loadingNextEpisode = true
        try await check("正在切换单集")
        controller.autoPlayNextEpisode = false
        try await check(nil)
        XCTAssertFalse(controller.loadingNextEpisode)
        _ = controller.beginEpisodeSwitch()
        try await check("正在切换单集")
        controller.cancelEpisodeSwitch()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.updateBuffering(true)
        try await check("正在缓冲")
        window.setContentSize(NSSize(width: 460, height: 324))
        try await check("正在缓冲")
        controller.updateBuffering(false)
        try await check(nil)
    }

    @MainActor
    func testVideoRemainsUndimmedBesideTitleAndTimelineAtBothDockPositions() async throws {
        let controller = try makeController(type: "Movie")
        let engine = try LocalPlaybackEngine()
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        let interaction = PlaybackInteractionController()
        defer { engine.shutdown() }
        for atTop in [false, true] {
            interaction.controlsAtTop = atTop
            let stage = PlaybackStage(controller: controller, interaction: interaction) { Color.white }
                .frame(width: 1100, height: 320)
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: stage).cgImage))
            // Stay beside the dock and outside the native preview surface.
            // Moving the dock up also exposes the titlebar pixels to the probe.
            let strip = atTop ? 0..<80 : (bitmap.pixelsHigh - 80)..<bitmap.pixelsHigh
            for x in [4, bitmap.pixelsWide - 5] {
                let edge = try strip.map { y in
                    try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)).greenComponent
                }
                XCTAssertGreaterThan(try XCTUnwrap(edge.min()), 0.97, "Unexpected dimming at x = \(x), top = \(atTop)")
            }
        }
    }

    @MainActor
    func testTimelineUsesVideoWidthAndKeepsOneNativeSliderWhenDockReflows() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let controller = try makeController()
        controller.preparing = false
        let interaction = PlaybackInteractionController()
        var frames: [String: CGRect] = [:]
        let root = GeometryReader { size in
            ZStack(alignment: .bottom) {
                LinearGradient(colors: [.blue, .orange], startPoint: .leading, endPoint: .trailing)
                LocalPlaybackControls(controller: controller, interaction: interaction,
                                      availableWidth: size.size.width)
            }
            .preferredColorScheme(.dark)
            .onControlFramesChange { frames = $0 }
        }
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 220),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        for width: CGFloat in [1600, 480, 280, 175, 700, 2560] {
            window.setContentSize(NSSize(width: width, height: 220))
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let sliders = snapshot(host.view).filter { $0.role == NSAccessibility.Role.slider.rawValue }
            let dock = try XCTUnwrap(frames["hud-dock"])
            XCTAssertLessThanOrEqual(dock.width, 860)
            XCTAssertEqual(dock.midX, width / 2, accuracy: 1)
            if width < 250 {
                XCTAssertNil(frames["hud-timeline"])
                XCTAssertTrue(sliders.isEmpty, "Compact transport opens its only timeline inside the popover")
                continue
            }
            let timeline = try XCTUnwrap(frames["hud-timeline"])
            let seek = try XCTUnwrap(frames["hud-seek"])
            XCTAssertEqual(timeline.width, width - 24, accuracy: 1)
            XCTAssertEqual(timeline.midX, width / 2, accuracy: 1)
            XCTAssertTrue(timeline.contains(seek))
            XCTAssertLessThan(timeline.maxY, dock.minY)
            XCTAssertGreaterThan(seek.width, width - 190)
            let expected = width >= 760 ? ["播放进度", "音量"] : ["播放进度"]
            XCTAssertEqual(sliders.map(\.name).sorted(), expected.sorted(), "Exactly one seek control, plus inline volume when wide")
            if width >= 760 {
                XCTAssertLessThanOrEqual(dock.maxY - timeline.minY, 80, "Keep the entire wide control stack compact")
            }
            if width == 1600 || width == 480 {
                try savePreviewIfRequested(host.view, name: "player-timeline-\(Int(width))")
            }
        }
    }

    @MainActor
    func testTimelineDrawsThinPlayedRailAndPlayheadAtNativeSeekPosition() async throws {
        let root = PlaybackTimelineSlider(position: 120, duration: 300, timelinePreview: PlaybackPreviewController(),
                                          canPreviewFrames: { true }, canHover: { true }, preferences: .init(),
                                          pendingPosition: { nil }, preview: { _ in }, seek: { _ in })
            .frame(width: 500, height: 20)
            .background {
                HStack(spacing: 0) {
                    Color.white.frame(width: 80)
                    Color.black
                    Color.white.frame(width: 80)
                }
            }
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        let view = host.view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        try savePreviewIfRequested(view, name: "player-playhead")
        let scale = CGFloat(image.pixelsHigh) / view.bounds.height
        func channel(at x: Int, _ channel: KeyPath<NSColor, CGFloat> = \.redComponent) -> [CGFloat] {
            (0..<image.pixelsHigh).compactMap { y in
                image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?[keyPath: channel]
            }
        }
        let played = channel(at: image.pixelsWide / 4)
        let remaining = channel(at: 3 * image.pixelsWide / 4)
        XCTAssertGreaterThan(try XCTUnwrap(played.max()), 0.85)
        let green = channel(at: image.pixelsWide / 4, \.greenComponent)
        XCTAssertGreaterThan(played[image.pixelsHigh / 2] - green[image.pixelsHigh / 2], 0.6)
        XCTAssertLessThanOrEqual(CGFloat(played.filter { $0 > 0.5 }.count) / scale, 4)
        XCTAssertGreaterThan(try XCTUnwrap(remaining.max()), 0.15)
        XCTAssertLessThan(try XCTUnwrap(remaining.max()), 0.65)
        let markerRegion = (38 * image.pixelsWide / 100)..<(42 * image.pixelsWide / 100)
        let markerHeight = markerRegion.map { x in channel(at: x).filter { $0 > 0.75 }.count }.max()
        XCTAssertGreaterThan(CGFloat(try XCTUnwrap(markerHeight)) / scale, 8,
                             "The 40% playhead must be taller than its rail")
        // Both portions of the rail need a visible edge against white video.
        // A broad shadow behind the slider would also darken unrelated pixels.
        for x in [image.pixelsWide / 10, image.pixelsWide * 9 / 10] {
            let strip = channel(at: x, \.greenComponent)
            XCTAssertLessThan(try XCTUnwrap(strip.min()), 0.8)
            XCTAssertLessThanOrEqual(CGFloat(strip.filter { $0 < 0.95 }.count) / scale, 6)
        }
    }

    @MainActor
    func testPlayerArrowsButtonsAndFocusedSliderShareOneAnimatedSeekMarker() async throws {
        final class PlayerWindow: NSWindow {
            // Exercise the real window handler without stealing the user's input.
            override var isKeyWindow: Bool { true }
            weak var focused: NSResponder?
            override var firstResponder: NSResponder? { focused ?? super.firstResponder }
            override var mouseLocationOutsideOfEventStream: NSPoint { .init(x: 20, y: 180) }
        }
        let restore = enableAccessibilityTree()
        defer { restore() }
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: movie) }
        let media = Process()
        media.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        media.arguments = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
                           "color=c=navy:size=160x90:rate=10", "-t", "240", "-c:v", "libx264",
                           "-preset", "ultrafast", "-g", "10", movie.path]
        try media.run()
        media.waitUntilExit()
        XCTAssertEqual(media.terminationStatus, 0)
        let owner = try makeController(type: "Movie")
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        try await engine.load(url: movie, startSeconds: 60)
        await owner.restorePreferences(engine: engine, mediaSourceID: "fixture", streamURL: movie)
        owner.preparing = false
        owner.sample()
        let input = PlaybackInteractionController()
        let host = NSHostingController(rootView: PlaybackContent(controller: owner, interaction: input)
            .frame(width: 940, height: 490))
        let window = PlayerWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        input.attach(to: window, controller: owner)
        defer { input.detach(); window.contentViewController = nil; window.close() }
        func settle(_ ms: Int) async throws {
            try await Task.sleep(for: .milliseconds(ms))
            host.view.layoutSubtreeIfNeeded()
        }
        func sliderIn(_ view: NSView) -> PlaybackSeekSlider? {
            if let slider = view as? PlaybackSeekSlider { return slider }
            return view.subviews.lazy.compactMap(sliderIn).first
        }
        try await settle(180)
        let slider = try XCTUnwrap(sliderIn(host.view))
        let track = slider.convert(slider.bounds, to: host.view)
        func press(_ name: String) throws {
            let action = try XCTUnwrap(snapshot(host.view).first { $0.name == name && $0.role == "AXButton" })
            XCTAssertTrue((action.element as AnyObject).accessibilityPerformPress?() == true)
        }
        func arrow(_ code: UInt16, repeating: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: repeating, keyCode: code))
            let passed = input.handle(event)
            if window.focused === slider {
                XCTAssertTrue(passed === event)
                if let passed { slider.keyDown(with: passed) }
            } else {
                XCTAssertEqual(passed == nil, !repeating)
            }
        }

        // Measure accent pixels above and below the rail, and white ink inside.
        func marker() throws -> (width: CGFloat, center: CGFloat, white: Int) {
            let image = try XCTUnwrap(slider.bitmapImageRepForCachingDisplay(in: slider.bounds))
            slider.cacheDisplay(in: slider.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / slider.bounds.width
            var left = image.pixelsWide, right = -1, white = 0
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.6 else { continue }
                    if c.redComponent > 0.85 && c.greenComponent > 0.85 && c.blueComponent > 0.85 { white += 1 }
                    if abs(y - image.pixelsHigh / 2) > Int(3 * scale),
                       c.redComponent > 0.7, c.greenComponent < 0.3, c.blueComponent < 0.5 {
                        left = min(left, x)
                        right = max(right, x)
                    }
                }
            }
            XCTAssertGreaterThan(right, left)
            return (CGFloat(right - left + 1) / scale, CGFloat(right + left + 1) / (2 * scale), white)
        }
        func checkMorph(_ name: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(210))
            repeat {
                try await settle(20)
                let width = try marker().width
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    if name == "opening" { XCTAssertGreaterThan(width, 38) }
                    else { XCTAssertLessThan(width, 15) }
                    return
                }
                if (15...37).contains(width) {
                    try savePreviewIfRequested(slider, name: "player-seek-" + name)
                    return
                }
            } while .now < deadline
            XCTFail("No intermediate playhead size while \(name)")
        }
        let dot = try marker()
        XCTAssertLessThan(dot.width, 15)
        input.setPointerOutside(true)
        try arrow(124)
        XCTAssertEqual(owner.manualSeekTarget, 70)
        try arrow(124)
        XCTAssertEqual(owner.manualSeekTarget, 80)
        XCTAssertEqual(owner.seekFeedback?.label, "+20")
        try await checkMorph("opening")
        XCTAssertTrue(input.controlsVisible)
        input.setPointerOutside(false)
        try await settle(180)
        let plus20 = try marker()
        XCTAssertGreaterThan(plus20.width, 38)
        XCTAssertGreaterThan(plus20.white, 6)
        XCTAssertEqual(plus20.center, try XCTUnwrap(slider.cell as? NSSliderCell).knobRect(flipped: slider.isFlipped).midX, accuracy: 2)
        try savePreviewIfRequested(slider, name: "player-seek-20")
        try press("后退 10 秒")
        XCTAssertEqual(owner.seekFeedback?.label, "+10")
        try press("前进 10 秒")
        try press("前进 10 秒")
        window.focused = slider
        try arrow(124, repeating: true)
        XCTAssertEqual(owner.seekFeedback?.label, "+30")
        for _ in 0..<3 { try arrow(124) }
        XCTAssertEqual(owner.seekFeedback?.label, "+60")
        XCTAssertEqual(owner.manualSeekTarget, 120)
        try await settle(250)
        XCTAssertNil(owner.manualSeekTarget)
        XCTAssertEqual(owner.seekFeedback?.label, "+60")
        let plus60 = try marker()
        XCTAssertGreaterThan(plus60.center, plus20.center)
        XCTAssertEqual(plus60.center, try XCTUnwrap(slider.cell as? NSSliderCell).knobRect(flipped: slider.isFlipped).midX, accuracy: 2)
        try savePreviewIfRequested(slider, name: "player-seek-60")
        let expiry = try XCTUnwrap(owner.seekFeedback?.deadline)
        try await Task.sleep(until: expiry.advanced(by: .milliseconds(-100)), clock: .continuous)
        XCTAssertEqual(owner.seekFeedback?.label, "+60", "The first press must not clear the latest one")
        try await Task.sleep(until: expiry, clock: .continuous)
        try await checkMorph("closing")
        try await settle(180)
        XCTAssertNil(owner.seekFeedback)
        XCTAssertEqual(try marker().width, dot.width, accuracy: 2)
        XCTAssertEqual(slider.convert(slider.bounds, to: host.view), track)
        try savePreviewIfRequested(slider, name: "player-seek-closed")
        for _ in 0..<3 { try arrow(123) }
        XCTAssertEqual(owner.seekFeedback?.label, "−30")
        try await settle(210)
        try savePreviewIfRequested(slider, name: "player-seek-back")
        engine.play()
        try await settle(210)
        engine.pause()
        owner.sample()
        XCTAssertGreaterThan(owner.elapsedSeconds, 90)
        try arrow(124)
        XCTAssertEqual(owner.seekFeedback?.label, "−20", "Playback time must not contribute to the total")
        slider.trackDrag {
            XCTAssertNil(owner.seekFeedback)
            slider.doubleValue = 2
            slider.valueChanged()
        }
        XCTAssertNil(owner.seekFeedback)
        var preferences = owner.interfacePreferences
        preferences.seekForwardSeconds = 60
        preferences.seekBackwardSeconds = 5
        owner.updateInterfacePreferences(preferences)
        try arrow(123)
        XCTAssertEqual(owner.seekFeedback?.label, "−2")
        try await settle(220)
        let start = try marker()
        XCTAssertGreaterThan(start.width, 38)
        XCTAssertLessThan(start.center, 28)
        XCTAssertGreaterThan(start.white, 6)
        try savePreviewIfRequested(slider, name: "player-seek-start")
        try arrow(124)
        XCTAssertEqual(owner.seekFeedback?.label, "+58")
        try arrow(123)
        XCTAssertEqual(owner.seekFeedback?.label, "+53")
        owner.requestSeek(to: 237)
        XCTAssertNil(owner.seekFeedback)
        try arrow(124)
        XCTAssertEqual(owner.seekFeedback?.label, "+2.5")
        try await settle(230)
        let end = try marker()
        XCTAssertGreaterThan(end.width, 38)
        XCTAssertGreaterThan(end.center, slider.bounds.width - 30)
        XCTAssertGreaterThan(end.white, 6)
        try savePreviewIfRequested(slider, name: "player-seek-end")
        await owner.stop()
        XCTAssertNil(owner.seekFeedback)
    }

    @MainActor
    func testChapterMenuFollowsAvailableWidthAndClearsWhenTheMovieChanges() async throws {
        let restore = enableAccessibilityTree()
        defer { restore() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadata = directory.appendingPathComponent("chapters.txt")
        try """
        ;FFMETADATA1
        [CHAPTER]
        TIMEBASE=1/1000
        START=0
        END=2000
        title=Opening
        [CHAPTER]
        TIMEBASE=1/1000
        START=2000
        END=4000
        title=Finale
        """.write(to: metadata, atomically: true, encoding: .utf8)
        let movie = directory.appendingPathComponent("with-chapters.mp4")
        let plain = directory.appendingPathComponent("without-chapters.mp4")
        let media = Process()
        media.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        media.arguments = ["ffmpeg", "-hide_banner", "-loglevel", "error",
                           "-f", "lavfi", "-i", "color=c=navy:size=160x90:rate=24", "-i", metadata.path,
                           "-t", "4", "-c:v", "libx264", "-map", "0:v", "-map_chapters", "1", movie.path,
                           "-t", "4", "-c:v", "libx264", "-map", "0:v", "-map_chapters", "-1", plain.path]
        try media.run()
        media.waitUntilExit()
        XCTAssertEqual(media.terminationStatus, 0)

        let controller = try makeController()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        try await engine.load(url: movie)
        XCTAssertEqual(engine.snapshot.chapters.map(\.start), [0, 2])
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        controller.sample()
        let interaction = PlaybackInteractionController()
        var frames: [String: CGRect] = [:]
        let root = GeometryReader { size in
            LocalPlaybackControls(controller: controller, interaction: interaction, availableWidth: size.size.width)
                .onControlFramesChange { frames = $0 }
        }
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 220),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        func verify(width: CGFloat, placement: LocalPlaybackControls.ChapterPlacement,
                    volumeAtEnd: Bool = false) async throws {
            window.setContentSize(NSSize(width: width, height: 220))
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let controls = LocalPlaybackControls(controller: controller, interaction: interaction, availableWidth: width)
            XCTAssertEqual(controls.chapterPlacement, placement)
            let menuNames = snapshot(host.view).filter { ["AXMenuButton", "AXPopUpButton"].contains($0.role) }.map(\.name)
            XCTAssertEqual(menuNames.filter { $0 == "章节" }.count, placement == .toolbar ? 1 : 0)
            XCTAssertEqual(menuNames.filter { $0 == "更多播放选项" }.count, 1)
            let transport = try XCTUnwrap(frames["hud-transport"])
            XCTAssertEqual(transport.midX, width / 2, accuracy: 1)
            if placement == .toolbar {
                let chapter = try XCTUnwrap(frames["hud-chapters"])
                XCTAssertGreaterThanOrEqual(chapter.width, 32)
                XCTAssertEqual(chapter.midY, transport.midY, accuracy: 1)
                if volumeAtEnd {
                    XCTAssertLessThan(chapter.maxX, transport.minX)
                    XCTAssertGreaterThan(try XCTUnwrap(frames["字幕"]).minX, transport.maxX)
                    XCTAssertEqual(frames["hud-volume-slider"] != nil, width >= 840)
                } else {
                    XCTAssertGreaterThan(chapter.minX, transport.maxX)
                    XCTAssertLessThan(chapter.maxX, try XCTUnwrap(frames["字幕"]).minX)
                }
            } else {
                XCTAssertNil(frames["hud-chapters"])
            }
        }
        try await verify(width: 1200, placement: .toolbar)
        try await verify(width: 480, placement: .settings)
        try await verify(width: 800, placement: .toolbar)
        var preferences = controller.interfacePreferences
        preferences.controlLayout = .init(order: [.fullScreen, .rate, .subtitles, .audio, .volume])
        controller.updateInterfacePreferences(preferences)
        for width: CGFloat in [800, 839, 840, 1200] {
            try await verify(width: width, placement: .toolbar, volumeAtEnd: true)
        }
        try await engine.load(url: plain)
        controller.sample()
        XCTAssertTrue(engine.snapshot.chapters.isEmpty)
        try await verify(width: 800, placement: .hidden)
    }

    @MainActor
    func testTransportIsCenteredIndependentlyOfUnequalSideGroups() async throws {
        let controller = try makeController()
        // Stacked controls, one row, the inline volume boundary and a capped dock.
        for width: CGFloat in [280, 320, 500, 700, 759, 760, 2560] {
            var frames: [String: CGRect] = [:]
            let root = LocalPlaybackControls(controller: controller, interaction: PlaybackInteractionController(), availableWidth: width)
                .frame(width: width, height: 220)
                .onControlFramesChange { frames = $0 }
            let host = NSHostingController(rootView: root)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 220),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            defer { window.contentViewController = nil; window.close() }
            for _ in 0..<3 {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let transport = try XCTUnwrap(frames["hud-transport"])
            let leading = try XCTUnwrap(frames["hud-leading"])
            let trailing = try XCTUnwrap(frames["hud-trailing"])
            XCTAssertEqual(transport.midX, width / 2, accuracy: 1)
            let dock = try XCTUnwrap(frames["hud-dock"])
            XCTAssertEqual(dock.midX, width / 2, accuracy: 1)
            XCTAssertLessThanOrEqual(dock.width, 860)
            if width >= 760 {
                let volume = try XCTUnwrap(frames["hud-volume-slider"])
                XCTAssertTrue(dock.contains(volume))
                XCTAssertLessThan(volume.maxX, transport.minX)
                XCTAssertLessThanOrEqual(dock.height, 80, "Keep the wide Mac controls clear of the picture")
            } else {
                XCTAssertNil(frames["hud-volume-slider"], "A compact player uses the volume popover")
            }
            XCTAssertTrue(dock.contains(leading) && dock.contains(trailing) && dock.contains(transport))
            XCTAssertGreaterThanOrEqual(dock.minX, 0)
            XCTAssertLessThanOrEqual(dock.maxX, width)
            XCTAssertFalse(leading.intersects(trailing), "Side controls overlap at width \(width)")
            if width >= 320 {
                XCTAssertEqual(leading.midY, trailing.midY, accuracy: 1, "The compact track labels keep utility controls on one row")
            }
            if width >= 700 {
                XCTAssertEqual(leading.midY, transport.midY, accuracy: 1)
                XCTAssertLessThan(leading.maxX, transport.minX)
                XCTAssertGreaterThan(trailing.minX, transport.maxX)
            } else {
                XCTAssertLessThan(transport.maxY, leading.minY)
                XCTAssertLessThan(transport.maxY, trailing.minY)
            }
            for title in ["音量", "播放速度", "字幕", "音轨", "更多播放选项", "进入全屏",
                          "播放", "上一集", "下一集", PlaybackSeekDirection.forward.label(in: controller.interfacePreferences),
                          PlaybackSeekDirection.backward.label(in: controller.interfacePreferences)] {
                let action = try XCTUnwrap(frames[title])
                XCTAssertTrue(dock.contains(action), "\(title) extends beyond the dock at width \(width)")
            }
        }
    }

    @MainActor
    func testMovingVolumeBesideBothTrackMenusNeverAddsARowWhenWideningTheWindow() async throws {
        let controller = try makeController()
        var preferences = controller.interfacePreferences
        preferences.controlLayout = .init(order: [.fullScreen, .rate, .subtitles, .audio, .volume])
        controller.updateInterfacePreferences(preferences)
        for width: CGFloat in [759, 760, 839, 840, 1600] {
            var frames: [String: CGRect] = [:]
            let root = LocalPlaybackControls(controller: controller, interaction: PlaybackInteractionController(),
                                             availableWidth: width)
                .frame(width: width, height: 220)
                .onControlFramesChange { frames = $0 }
            let host = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            defer { window.contentViewController = nil; window.close() }
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(75))
            let dock = try XCTUnwrap(frames["hud-dock"])
            let transport = try XCTUnwrap(frames["hud-transport"])
            let trailing = try XCTUnwrap(frames["hud-trailing"])
            XCTAssertEqual(trailing.midY, transport.midY, accuracy: 1, "Width \(width)")
            XCTAssertFalse(trailing.intersects(transport))
            XCTAssertTrue(dock.contains(trailing))
            XCTAssertLessThanOrEqual(dock.height, 80, "Width \(width)")
            XCTAssertEqual(frames["hud-volume-slider"] != nil, width >= 840)
        }
    }

    @MainActor
    func testWideningTheDockReleasesTheVolumePopoverAndRestoresKeyboardCommands() async throws {
        final class PlayerWindow: NSWindow {
            override var isKeyWindow: Bool { true }
            // Model a pointer inside the player while its width changes,
            // regardless of where the test runner's physical mouse is.
            override var mouseLocationOutsideOfEventStream: NSPoint { NSPoint(x: 320, y: 180) }
        }
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let controller = try makeController()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        let interaction = PlaybackInteractionController()
        let host = NSHostingController(rootView: PlaybackContent(controller: controller, interaction: interaction))
        host.sizingOptions = []
        let window = PlayerWindow(contentRect: NSRect(x: 40, y: 100, width: 759, height: 480),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        interaction.attach(to: window, controller: controller)
        defer { interaction.detach(); window.contentViewController = nil; window.close() }
        showForLayout(window)
        window.setContentSize(NSSize(width: 759, height: 480))
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(130))
        let nodes = snapshot(host.view)
        let volume = try XCTUnwrap(nodes.first { $0.role == "AXButton" && $0.name == "音量" },
                                   "\(host.view.bounds) \(nodes.map { $0.role + $0.name })")
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        XCTAssertTrue((volume.element as AnyObject).accessibilityPerformPress?() == true)
        let open = try await popoverNodes(after: before, containing: "音量")
        XCTAssertEqual(open.filter { $0.name == "音量" && $0.role == "AXSlider" }.count, 1)
        XCTAssertFalse(interaction.menuTarget(for: controller).allows(.mute))
        window.setContentSize(NSSize(width: 760, height: 480))
        host.view.layoutSubtreeIfNeeded()
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(25))
            let sliders = snapshot(host.view).filter { $0.name == "音量" && $0.role == "AXSlider" }
            if sliders.count == 1 && NSApp.windows.allSatisfy({ !$0.isVisible || before.contains(ObjectIdentifier($0)) }) {
                XCTAssertTrue(interaction.menuTarget(for: controller).allows(.mute))
                window.setContentSize(NSSize(width: 759, height: 480))
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertTrue(NSApp.windows.allSatisfy { !$0.isVisible || before.contains(ObjectIdentifier($0)) },
                              "The previous volume panel must not open again")
                return
            }
        }
        XCTFail("The inline slider must replace the volume popover when the player grows")
    }

    @MainActor
    func testMenuCanEditACompactDockEvenWhenEveryOptionalButtonIsHidden() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let controller = try makeController()
        controller.preparing = false
        var preferences = controller.interfacePreferences
        preferences.controlLayout.hidden = Set(PlaybackControlLayout.Item.allCases)
        controller.updateInterfacePreferences(preferences)
        let interaction = PlaybackInteractionController()
        let root = LocalPlaybackControls(controller: controller, interaction: interaction, availableWidth: 175)
            .frame(width: 175, height: 180)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        showForLayout(window)
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        XCTAssertFalse(snapshot(host.view).contains { $0.name == "字幕" })
        interaction.commandPanel = .layout
        let panel = try await popoverNodes(after: before, containing: "完成")
        XCTAssertTrue(panel.contains { $0.name == "显示字幕" && $0.role == "AXCheckBox" })
        let done = try XCTUnwrap(panel.first { $0.name == "完成" && $0.role == "AXButton" })
        XCTAssertTrue((done.element as AnyObject).accessibilityPerformPress?() == true)
        for _ in 0..<40 where interaction.commandPanel != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(interaction.commandPanel)
        XCTAssertTrue(interaction.canHoverTimeline)
    }

    @MainActor
    func testVeryNarrowPlayerKeepsPlaybackAndExpandedControlsReachable() async throws {
        let controller = try makeController()
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        var frames: [String: CGRect] = [:]
        let root = PlaybackContent(controller: controller, interaction: PlaybackInteractionController())
            .onControlFramesChange { frames = $0 }
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 205, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.close() }
        for width: CGFloat in [205, 175, 150, 69] {
            window.setContentSize(NSSize(width: width, height: 360))
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            let dock = try XCTUnwrap(frames["hud-dock"])
            let play = try XCTUnwrap(frames["播放"])
            let more = try XCTUnwrap(frames["更多播放选项"])
            XCTAssertGreaterThanOrEqual(dock.minX, 0)
            XCTAssertLessThanOrEqual(dock.maxX, width)
            XCTAssertTrue(dock.contains(play) && dock.contains(more))
            XCTAssertFalse(play.intersects(more))
            XCTAssertNil(frames["hud-leading"], "Full-width controls should open in the panel at width \(width)")
        }
    }

    @MainActor
    func testPlaybackAndEpisodeControlsFitTheMinimumSupportedWindow() throws {
        _ = NSApplication.shared
        let controller = try makeController()
        let interaction = PlaybackInteractionController()
        let availableWidth = PlaybackWindowGeometry.minimumSize.width - 24
        let episodes = NSHostingView(rootView: PlaybackEpisodeNavigation(controller: controller, interaction: interaction)
            .preferredColorScheme(.dark))

        for interval: Double in [5, 10, 15, 30, 60] {
            var preferences = ApplicationPreferences()
            preferences.seekBackwardSeconds = interval
            preferences.seekForwardSeconds = interval
            preferences.timeDisplay = .remaining
            controller.updateInterfacePreferences(preferences)
            let footer = NSHostingView(rootView: LocalPlaybackControls(controller: controller, interaction: interaction)
                .preferredColorScheme(.dark))
            XCTAssertGreaterThan(footer.fittingSize.width, 0)
            XCTAssertLessThanOrEqual(footer.fittingSize.width, availableWidth,
                                     "All configured transport intervals and remaining time must fit without clipping at the window minimum")
        }
        XCTAssertGreaterThan(episodes.fittingSize.width, 0)
        XCTAssertLessThanOrEqual(episodes.fittingSize.width, availableWidth - 32,
                                 "Episode switching and autoplay share one header without requiring a wider player window")
    }

    @MainActor
    func testMovieAndEpisodeOfferDistinctReachablePlaybackActions() async throws {
        for type in ["Movie", "Episode"] {
            let controller = try makeController(type: type)
            controller.preparing = false
            var actions: [String: CGRect] = [:]
            let root = LocalPlaybackControls(controller: controller, interaction: PlaybackInteractionController())
                .frame(width: 700)
                .onControlFramesChange { actions = $0 }
            let host = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            defer { window.contentViewController = nil; window.close() }
            for _ in 0..<3 {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let back = PlaybackSeekDirection.backward.label(in: controller.interfacePreferences)
            let forward = PlaybackSeekDirection.forward.label(in: controller.interfacePreferences)
            var required = ["音量", "播放速度", back, "播放", forward, "字幕", "音轨", "更多播放选项", "进入全屏"]
            if type == "Episode" { required += ["上一集", "下一集"] }
            else {
                XCTAssertNil(actions["上一集"])
                XCTAssertNil(actions["下一集"])
            }
            for title in required {
                let frame = try XCTUnwrap(actions[title], "Missing \(title) in \(actions.keys.sorted())")
                XCTAssertGreaterThanOrEqual(frame.width, 32, "\(title) must be easy to click")
                XCTAssertGreaterThanOrEqual(frame.height, 32, "\(title) must be easy to click")
            }
            XCTAssertGreaterThan(try XCTUnwrap(actions["播放"]).height, try XCTUnwrap(actions[forward]).height)
        }
    }

    @MainActor
    func testEpisodeOptionsStayReachableAcrossWidthsAndEngines() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        for (type, local) in [("Movie", true), ("Episode", true), ("Movie", false), ("Episode", false)] {
            let controller = try makeController(type: type)
            if local {
                let engine = try LocalPlaybackEngine()
                await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
            }
            controller.preparing = false
            let owner = PlaybackWindowController(controller: controller, onClosing: { _ in }, onClose: { _ in })
            let window = try XCTUnwrap(owner.window)
            defer {
                owner.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
                window.delegate = nil
                window.close()
                controller.localEngine?.shutdown()
            }
            window.minSize = NSSize(width: 1, height: 1)
            showForLayout(window)
            let view = try XCTUnwrap(window.contentView)
            let interaction = try XCTUnwrap(view.trackingAreas.compactMap { $0.owner as? PlaybackInteractionController }.first)
            let engineName = local ? "local" : "system"
            let episodeOptions = ["播放器内选集", "本剧片头片尾设置", "本次自动连播"]
            for width in [1000, 320, 175] {
                window.setContentSize(NSSize(width: width, height: 540))
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
                let prefix = "player-\(engineName)-\(type)-\(width)"
                // Closing the previous popover resamples the real pointer, which
                // may be outside this test window. Re-enter before querying AX.
                interaction.setPointerOutside(true)
                view.layoutSubtreeIfNeeded()
                XCTAssertFalse(interaction.controlsVisible, prefix)
                XCTAssertFalse(snapshot(view).contains { $0.name == "分集控制" || $0.name == "播放器内选集" }, prefix)
                let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved,
                    location: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
                XCTAssertTrue(interaction.handle(move) === move, prefix)
                XCTAssertTrue(interaction.controlsVisible, prefix)
                view.layoutSubtreeIfNeeded()
                let nodes = snapshot(view)
                try savePreviewIfRequested(view, name: prefix)
                let compact = nodes.filter { $0.name == "分集控制" }
                let localMenu = nodes.filter { $0.name == "更多播放选项" }
                XCTAssertEqual(localMenu.count, local ? 1 : 0, prefix)
                if type == "Movie" {
                    for title in episodeOptions + ["分集控制", "上一集", "下一集"] {
                        XCTAssertFalse(nodes.contains { $0.name == title }, "\(prefix) should not show \(title)")
                    }
                    continue
                }
                var visible = nodes
                if width == 1000 { XCTAssertTrue(compact.isEmpty, prefix) }
                if width == 175 { XCTAssertEqual(compact.count, 1, prefix) }
                if let opener = compact.first?.element {
                    let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
                    XCTAssertTrue((opener as AnyObject).accessibilityPerformPress?() == true)
                    visible += try await popoverNodes(after: before, containing: "播放器内选集")
                }
                for title in episodeOptions {
                    XCTAssertEqual(visible.filter { $0.name == title }.count, 1, "\(prefix) should show one \(title)")
                }
                for title in ["上一集", "下一集"] {
                    // Only the compact local dock puts transport in a second popover.
                    XCTAssertEqual(visible.filter { $0.name == title }.count, local && width == 175 ? 0 : 1, prefix)
                }
                if let opener = compact.first?.element {
                    _ = (opener as AnyObject).accessibilityPerformPress?()
                }
            }
        }
    }

    @MainActor
    func testAutoplayCaptionIsLegibleAndItsSwitchChangesOnlyThisWindow() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let controller = try makeController()
        controller.preparing = false
        var frames: [String: CGRect] = [:]
        let root = PlaybackEpisodeHeader(controller: controller, interaction: PlaybackInteractionController())
            .frame(width: 700, height: 80)
            .background(Color.black)
            .background(SeatSidebarGeometry(id: "episode-stage"))
            .preferredColorScheme(.dark)
            .onControlFramesChange { frames = $0 }
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        showForLayout(window)
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let origin = try XCTUnwrap(frames["episode-stage"]).origin
        let caption = try XCTUnwrap(frames["player-autoplay-caption"]).offsetBy(dx: -origin.x, dy: -origin.y)
        let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
        let contrast = try renderedContrast(bitmap, in: caption, viewSize: host.view.bounds.size)
        XCTAssertGreaterThan(contrast, 4.5, "The visible caption must be legible independently of the native switch")
        let switches = snapshot(host.view).filter { $0.name == "本次自动连播" }
        XCTAssertEqual(switches.map(\.role), [NSAccessibility.Role.checkBox.rawValue])
        let toggle = try XCTUnwrap(switches.first?.element)
        let original = controller.autoPlayNextEpisode
        _ = (toggle as AnyObject).accessibilityPerformPress?()
        XCTAssertEqual(controller.autoPlayNextEpisode, !original)
        XCTAssertEqual(controller.playbackDefaults.autoPlayNextEpisode, original)
        try savePreviewIfRequested(host.view, name: "player-autoplay")
    }

    @MainActor
    func testEpisodeActionsReflectAvailableSequenceAndSeriesIdentity() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let controller = try makeController()
        controller.preparing = false
        controller.episodeSequence = nil
        controller.configureSeriesSkip(nil)
        let host = NSHostingController(rootView: PlaybackEpisodeNavigation(
            controller: controller, interaction: PlaybackInteractionController()).frame(width: 650))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        showForLayout(window)

        func actions() async throws -> Set<String> {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            let names = Set(snapshot(host.view).map(\.name))
            return names.intersection(["上一集", "下一集", "播放器内选集", "本剧片头片尾设置", "本次自动连播"])
        }
        var available = try await actions()
        XCTAssertTrue(available.isEmpty)
        controller.configureSeriesSkip(.init(load: { .init() }, save: { _ in }))
        available = try await actions()
        XCTAssertEqual(available, ["本剧片头片尾设置"])
        var previous = controller.item
        previous.id = "previous"
        previous.indexNumber = 1
        controller.episodeSequence = EpisodeSequence(seriesID: "fixture", episodes: [previous, controller.item])
        available = try await actions()
        XCTAssertEqual(available, ["上一集", "播放器内选集", "本剧片头片尾设置"])
        previous.indexNumber = 3
        controller.episodeSequence = EpisodeSequence(seriesID: "fixture", episodes: [controller.item, previous])
        available = try await actions()
        XCTAssertEqual(available, ["下一集", "播放器内选集", "本剧片头片尾设置", "本次自动连播"])
    }

    @MainActor
    func testSeasonIDDisambiguatesIdenticalTitlesInEpisodePickerAndPlaybackInformation() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let seasons = try JSONDecoder().decode([MediaItem].self, from: Data(#"""
            [{"Id":"s1","Name":"春","Type":"Season","IndexNumber":1,"SeriesId":"show"},
             {"Id":"s2","Name":"夏","Type":"Season","IndexNumber":2,"SeriesId":"show"}]
            """#.utf8))
        let episodes = try JSONDecoder().decode([MediaItem].self, from: Data(#"""
            [{"Id":"e1","Name":"归来","Type":"Episode","SeasonId":"s1","IndexNumber":1,"SeriesId":"show"},
             {"Id":"e2","Name":"归来","Type":"Episode","SeasonId":"s2","IndexNumber":1,"SeriesId":"show"},
             {"Id":"e3","Name":"第 2 集","Type":"Episode","SeasonId":"s1","IndexNumber":2,"SeriesId":"show"},
             {"Id":"e4","Name":"","Type":"Episode","SeasonId":"s2","IndexNumber":2,"SeriesId":"show"}]
            """#.utf8))
        // If the playing item is absent from the server's episode list the
        // picker opens on all seasons. Its own SeasonId is still authoritative.
        var playing = episodes[1]
        playing.id = "playing"
        playing.indexNumber = 3
        let connection = try makeController().connection
        let controller = NativePlaybackController(item: playing, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture")) { _, _ in true }
        controller.episodeSequence = EpisodeSequence(seriesID: "show", episodes: episodes, seasons: seasons)
        controller.preparing = false
        let interaction = PlaybackInteractionController()
        let root = VStack {
            PlaybackInformationView(controller: controller, interaction: interaction)
            PlaybackEpisodeHeader(controller: controller, interaction: interaction)
        }.frame(width: 560, height: 400)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        showForLayout(window)
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let nodes = snapshot(host.view)
        XCTAssertEqual(nodes.filter { $0.name == "当前集" }.map(\.value), ["第 2 季 · 第 3 集"])
        let opener = try XCTUnwrap(nodes.first { $0.name == "播放器内选集" }?.element)
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        XCTAssertTrue((opener as AnyObject).accessibilityPerformPress?() == true)
        let choices = try await popoverNodes(after: before, containing: "第 1 季 · 第 1 集，归来，播放本集")
        for season in [1, 2] {
            for action in ["播放本集", "从头播放"] {
                let expected = "第 \(season) 季 · 第 1 集，归来，\(action)"
                XCTAssertEqual(choices.filter { $0.name == expected && $0.role == NSAccessibility.Role.button.rawValue }.count, 1, expected)
                let numbered = "第 \(season) 季 · 第 2 集，\(action)"
                XCTAssertEqual(choices.filter { $0.name == numbered && $0.role == NSAccessibility.Role.button.rawValue }.count, 1,
                               "A duplicate or empty title must leave just the coordinates and action: \(numbered)")
            }
        }
    }

    @MainActor
    func testLivePlaybackInformationUpdatesInsideTheOpenWindowPopover() async throws {
        let restore = enableAccessibilityTree()
        defer { restore() }
        let sources = try JSONDecoder().decode([MediaSource].self, from: Data(#"""
            [{"Id":"other","Size":50000000,"MediaStreams":[{"Type":"Video","BitDepth":10,"BitRate":35000000}]},
             {"Id":"loaded","Size":1000000,"RunTimeTicks":100000000,"MediaStreams":[{"Type":"Video","BitDepth":8}]}]
            """#.utf8))
        let controller = try makeController(type: "Movie", sources: sources, requestedSource: "other")
        XCTAssertEqual(controller.item.initialPlaybackBitrate(for: "loaded"), 800_000)
        XCTAssertEqual(controller.item.initialPlaybackBitrate(for: "other"), 35_000_000)
        XCTAssertNil(controller.item.initialPlaybackBitrate(for: "missing"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi",
                             "-i", "testsrc2=size=320x180:rate=25", "-t", "20", "-c:v", "libx264",
                             "-preset", "ultrafast", "-g", "25", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        let received = OSAllocatedUnfairLock(initialState: UInt64(0))
        try await engine.load(url: file, inputByteCount: { received.withLock { $0 } })
        await controller.restorePreferences(engine: engine, mediaSourceID: "loaded")
        controller.playbackLabel = "本地解码 · 原画直放"
        controller.preparing = false
        engine.onChange = { [weak controller] in controller?.sample() }
        let owner = PlaybackWindowController(controller: controller, onClosing: { _ in }, onClose: { _ in })
        let window = try XCTUnwrap(owner.window)
        defer {
            owner.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
            window.delegate = nil
            window.close()
        }
        window.setContentSize(NSSize(width: 820, height: 490))
        showForLayout(window)
        try await Task.sleep(for: .milliseconds(200))
        let buttons = window.titlebarAccessoryViewControllers.flatMap { snapshot($0.view) }
        let button = try XCTUnwrap(buttons.first { $0.name == "播放信息" }?.element)
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
        _ = try await popoverNodes(after: before, containing: "已缓冲")
        let view = try XCTUnwrap(NSApp.windows.filter { $0.isVisible && !before.contains(ObjectIdentifier($0)) }
            .compactMap(\.contentView).first { view in self.snapshot(view).contains { $0.name == "已缓冲" } })
        func value(_ label: String) -> String? { snapshot(view).first { $0.name == label }?.value }
        let deadline = ContinuousClock.now + .seconds(3)
        while (value("智能缓存")?.contains("/ 64 MiB") != true || value("已缓冲")?.hasSuffix(" 秒") != true
               || value("读取速度") != "0.0 Mbps"),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(value("视频"), "H.264 · 8 bit · 320 × 180")
        XCTAssertNotEqual(try XCTUnwrap(value("解码器")), "—")
        XCTAssertTrue(value("智能缓存")?.contains("/ 64 MiB") == true)
        XCTAssertEqual(value("读取速度"), "0.0 Mbps")
        // Keep the window and playhead still. Only the incoming payload changes.
        let reading = ContinuousClock.now + .seconds(2)
        while value("读取速度") == "0.0 Mbps", ContinuousClock.now < reading {
            received.withLock { $0 += 100_000 }
            try await Task.sleep(for: .milliseconds(50))
        }
        let live = try XCTUnwrap(value("读取速度"))
        XCTAssertTrue(live.hasSuffix(" Mbps"))
        XCTAssertNotEqual(live, "0.0 Mbps")
        let stopped = ContinuousClock.now + .seconds(2)
        while value("读取速度") != "0.0 Mbps", ContinuousClock.now < stopped {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(value("读取速度"), "0.0 Mbps")
        XCTAssertTrue(value("丢帧")?.contains("解码 0") == true)
        let first = try XCTUnwrap(value("已缓冲"))
        XCTAssertTrue(first.hasSuffix(" 秒"))
        var options = controller.interfacePreferences
        options.playbackCache.mode = .custom
        options.playbackCache.customMiB = 192
        controller.updateInterfacePreferences(options)
        let updated = ContinuousClock.now + .seconds(3)
        while value("自定义缓存")?.contains("/ 192 MiB") != true, ContinuousClock.now < updated {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(value("自定义缓存")?.contains("/ 192 MiB") == true)
        XCTAssertTrue(engine.snapshot.paused)
        engine.play()
        let moving = ContinuousClock.now + .seconds(5)
        while (value("媒体码率") == nil || first == value("已缓冲")), ContinuousClock.now < moving {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotEqual(value("已缓冲"), first)
        XCTAssertTrue(value("媒体码率")?.hasSuffix(" Mbps") == true)
        XCTAssertTrue(view.window?.isVisible == true)
        try savePreviewIfRequested(view, name: "player-live-info")
        await controller.stop()
    }

    @MainActor
    func testPlaybackInformationUsesTheEffectiveVersion() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let sources = try JSONDecoder().decode([MediaSource].self, from: Data(#"""
            [{"Id":"first","Name":"影院版"},
             {"Id":"second","Name":"加长版","MediaStreams":[{"Type":"Video","Width":3840,"Height":2160}]}]
            """#.utf8))
        let cases: [(String, String?)] = [("second", "版本 2 · 加长版 · 3840 × 2160"), ("missing", nil)]
        for (loaded, expected) in cases {
            let controller = try makeController(sources: sources, requestedSource: "first")
            XCTAssertNil(controller.playingMediaSourceID, "The requested version is not evidence of playback")
            let engine = try LocalPlaybackEngine()
            defer { engine.shutdown() }
            await controller.restorePreferences(engine: engine, mediaSourceID: loaded)
            controller.preparing = false
            let host = NSHostingController(rootView: PlaybackInformationView(
                controller: controller, interaction: PlaybackInteractionController()))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            defer { window.contentViewController = nil; window.close() }
            showForLayout(window)
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            let nodes = snapshot(host.view)
            XCTAssertEqual(nodes.filter { $0.name == "当前版本" }.map(\.value), [expected].compactMap { $0 })
            XCTAssertEqual(nodes.filter { $0.name == "当前集" }.map(\.value), [EpisodeDisplay.number(controller.item)])
            try savePreviewIfRequested(host.view, name: "player-info-\(loaded)")
        }
    }

    @MainActor
    func testPlaybackMenusRemainUniqueAndMetadataStaysOutOfTheMovie() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }

        let controller = try makeController(type: "Movie")
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        controller.syncMessage = "进度已同步"
        let root = PlaybackContent(controller: controller, interaction: PlaybackInteractionController())
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 460),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }

        let expected = ["播放速度，1×", "字幕", "音轨", "更多播放选项"].sorted()
        for width in [320, 700, 1600] {
            window.setContentSize(NSSize(width: width, height: 460))
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            let nodes = snapshot(host.view)
            let menus = nodes.filter { ["AXMenuButton", "AXPopUpButton"].contains($0.role) }
            XCTAssertEqual(menus.map(\.name).sorted(), expected)
            let statuses = nodes.filter { $0.name == "播放进度同步状态" }
            XCTAssertTrue(statuses.isEmpty, "Healthy sync belongs in playback information, outside the movie")
            XCTAssertFalse(nodes.contains { $0.name == "窗口置顶" })
        }
        window.setContentSize(NSSize(width: 175, height: 500))
        showForLayout(window)
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        let narrow = snapshot(host.view)
        let openButtons = narrow.filter { $0.name == "更多播放选项" }
        XCTAssertEqual(openButtons.map(\.role), [NSAccessibility.Role.button.rawValue])
        let trigger = try XCTUnwrap(openButtons.first?.element)
        XCTAssertTrue((trigger as AnyObject).accessibilityPerformPress?() == true)
        let required = Set(expected + ["音量", "进入全屏", "播放"])
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(25))
            let panels = NSApp.windows.filter { $0.isVisible && !before.contains(ObjectIdentifier($0)) }
            for panel in panels {
                guard let view = panel.contentView else { continue }
                let controls = snapshot(view)
                if controls.contains(where: { $0.role == NSAccessibility.Role.slider.rawValue }),
                   required.isSubset(of: Set(controls.map(\.name))) { return }
            }
        }
        XCTFail("Expanded controls must expose the timeline, transport, volume and named menus")

    }

    @MainActor
    func testNormalWindowVideoUsesEntireContentAreaAtTwoSizes() async throws {
        let controller = try makeController()
        let engine = try LocalPlaybackEngine()
        await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
        controller.preparing = false
        let interaction = PlaybackInteractionController()
        var frames: [String: CGRect] = [:]
        let root = PlaybackContent(controller: controller, interaction: interaction)
            .background(SeatSidebarGeometry(id: "content"))
            .onControlFramesChange { frames = $0 }
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 700, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close(); engine.shutdown() }
        for size in [NSSize(width: 700, height: 460), NSSize(width: 1200, height: 540)] {
            window.setContentSize(size)
            for atTop in [false, true] {
                interaction.controlsAtTop = atTop
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(60))
                let video = engine.videoView
                XCTAssertTrue(video.window === window)
                XCTAssertEqual(video.convert(video.bounds, to: host.view), host.view.bounds)
                let dock = try XCTUnwrap(frames["hud-dock"])
                let stage = try XCTUnwrap(frames["content"])
                if atTop {
                    XCTAssertLessThan(dock.maxY, stage.midY, "Moving controls must free the subtitle area")
                } else {
                    XCTAssertGreaterThan(dock.minY, stage.midY, "The default control bar belongs at the bottom")
                }
            }
        }
    }

    @MainActor
    func testGlassToolbarKeepsTwoIndependentNativeActionsAndAStableHitArea() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        var presses: [String] = []
        let group = HStack(spacing: 8) {
            ForEach(["后退", "刷新"], id: \.self) { title in
                Button {
                    presses.append(title)
                } label: {
                    Label(title, systemImage: title == "后退" ? "chevron.backward" : "arrow.clockwise")
                        .navigationIconLabel()
                }
                .navigationIconButton()
                .accessibilityLabel(title)
            }
        }
        let host = NSHostingController(rootView: group.frame(width: 180, height: 60))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        showForLayout(window)
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(70))
        let actions = snapshot(host.view).filter { $0.role == NSAccessibility.Role.button.rawValue }
        XCTAssertEqual(actions.map(\.name), ["后退", "刷新"])
        let frames = try actions.map { try XCTUnwrap($0.element.value(forKey: "accessibilityFrame") as? NSValue).rectValue }
        XCTAssertLessThanOrEqual(try XCTUnwrap(frames.first?.maxX), try XCTUnwrap(frames.last?.minX))
        XCTAssertTrue(frames.allSatisfy { $0.width >= 30 && $0.height >= 30 }, "\(frames)")
        for action in actions {
            XCTAssertTrue((action.element as AnyObject).accessibilityPerformPress?() == true)
        }
        XCTAssertEqual(presses, ["后退", "刷新"])
        XCTAssertTrue(frames.allSatisfy { $0.width == 36 && $0.height == 36 }, "Hit areas changed. \(frames)")
        // Re-read the AppKit hit targets after both native presses.
        let after = snapshot(host.view).filter { $0.role == NSAccessibility.Role.button.rawValue }
        let postPress = try after.map { try XCTUnwrap($0.element.value(forKey: "accessibilityFrame") as? NSValue).rectValue }
        XCTAssertEqual(frames, postPress)
        let back = try XCTUnwrap(frames.first)
        let refresh = try XCTUnwrap(frames.last)
        XCTAssertEqual(back.midY, refresh.midY, accuracy: 0.5)
        XCTAssertEqual(refresh.midX - back.midX, 36 + 8, accuracy: 0.5)
    }

    @MainActor
    func testTrailingTimeCanBeToggledLocallyWithoutMovingTheTimelineOrWritingPreferences() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let controller = try makeController(type: "Movie", runtimeTicks: 72_000_000_000)
        controller.preparing = false
        controller.sample()
        let root = LocalPlaybackControls(controller: controller, interaction: PlaybackInteractionController())
            .frame(width: 700, height: 150)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        showForLayout(window)
        func check(_ name: String, _ value: String) async throws -> (button: NSObject, track: CGRect) {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let nodes = snapshot(host.view)
            let matches = nodes.filter { $0.role == NSAccessibility.Role.button.rawValue && $0.name == name }
            XCTAssertEqual(matches.map(\.value), [value])
            let slider = try XCTUnwrap(nodes.first { $0.role == NSAccessibility.Role.slider.rawValue && $0.name == "播放进度" })
            return (try XCTUnwrap(matches.first?.element),
                    try XCTUnwrap(slider.element.value(forKey: "accessibilityFrame") as? NSValue).rectValue)
        }
        let original = controller.interfacePreferences
        XCTAssertEqual(original.timeDisplay, .total)
        let total = try await check("总时长", "2:00:00")
        XCTAssertTrue((total.button as AnyObject).accessibilityPerformPress?() == true)
        let remaining = try await check("剩余时间", "−2:00:00")
        XCTAssertEqual(remaining.track, total.track)
        XCTAssertEqual(controller.interfacePreferences, original)
        var changed = original
        changed.seekForwardSeconds = 30
        controller.updateInterfacePreferences(changed)
        _ = try await check("剩余时间", "−2:00:00")
        changed.timeDisplay = .remaining
        controller.updateInterfacePreferences(changed)
        _ = try await check("剩余时间", "−2:00:00")
        controller.updateInterfacePreferences(original)
        _ = try await check("总时长", "2:00:00")
    }

    @MainActor
    func testSeekSliderCommitsAccessibleAndFocusedKeyboardAdjustmentsWithoutADrag() throws {
        let slider = PlaybackSeekSlider()
        slider.maxValue = 600
        slider.doubleValue = 90
        var positions: [Double] = []
        slider.seek = { positions.append($0) }
        slider.preview = { _ in XCTFail("Discrete input must commit without starting a mouse preview") }
        slider.preferences.seekForwardSeconds = 30
        slider.preferences.seekBackwardSeconds = 5
        slider.doubleValue = 11.762
        XCTAssertEqual(slider.accessibilityValueDescription(), "00:12")
        XCTAssertEqual(PlaybackTimeLabel.playhead(11.762, dragging: true), "00:11")
        slider.setAccessibilityValue(NSNumber(value: 120))
        XCTAssertEqual(slider.accessibilityValue() as? Double, 120)
        XCTAssertEqual(slider.accessibilityValueDescription(), "02:00")
        XCTAssertTrue(slider.accessibilityPerformIncrement())
        XCTAssertTrue(slider.accessibilityPerformDecrement())
        let left = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 123))
        slider.keyDown(with: left)
        for code: UInt16 in [123, 124] {
            let repeated = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: true, keyCode: code))
            slider.keyDown(with: repeated)
        }
        slider.setAccessibilityValue(NSNumber(value: -1))
        slider.setAccessibilityValue(NSNumber(value: 999))
        slider.setAccessibilityValue(NSNumber(value: Double.nan))
        slider.isEnabled = false
        XCTAssertFalse(slider.accessibilityPerformDecrement())
        slider.setAccessibilityValue(NSNumber(value: 0))
        XCTAssertEqual(positions, [120, 150, 145, 140, 0, 600])
    }

    @MainActor
    func testPlaybackDockShowsVideoColourAndHonorsReadabilityPreferences() async throws {
        let controller = try makeController(type: "Movie")
        controller.preparing = false
        let size = NSSize(width: 860, height: 150)
        // Cover the whole leading group, including the inline volume slider,
        // with the same white test video. Keep the colour split at mid-screen.
        let whiteWidth: CGFloat = 248
        let supportsGlass: Bool
        if #available(macOS 26, *) { supportsGlass = true } else { supportsGlass = false }
        // The last case exercises the older macOS material path on the current SDK.
        for (available, reducedTransparency, highContrast) in [(supportsGlass, false, false),
                (supportsGlass, true, false), (supportsGlass, false, true), (false, false, false)] {
            let policy = SeatMaterialPolicy(supportsLiquidGlass: available,
                                               reduceTransparency: reducedTransparency,
                                               increasedContrast: highContrast, reduceMotion: true)
            var frames: [String: CGRect] = [:]
            let root = ZStack {
                HStack(spacing: 0) {
                    Color.white.frame(width: whiteWidth)
                    Color.red.frame(width: size.width / 2 - whiteWidth)
                    Color.blue
                }
                LocalPlaybackControls(controller: controller, interaction: PlaybackInteractionController(),
                                      availableWidth: size.width, materialPolicy: policy)
            }
            .overlay(alignment: .top) {
                if policy.surface == .material {
                    Rectangle().fill(.regularMaterial).frame(height: 16)
                }
            }
            .background(SeatSidebarGeometry(id: "capture"))
            .preferredColorScheme(.dark)
            .onControlFramesChange { frames = $0 }
            let host = NSHostingController(rootView: root)
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            defer { window.contentViewController = nil; window.close() }
            host.view.frame = NSRect(origin: .zero, size: size)
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            let origin = try XCTUnwrap(frames["capture"]).origin
            func rect(_ key: String) throws -> CGRect {
                try XCTUnwrap(frames[key]).offsetBy(dx: -origin.x, dy: -origin.y)
            }
            let transport = try rect("hud-transport")
            let leading = try rect("hud-leading")
            let trailing = try rect("hud-trailing")
            func sample(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
                let pixelX = Int(x * CGFloat(bitmap.pixelsWide) / size.width)
                let pixelY = Int(y * CGFloat(bitmap.pixelsHigh) / size.height)
                return try XCTUnwrap(bitmap.colorAt(x: pixelX, y: pixelY)?.usingColorSpace(.sRGB))
            }
            // Sample empty space between groups, away from the controls, edges and colour transition.
            let leftX = (leading.maxX + transport.minX) / 2
            let rightX = (transport.maxX + trailing.minX) / 2
            XCTAssertTrue((whiteWidth..<(size.width / 2)).contains(leftX))
            XCTAssertGreaterThan(rightX, size.width / 2)
            let left = try sample(leftX, transport.midY)
            let right = try sample(rightX, transport.midY)
            let back = try rect(PlaybackSeekDirection.backward.label(in: controller.interfacePreferences))
            let play = try rect("播放")
            let forward = try rect(PlaybackSeekDirection.forward.label(in: controller.interfacePreferences))
            for (x, reference) in [((back.maxX + play.minX) / 2, left), ((forward.minX + play.maxX) / 2, right)] {
                let gap = try sample(x, transport.midY)
                XCTAssertEqual(gap.redComponent, reference.redComponent, accuracy: 0.025)
                XCTAssertEqual(gap.greenComponent, reference.greenComponent, accuracy: 0.025)
                XCTAssertEqual(gap.blueComponent, reference.blueComponent, accuracy: 0.025)
            }
            if policy.surface == .liquidGlass {
                // Offscreen drawing preserves the dock's local scrim. Its
                // WindowServer refraction is separately checked in the signed app.
                XCTAssertGreaterThan(left.redComponent - right.redComponent, 0.22,
                                     "A dark navigation fill obscures the underlying video. \(left) vs \(right)")
                XCTAssertGreaterThan(right.blueComponent - left.blueComponent, 0.22)
                XCTAssertLessThan(left.redComponent, 0.96, "Bright scenes need local dimming behind the controls")
                XCTAssertLessThan(right.blueComponent, 0.96)
            } else if policy.surface == .material {
                // A neutral scrim should dim SwiftUI's regular material consistently
                // on both colours, while keeping the underlying video recognizable.
                let untreated = try sample(leftX, 8)
                let dimming = left.redComponent / untreated.redComponent
                XCTAssertGreaterThan(dimming, 0.5)
                XCTAssertLessThan(dimming, 0.98)
                for (x, fill) in [(leftX, left), (rightX, right)] {
                    let reference = try sample(x, 8)
                    XCTAssertEqual(fill.redComponent, reference.redComponent * dimming, accuracy: 0.04)
                    XCTAssertEqual(fill.greenComponent, reference.greenComponent * dimming, accuracy: 0.04)
                    XCTAssertEqual(fill.blueComponent, reference.blueComponent * dimming, accuracy: 0.04)
                }
            } else {
                XCTAssertEqual(left.redComponent, right.redComponent, accuracy: 0.02)
                XCTAssertEqual(left.greenComponent, right.greenComponent, accuracy: 0.02)
                XCTAssertEqual(left.blueComponent, right.blueComponent, accuracy: 0.02)
                if highContrast {
                    let dock = try rect("hud-dock")
                    let border = try sample(dock.midX, dock.minY + 0.5)
                    XCTAssertGreaterThan(border.greenComponent - left.greenComponent, 0.2,
                                         "Increased contrast must mark the boundary of the opaque dock")
                }
            }
            for (control, minimumContrast) in [("音量", 3.0), ("播放速度", 4.5), ("hud-elapsed", 4.5)] {
                let region = try rect(control)
                XCTAssertLessThan(region.maxX, whiteWidth, "The contrast probe must sit over the white video region")
                let contrast = try renderedContrast(bitmap, in: region, viewSize: size)
                XCTAssertGreaterThan(contrast, minimumContrast, "\(control) over white, surface = \(policy.surface)")
            }
        }
    }

    @MainActor
    func testEpisodeHeaderUsesTheSameVideoMaterialAsThePlaybackDock() async throws {
        let controller = try makeController(type: "Episode")
        let size = CGSize(width: 600, height: 180)
        var frames: [String: CGRect] = [:]
        let root = ZStack {
            HStack(spacing: 0) { Color.red; Color.blue }
            VStack(spacing: 12) {
                PlaybackEpisodeHeader(controller: controller, interaction: PlaybackInteractionController())
                    .background(SeatSidebarGeometry(id: "header"))
                Color.clear.frame(height: 24)
                    .playbackControlGlass(cornerRadius: 12)
                    .background(SeatSidebarGeometry(id: "reference"))
            }
        }
        .background(SeatSidebarGeometry(id: "capture")).preferredColorScheme(.dark)
        .onControlFramesChange { frames = $0 }
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        host.view.frame = NSRect(origin: .zero, size: size)
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
        let origin = try XCTUnwrap(frames["capture"]).origin
        let header = try XCTUnwrap(frames["header"]).offsetBy(dx: -origin.x, dy: -origin.y)
        let reference = try XCTUnwrap(frames["reference"]).offsetBy(dx: -origin.x, dy: -origin.y)
        func sample(x: CGFloat, y: CGFloat) throws -> NSColor {
            let pixelX = Int(x * CGFloat(bitmap.pixelsWide) / size.width)
            let pixelY = Int(y * CGFloat(bitmap.pixelsHigh) / size.height)
            return try XCTUnwrap(bitmap.colorAt(x: pixelX, y: pixelY)?.usingColorSpace(.sRGB))
        }
        for x in [header.midX - header.width / 4, header.midX + header.width / 4] {
            // Both readings are inside the material, clear of text, edges and the colour split.
            let actual = try sample(x: x, y: header.maxY - 5)
            let expected = try sample(x: x, y: reference.midY)
            XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.05)
            XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.05)
            XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.05)
        }
    }

    @MainActor
    func testTitleBarInformationRemainsAvailableAcrossEnginesAndAfterAnError() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        for (local, width) in [(false, 700), (true, 700), (false, 100), (true, 100),
                               (false, 69), (true, 119), (true, 120)] {
            let controller = try makeController(type: "Movie")
            if local {
                let engine = try LocalPlaybackEngine()
                await controller.restorePreferences(engine: engine, mediaSourceID: "fixture")
            }
            controller.preparing = false
            controller.syncMessage = "进度已同步"
            controller.playbackLabel = local ? "本地解码 · 原画直放" : "兼容播放 · 服务器转码"
            controller.errorMessage = "播放中断"
            let owner = PlaybackWindowController(controller: controller, onClosing: { _ in }, onClose: { _ in })
            let window = try XCTUnwrap(owner.window)
            defer {
                owner.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
                window.delegate = nil
                window.close()
                controller.localEngine?.shutdown()
            }
            window.minSize = NSSize(width: 1, height: 1)
            window.setContentSize(NSSize(width: width, height: 460))
            showForLayout(window)
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(window.animationBehavior, .none)
            let content = try XCTUnwrap(window.contentView)
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(window.title, controller.item.name)
            let nodes = snapshot(content)
            XCTAssertFalse(nodes.contains { $0.name == "播放进度同步状态" })
            let titlebarNodes = window.titlebarAccessoryViewControllers
                .filter { !$0.isHidden && !$0.view.isHiddenOrHasHiddenAncestor }
                .flatMap { snapshot($0.view) }
            func infoButtons(in nodes: [AccessibilityNode]) -> [AccessibilityNode] {
                nodes.filter { $0.role == NSAccessibility.Role.button.rawValue && $0.name == "播放信息" }
            }
            let overlayButtons = infoButtons(in: nodes)
            let titlebarButtons = infoButtons(in: titlebarNodes)
            let usesOverlay = CGFloat(width) < PlaybackWindowGeometry.minimumTitlebarInfoWidth
            XCTAssertEqual(overlayButtons.count, usesOverlay ? 1 : 0)
            XCTAssertEqual(titlebarButtons.count, usesOverlay ? 0 : 1)
            let buttons = overlayButtons + titlebarButtons
            let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
            let button = try XCTUnwrap(buttons.first?.element)
            let buttonFrame = try XCTUnwrap(button.value(forKey: "accessibilityFrame") as? NSValue).rectValue
            XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(buttonFrame),
                          "The complete system button must be reachable at \(width) points: \(buttonFrame), window \(window.frame), content \(content.bounds)")
            XCTAssertGreaterThanOrEqual(buttonFrame.height, 22)
            XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)

            let panelNodes = try await popoverNodes(after: before, containing: "播放进度同步状态")
            let statuses = panelNodes.filter { $0.name == "播放进度同步状态" }
            XCTAssertEqual(statuses.map(\.role), [NSAccessibility.Role.staticText.rawValue])
            XCTAssertEqual(statuses.first?.value, controller.syncMessage)
            XCTAssertEqual(panelNodes.filter { $0.name == "来源" }.map(\.value), [controller.connection.name])
            XCTAssertEqual(panelNodes.filter { $0.name == "播放方式" }.map(\.value), [controller.playbackLabel])
            let pin = try XCTUnwrap(panelNodes.first { $0.name == "窗口置顶" && $0.role == NSAccessibility.Role.checkBox.rawValue }?.element)
            let wasPinned = controller.isWindowOnTop
            // NSSwitch can return false from its in-process AX press even while changing its binding.
            _ = (pin as AnyObject).accessibilityPerformPress?()
            XCTAssertEqual(controller.isWindowOnTop, !wasPinned)
        }
    }

    @MainActor
    func testCompactEpisodeHeaderShowsPlaybackFeedbackAndPromptsForRecovery() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let controller = try makeController(type: "Episode")
        controller.preparing = false
        let host = NSHostingController(rootView: PlaybackContent(controller: controller, interaction: PlaybackInteractionController()))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 175, height: 460),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.setContentSize(NSSize(width: 175, height: 460))
        showForLayout(window)
        defer { window.contentViewController = nil; window.close() }
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        controller.nextEpisodeMessage = "切换未能完成，可在播放器中重新选集。"
        controller.configureSeriesSkip(.init(load: { .init() }, save: { _ in }))
        XCTAssertTrue(controller.saveSeriesSkipSettings(.init(outroSeconds: 60)))
        XCTAssertNotNil(controller.seriesSkipMessage, "Unknown episode duration should suspend automatic skipping")
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let nodes = snapshot(host.view)
        XCTAssertEqual(nodes.filter { $0.name == "分集控制" && $0.role == NSAccessibility.Role.button.rawValue }.count, 1)
        for message in [controller.nextEpisodeMessage, controller.seriesSkipMessage].compactMap({ $0 }) {
            XCTAssertEqual(nodes.filter { $0.value == message || $0.name == message }.count, 1,
                           "Episode feedback must appear even while the controls are collapsed")
        }

        var usedLocalPosition = false
        controller.onChooseEpisodeRecovery = { usedLocalPosition = $0 }
        controller.episodeRecoveryChoice = .init(localTicks: 120_000_000, remoteTicks: 400_000_000)
        let choices = try await popoverNodes(after: before, containing: "取消切换")
        for name in ["本机 00:12", "服务器 00:40", "取消切换"] {
            XCTAssertEqual(choices.filter { $0.name == name && $0.role == NSAccessibility.Role.button.rawValue }.count, 1)
        }
        let local = try XCTUnwrap(choices.first { $0.name == "本机 00:12" }?.element)
        _ = (local as AnyObject).accessibilityPerformPress?()
        XCTAssertTrue(usedLocalPosition)
    }

    @MainActor
    func testFullScreenMovieShowsOneTitleAndInformationButton() async throws {
        // Supply the AppKit state observed after entry without switching the test runner's desktop Space.
        final class FullScreenWindow: NSWindow {
            var reportingFullScreen = false
            override var styleMask: NSWindow.StyleMask {
                get { reportingFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
                set { super.styleMask = newValue }
            }
        }
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        let controller = try makeController(type: "Movie")
        controller.preparing = false
        let interaction = PlaybackInteractionController()
        let window = FullScreenWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.reportingFullScreen = true
        interaction.attach(to: window, controller: controller)
        window.reportingFullScreen = false
        defer { interaction.detach(); window.contentView = nil; window.close() }
        XCTAssertTrue(interaction.isFullScreen)
        let host = NSHostingView(rootView: PlaybackContent(controller: controller, interaction: interaction))
        host.sizingOptions = []
        window.contentView = host
        showForLayout(window)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        let nodes = snapshot(host)
        XCTAssertEqual(nodes.filter { $0.name == controller.item.name || $0.value == controller.item.name }.count, 1)
        let buttons = nodes.filter { $0.name == "播放信息" && $0.role == NSAccessibility.Role.button.rawValue }
        XCTAssertEqual(buttons.count, 1)
        XCTAssertFalse(nodes.contains { $0.name == "窗口置顶" || $0.name == "播放进度同步状态" })
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        let button = try XCTUnwrap(buttons.first?.element)
        XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
        let panel = try await popoverNodes(after: before, containing: "播放进度同步状态")
        XCTAssertFalse(panel.contains { $0.name == "窗口置顶" })
    }

    @MainActor
    func testSyncWarningAppearsWithoutOpeningPlaybackInformation() async throws {
        let restoreAccessibility = enableAccessibilityTree()
        defer { restoreAccessibility() }
        var canSaveLocally = true
        let controller = try makeController(type: "Movie") { _, _ in canSaveLocally }
        controller.preparing = false
        let host = NSHostingController(rootView: PlaybackContent(controller: controller, interaction: PlaybackInteractionController()))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 460),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        func warnings() async throws -> [String] {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            return snapshot(host.view).filter { $0.name == "播放进度提醒" }.map(\.value)
        }
        var values = try await warnings()
        XCTAssertTrue(values.isEmpty)
        canSaveLocally = false
        XCTAssertFalse(controller.persistSnapshot(ticks: 10, confirmed: false))
        values = try await warnings()
        XCTAssertEqual(values, [controller.syncMessage])
        canSaveLocally = true
        XCTAssertTrue(controller.persistSnapshot(ticks: 10, confirmed: true))
        controller.syncMessage = "进度已同步"
        values = try await warnings()
        XCTAssertTrue(values.isEmpty)
        controller.markUncertain()
        values = try await warnings()
        XCTAssertEqual(values, [controller.syncMessage])
    }

    @MainActor
    func testPlaybackInformationKeepsSourceAndSyncStatusLegibleOnDarkAppearance() async throws {
        let controller = try makeController(type: "Movie")
        controller.syncMessage = "进度已同步"
        var frames: [String: CGRect] = [:]
        let root = PlaybackInformationView(controller: controller, interaction: PlaybackInteractionController())
            .background(Color(nsColor: .windowBackgroundColor))
            .background(SeatSidebarGeometry(id: "capture"))
            .preferredColorScheme(.dark)
            .onControlFramesChange { frames = $0 }
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
        let origin = try XCTUnwrap(frames["capture"]).origin
        for key in ["player-source", "player-sync"] {
            let frame = try XCTUnwrap(frames[key]).offsetBy(dx: -origin.x, dy: -origin.y)
            let contrast = try renderedContrast(bitmap, in: frame, viewSize: host.view.bounds.size)
            XCTAssertGreaterThan(contrast, 4.5, "Playback information must keep its small text readable")
        }
    }

    private func renderedContrast(_ bitmap: NSBitmapImageRep, in region: NSRect, viewSize: NSSize) throws -> Double {
        let scaleX = Double(bitmap.pixelsWide) / viewSize.width
        let scaleY = Double(bitmap.pixelsHigh) / viewSize.height
        let bounds = NSRect(origin: .zero, size: viewSize)
        let region = try XCTUnwrap(bounds.contains(region) && !region.isEmpty ? region : nil,
                                   "Glyph frame \(region) must be inside captured view \(bounds)")
        var luminances: [Double] = []
        func linear(_ component: Double) -> Double {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        for y in Int(region.minY * scaleY)..<Int(region.maxY * scaleY) {
            for x in Int(region.minX * scaleX)..<Int(region.maxX * scaleX) {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                luminances.append(0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                                  + 0.0722 * linear(color.blueComponent))
            }
        }
        luminances.sort()
        // Median is the fill; the 99th percentile samples solid glyph pixels,
        // excluding isolated antialiasing specks. Compare actual rendered output.
        return (luminances[Int(Double(luminances.count - 1) * 0.99)] + 0.05)
            / (luminances[luminances.count / 2] + 0.05)
    }

    @MainActor
    private func showForLayout(_ window: NSWindow) {
        // Keep real controls, popovers and content transitions. Only skip
        // animating this short-lived test window onto and off the desktop.
        window.animationBehavior = .none
        window.orderFront(nil)
    }

    @MainActor
    private func enableAccessibilityTree() -> () -> Void {
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let app = NSApplication.shared
        let wasEnabled = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        return { app.accessibilitySetValue(wasEnabled, forAttribute: attribute) }
    }

    private typealias AccessibilityNode = (role: String, name: String, value: String, element: NSObject)

    @MainActor
    private func popoverNodes(after visibleWindows: Set<ObjectIdentifier>, containing name: String) async throws -> [AccessibilityNode] {
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(25))
            let panels = NSApp.windows.filter { $0.isVisible && !visibleWindows.contains(ObjectIdentifier($0)) }
            let nodes = panels.compactMap(\.contentView).flatMap { snapshot($0) }
            if nodes.contains(where: { $0.name == name }) { return nodes }
        }
        XCTFail("The open popover must contain \(name)")
        return []
    }

    @MainActor
    private func snapshot(_ element: NSObject) -> [AccessibilityNode] {
        // SwiftUI accessibility nodes implement AppKit's accessibility
        // selectors without declaring NSAccessibilityProtocol conformance.
        func attribute(_ key: String) -> Any? {
            element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil
        }
        func string(_ key: String) -> String? {
            let value = attribute(key)
            return (value as? NSAttributedString)?.string ?? value as? String
        }
        let role = string("accessibilityRole") ?? ""
        let name = string("accessibilityLabel") ?? string("accessibilityTitle") ?? ""
        let children: [NSObject]
        if let table = element as? NSTableView {
            // SwiftUI List can return opaque AX row proxies in-process.
            // Inspect only the mounted rows and their actual controls.
            children = (0..<table.numberOfRows).compactMap { table.rowView(atRow: $0, makeIfNecessary: false) }
        } else {
            children = attribute("accessibilityChildren") as? [NSObject] ?? []
        }
        return [(role, name, string("accessibilityValue") ?? "", element)] + children.flatMap(snapshot)
    }

    @MainActor
    private func savePreviewIfRequested(_ view: NSView, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["SEATSIX_UI_PREVIEW_DIRECTORY"], directory.hasPrefix("/") else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url.appendingPathComponent("\(name).png"))
    }

    @MainActor
    private func makeController(type: String = "Episode", sources: [MediaSource] = [], requestedSource: String? = nil,
                                runtimeTicks: Int64? = nil,
                                save: @escaping (Int64, Bool) -> Bool = { _, _ in true }) throws -> NativePlaybackController {
        var item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"fixture","Name":"Test title","Type":"\#(type)","IndexNumber":2,"ParentIndexNumber":1}"#.utf8))
        item.mediaSources = sources
        item.runTimeTicks = runtimeTicks
        let connection = ServerConnection(kind: .emby, name: "Test", baseURL: URL(string: "https://example.test")!,
                                          serverID: "server", userID: "user", username: "test")
        let controller = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture"), mediaSourceID: requestedSource, save: save)
        if type == "Episode" {
            var previous = item
            previous.id = "previous"
            previous.indexNumber = 1
            var next = item
            next.id = "next"
            next.indexNumber = 3
            controller.episodeSequence = EpisodeSequence(seriesID: "fixture", episodes: [previous, item, next])
            controller.configureSeriesSkip(.init(load: { .init() }, save: { _ in }))
        }
        return controller
    }
}
