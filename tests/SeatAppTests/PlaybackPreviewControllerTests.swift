import AppKit
import Network
import SeatCore
import SeatPlayback
import SwiftUI
import XCTest
@testable import SeatApp

@MainActor
final class PlaybackPreviewControllerTests: XCTestCase {
    func testHoverAndKnobUseTheSameTrackAtBothEndpointsAcrossSizesAndDirections() throws {
        let controller = PlaybackPreviewController()
        let (window, slider, _) = fixture(controller)
        defer { window.close() }
        let cell = try XCTUnwrap(slider.cell as? NSSliderCell)
        slider.minValue = 7
        slider.maxValue = 7_207
        for direction: NSUserInterfaceLayoutDirection in [.leftToRight, .rightToLeft] {
            slider.userInterfaceLayoutDirection = direction
            for size: NSControl.ControlSize in [.regular, .small] {
                slider.controlSize = size
                for width: CGFloat in [160, 237, 380] {
                    slider.frame.size.width = width
                    for time: Double in [7, 1_807, 3_607, 5_407, 7_207] {
                        slider.doubleValue = time
                        slider.layoutSubtreeIfNeeded()
                        let centre = cell.knobRect(flipped: slider.isFlipped).midX
                        let track = try XCTUnwrap(PlaybackPreviewTrack(slider))
                        XCTAssertEqual(track.x(at: time), centre, accuracy: 1)
                        XCTAssertEqual(track.time(at: track.x(at: time)), time, accuracy: 0.0001)
                        XCTAssertEqual(track.time(at: -10), direction == .leftToRight ? 7 : 7_207)
                        XCTAssertEqual(track.time(at: width + 10), direction == .leftToRight ? 7_207 : 7)
                    }
                }
            }
        }
        slider.minValue = slider.maxValue
        XCTAssertNil(PlaybackPreviewTrack(slider))
    }

    func testMouseHoverIsReadOnlyAnchorsToPointerAndDismissesOnExitMenuAndFocusLoss() throws {
        let controller = PlaybackPreviewController()
        let (window, slider, host) = fixture(controller)
        defer { window.close() }
        slider.doubleValue = 1
        slider.updateTrackingAreas()
        slider.updateTrackingAreas()
        let tracking = slider.trackingAreas.filter {
            $0.options.isSuperset(of: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow])
        }
        XCTAssertEqual(tracking.map(\.rect), [slider.bounds])
        var seeks = [Double]()
        var scrubValues = [Double?]()
        slider.seek = { seeks.append($0) }
        slider.preview = { scrubValues.append($0) }
        try point(at: 9.1, on: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        let track = try XCTUnwrap(PlaybackPreviewTrack(slider))
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:09")
        XCTAssertEqual(bubble.frame.midX, slider.frame.minX + track.x(at: 9.1), accuracy: 1)
        try point(at: 3.1, on: slider)
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:03")
        XCTAssertEqual(bubble.frame.midX, slider.frame.minX + track.x(at: 3.1), accuracy: 1)
        XCTAssertEqual(slider.doubleValue, 1)
        XCTAssertEqual(slider.accessibilityValueDescription(), PlaybackTimeLabel.elapsedClock(1))
        XCTAssertFalse(slider.isDragging)
        try move(to: NSPoint(x: slider.bounds.midX, y: -5), on: slider)
        XCTAssertNil(bubble.superview)
        for (name, object) in [(NSWindow.didResignKeyNotification, window as AnyObject),
                               (NSWindow.willBeginSheetNotification, window as AnyObject),
                               (NSWindow.willStartLiveResizeNotification, window as AnyObject),
                               (NSMenu.didBeginTrackingNotification, NSMenu() as AnyObject)] {
            try point(at: 6.2, on: slider)
            XCTAssertNotNil(find(PlaybackPreviewBubble.self, in: host))
            NotificationCenter.default.post(name: name, object: object)
            XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
        }
        window.simulatedKey = false
        try point(at: 7.2, on: slider)
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
        window.simulatedKey = true
        slider.canHover = { false }
        try point(at: 8.2, on: slider)
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
        slider.canHover = { true }
        try point(at: 9.2, on: slider)
        XCTAssertNotNil(find(PlaybackPreviewBubble.self, in: host))
        slider.removeFromSuperview()
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
        XCTAssertTrue(seeks.isEmpty)
        XCTAssertTrue(scrubValues.isEmpty)
    }

    func testDragTakesOverHoverAndAccessibilityCommitsWithoutSeekingHoverPosition() throws {
        let controller = PlaybackPreviewController()
        let (window, slider, host) = fixture(controller)
        defer { window.close() }
        slider.doubleValue = 1
        var seeks = [Double]()
        slider.seek = { seeks.append($0) }
        slider.preview = { [weak slider] value in
            if let slider { controller.update(value, for: slider) }
        }
        try point(at: 8.2, on: slider)
        XCTAssertNotNil(find(PlaybackPreviewBubble.self, in: host))
        slider.trackDrag {
            slider.doubleValue = 4.4
            slider.valueChanged()
            controller.cancelHover()
            controller.update(9.3, for: slider, mode: .hover)
            guard let bubble = find(PlaybackPreviewBubble.self, in: host) else { return XCTFail("Lost drag preview") }
            XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:04")
            XCTAssertTrue(seeks.isEmpty)
        }
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
        XCTAssertEqual(seeks, [4.4])
        try point(at: 10.3, on: slider)
        XCTAssertNotNil(find(PlaybackPreviewBubble.self, in: host))
        slider.setAccessibilityValue(5)
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
        XCTAssertEqual(seeks, [4.4, 5])
    }

    func testBubbleFitsBothEdgesAndFlipsAwayFromTheTopOfTheWindow() {
        for flipped in [true, false] {
            for width: CGFloat in [120, 180, 840] {
                let host = NSRect(x: 0, y: 0, width: width, height: 280)
                for y: CGFloat in [12, 55, 205, 245] {
                    let track = NSRect(x: 10, y: y, width: width - 20, height: 20)
                    for x: CGFloat in [0, width / 2, width] {
                        let pin = NSPoint(x: x, y: track.midY)
                        let frame = PlaybackPreviewBubble.placement(in: host, flipped: flipped, anchor: pin,
                                                                    clockWidth: 60, hasImage: true)
                        let waiting = PlaybackPreviewBubble.placement(in: host, flipped: flipped, anchor: pin,
                                                                      clockWidth: 60, hasImage: false)
                        XCTAssertEqual(frame.minY > track.maxY, waiting.minY > track.maxY)
                        XCTAssertTrue(host.insetBy(dx: 5, dy: 5).contains(frame))
                        XCTAssertFalse(frame.intersects(track))
                        XCTAssertGreaterThan(frame.height, 70)
                        if x == width / 2 { XCTAssertEqual(frame.midX, x, accuracy: 1) }
                    }
                }
            }
        }
        let compact = PlaybackPreviewBubble.placement(in: NSRect(x: 0, y: 0, width: 160, height: 94),
                                                      flipped: false, anchor: NSPoint(x: 50, y: 30),
                                                      clockWidth: 60, hasImage: true)
        XCTAssertEqual(compact.height, 28)
    }

    func testPreviewGrowsAwayFromTheRailAndNeverFlipsOntoTheButtonsInShortWindows() {
        for flipped in [false, true] {
            for direction in [PlaybackPreviewBubble.Direction.above, .below] {
                let towardMinY = (direction == .above) == flipped
                let host = NSRect(x: 12, y: 8.5, width: 370, height: 290)
                for room: CGFloat in [20, 55, 100, 170] {
                    let y = towardMinY ? host.minY + room : host.maxY - room
                    let pin = NSPoint(x: host.midX, y: y)
                    func place(_ loaded: Bool) -> NSRect {
                        PlaybackPreviewBubble.placement(in: host, flipped: flipped, anchor: pin,
                                                        direction: direction, clockWidth: 58, hasImage: loaded)
                    }
                    let waiting = place(false)
                    let loaded = place(true)
                    if room == 20 {
                        XCTAssertTrue(waiting.isEmpty)
                        XCTAssertTrue(loaded.isEmpty)
                        continue
                    }
                    XCTAssertEqual(waiting.height, 28)
                    if room == 55 { XCTAssertEqual(loaded, waiting) }
                    if room == 100 { XCTAssertTrue((29..<113).contains(loaded.height)) }
                    if room == 170 { XCTAssertEqual(loaded.height, 113) }
                    for frame in [waiting, loaded] {
                        XCTAssertTrue(host.insetBy(dx: 6, dy: 6).contains(frame))
                        XCTAssertEqual(towardMinY ? pin.y - frame.maxY : frame.minY - pin.y, 11.5)
                    }
                }
            }
        }
    }

    func testWideWindowHoverStaysOnThePaintedRailWhenOnlyTheControlsMove() throws {
        let preview = PlaybackPreviewController()
        let (window, slider, host) = fixture(preview)
        defer { preview.stop(); window.close() }
        window.setContentSize(NSSize(width: 2304, height: 980))
        let surface = try XCTUnwrap(find(PlaybackPreviewSurface.self, in: host))
        surface.frame = host.bounds
        surface.direction = .above
        slider.frame = NSRect(x: 87, y: 68, width: 2114, height: 20)
        slider.maxValue = 10_267
        slider.doubleValue = 2_611
        slider.canPreviewFrames = { false }
        host.layoutSubtreeIfNeeded()
        slider.updateTrackingAreas()
        let track = try XCTUnwrap(PlaybackPreviewTrack(slider))
        let target = 7_100.25
        let location = NSPoint(x: track.x(at: target), y: track.centerY)
        let pointer = slider.convert(location, to: nil)
        try move(to: location, on: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: surface))
        let clock = try XCTUnwrap(find(NSTextField.self, in: bubble))
        // The control can settle inside its hit area without any new mouse
        // event or change to the size of the separate overlay.
        for offset: CGFloat in [0, -6, 4, 0] {
            slider.setFrameOrigin(NSPoint(x: 87, y: 68 + offset))
            host.layoutSubtreeIfNeeded()
            slider.updateTrackingAreas()
            XCTAssertTrue(slider.bounds.contains(slider.convert(pointer, from: nil)))
            let frame = bubble.convert(bubble.bounds, to: nil)
            let rail = slider.convert(NSPoint(x: location.x, y: try XCTUnwrap(PlaybackPreviewTrack(slider)).centerY), to: nil)
            XCTAssertTrue(bubble.superview === surface)
            XCTAssertEqual(clock.stringValue, "1:58:20")
            XCTAssertEqual(frame.midX, pointer.x, accuracy: 0.5)
            XCTAssertTrue((10...12).contains(frame.minY - rail.y), "Rail \(rail.y), bottom \(frame.minY)")
            XCTAssertEqual(slider.doubleValue, 2_611)
            XCTAssertFalse(preview.hasPendingDecode)
        }
        // A lateral move must sample the same physical pointer again, and
        // moving away or dismissing the overlay must not resurrect it.
        slider.setFrameOrigin(NSPoint(x: 107, y: 68))
        slider.updateTrackingAreas()
        let adjusted = track.time(at: slider.convert(pointer, from: nil).x)
        XCTAssertEqual(clock.stringValue, PlaybackTimeLabel.clock(adjusted))
        XCTAssertEqual(bubble.convert(bubble.bounds, to: nil).midX, pointer.x, accuracy: 0.5)
        slider.setFrameOrigin(NSPoint(x: 107, y: 130))
        slider.updateTrackingAreas()
        XCTAssertNil(bubble.superview)
        try point(at: target, on: slider)
        preview.cancelHover()
        slider.setFrameOrigin(NSPoint(x: 107, y: 134))
        slider.updateTrackingAreas()
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: surface))
    }

    func testClippedSurfaceOnlyOffersAThumbnailWhenItFitsAboveTheRail() throws {
        let preview = PlaybackPreviewController()
        let (window, slider, host) = fixture(preview)
        defer { preview.stop(); window.close() }
        let clip = NSView(frame: NSRect(x: 0, y: 0, width: host.bounds.width, height: 116))
        clip.clipsToBounds = true
        host.addSubview(clip)
        let surface = try XCTUnwrap(find(PlaybackPreviewSurface.self, in: host))
        clip.addSubview(surface)
        surface.direction = .above
        try point(at: 7.2, on: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: surface))
        let bottom = bubble.convert(bubble.bounds, to: nil).minY
        XCTAssertFalse(bubble.canShowThumbnail)
        XCTAssertTrue(surface.visibleRect.contains(bubble.frame))
        for height: CGFloat in [80, 220, 116] {
            clip.frame.size.height = height
            surface.needsLayout = true
            surface.layoutSubtreeIfNeeded()
            XCTAssertEqual(bubble.isHidden, height == 80)
            XCTAssertEqual(bubble.canShowThumbnail, height == 220)
            if !bubble.isHidden {
                XCTAssertEqual(bubble.convert(bubble.bounds, to: nil).minY, bottom)
                XCTAssertTrue(surface.visibleRect.contains(bubble.frame))
            }
        }
    }

    func testTwoHourMovieUsesSliderPointsAndDropsOldSamplesOnReversalPauseOrJump() {
        var motion = PlaybackPreviewMotion()
        func move(_ point: Double, _ time: TimeInterval) {
            // Two points every display refresh represent 24 seconds of media.
            motion.move(to: point * 12, duration: 7200, width: 600, at: time)
        }
        move(100, 0)
        let first = motion.sample(at: 0)
        for n in 1 ... 6 {
            let time = Double(n) / 60
            move(100 + Double(n) * 2, time)
            XCTAssertGreaterThan(motion.remaining(for: first, at: time), 0)
        }
        move(116, 0.11)
        XCTAssertEqual(motion.remaining(for: first, at: 0.11), 0, "More than 14 points away")
        let beforeReverse = motion.sample(at: 0.11)
        move(114, 0.12)
        XCTAssertEqual(motion.remaining(for: beforeReverse, at: 0.12), 0)
        move(116, 0.13)
        XCTAssertEqual(motion.remaining(for: beforeReverse, at: 0.13), 0, "An old direction cannot reappear")
        let beforeStop = motion.sample(at: 0.13)
        move(118, 0.14)
        XCTAssertGreaterThan(motion.remaining(for: beforeStop, at: 0.14), 0)
        move(118, 0.15)
        XCTAssertEqual(motion.remaining(for: beforeStop, at: 0.15), 0)
        let beforeJump = motion.sample(at: 0.15)
        move(450, 0.16)
        move(119, 0.17)
        XCTAssertEqual(motion.remaining(for: beforeJump, at: 0.17), 0)
        let recent = motion.sample(at: 0.17)
        move(117, 0.18)
        XCTAssertGreaterThan(motion.remaining(for: recent, at: 0.18), 0)
        XCTAssertEqual(motion.remaining(for: recent, at: 0.321), 0, "An idle knob cannot retain the old frame")
    }

    func testTimeOnlyBubbleIsImmediateAndOnlyItsOwnSliderCanDismissIt() throws {
        let controller = PlaybackPreviewController()
        let (window, slider, host) = fixture(controller)
        defer { window.close() }
        let original = slider.frame
        controller.attach(to: URL(string: "https://example.com/unsupported"))
        slider.maxValue = 7200
        slider.doubleValue = 3661.8
        controller.update(slider.doubleValue, for: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "1:01:01")
        XCTAssertNil(find(NSImageView.self, in: bubble)?.image)
        XCTAssertEqual(bubble.frame.height, 28)
        XCTAssertNil(bubble.hitTest(NSPoint(x: 4, y: 5)))
        XCTAssertEqual(slider.frame, original)
        slider.doubleValue = 1800
        controller.update(slider.doubleValue, for: slider)
        let left = bubble.frame.midX
        slider.doubleValue = 5400
        controller.update(slider.doubleValue, for: slider)
        XCTAssertGreaterThan(bubble.frame.midX - left, 100)
        XCTAssertFalse(bubble.subviews.contains { $0.frame.isEmpty })
        controller.update(nil, for: NSSlider())
        XCTAssertNotNil(bubble.superview)
        controller.update(nil, for: slider)
        XCTAssertNil(bubble.superview)
        controller.update(.nan, for: slider)
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
    }

    #if !SEATSIX_SYSTEM_PLAYER
    func testBriefHoverAndClockOnlyModeAvoidNetworkButRestingOnAnEnabledTimelineReadsVideo() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        @MainActor final class Counter { var count = 0 }
        let connections = Counter()
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { connections.count += 1 }
            connection.cancel()
        }
        listener.start(queue: .main)
        let deadline = ContinuousClock.now + .seconds(3)
        while listener.port?.rawValue ?? 0 == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let port = try XCTUnwrap(listener.port)
        let key = String(repeating: "a", count: 64)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/\(key)/\(UUID().uuidString.lowercased()).bin"))
        XCTAssertNoThrow(try PlaybackPreviewSession(url: url))
        let controller = PlaybackPreviewController()
        let (window, slider, host) = fixture(controller)
        defer { controller.stop(); window.close() }
        controller.attach(to: url)
        try point(at: 2.7, on: slider)
        XCTAssertNotNil(find(PlaybackPreviewBubble.self, in: host))
        try await Task.sleep(for: .milliseconds(55))
        try point(at: 8.7, on: slider)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
        XCTAssertEqual(connections.count, 0, "A brief crossing must not start a remote decode")
        slider.canPreviewFrames = { false }
        try point(at: 3.7, on: slider)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(find(NSTextField.self, in: host)?.stringValue, "00:03")
        XCTAssertEqual(connections.count, 0, "The clock alone must never read the file")
        slider.canPreviewFrames = { true }
        try point(at: 3.7, on: slider)
        controller.setSuspended(true)
        try point(at: 6.7, on: slider)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(find(NSTextField.self, in: host)?.stringValue, "00:06")
        XCTAssertEqual(connections.count, 0, "During buffering even a resting pointer must not fetch a thumbnail")
        controller.setSuspended(false)
        let active = ContinuousClock.now + .seconds(4)
        while connections.count == 0, ContinuousClock.now < active { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host)).canShowThumbnail)
        XCTAssertGreaterThan(connections.count, 0)
        controller.stop()
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
    }

    func testHoverDecodesAtThePointerAndNeverShowsCachedImagesAfterPreviewsAreDisabled() throws {
        let controller = PlaybackPreviewController()
        let (window, slider, host) = fixture(controller)
        defer { controller.stop(); window.close() }
        controller.attach(to: movie)
        slider.doubleValue = 1.7
        try point(at: 8.7, on: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        let image = try XCTUnwrap(find(NSImageView.self, in: bubble))
        track(until: { image.image != nil })
        XCTAssertNotNil(image.image)
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:08")
        XCTAssertEqual(slider.doubleValue, 1.7)
        slider.canPreviewFrames = { false }
        try point(at: 8.7, on: slider)
        XCTAssertNil(bubble.superview)
        let clock = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        XCTAssertEqual(clock.frame.height, 28)
        XCTAssertNil(find(NSImageView.self, in: clock)?.image)
        slider.canPreviewFrames = { true }
        try point(at: 8.7, on: slider)
        XCTAssertNotNil(find(NSImageView.self, in: host)?.image)
        try point(at: 3.1, on: slider)
        controller.attach(to: nil)
        track(for: 0.24, until: { false })
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
    }

    private func pausedPlayer(_ engine: LocalPlaybackEngine, session: AISubtitleSession? = nil) async throws -> NativePlaybackController {
        _ = NSApplication.shared
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(
            #"{"Id":"preview","Name":"Preview fixture","Type":"Movie"}"#.utf8))
        let connection = ServerConnection(kind: .emby, name: "Test", baseURL: URL(string: "https://example.test")!,
                                          serverID: "server", userID: "user", username: "test")
        let owner = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture"),
            aiSubtitles: session, save: { _, _ in true })
        engine.setVolume(0)
        try await engine.load(url: movie, startSeconds: 1)
        await owner.restorePreferences(engine: engine, mediaSourceID: "fixture", streamURL: movie)
        owner.preparing = false
        owner.sample()
        return owner
    }

    func testStationaryPreviewKeepsItsRailAnchorAsOriginalAndAICaptionsChange() async throws {
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        let session = AISubtitleSession(defaults: .init(), recognize: { _, _, _, _ in
            [.init(start: 0, end: 2, text: "First"), .init(start: 2, end: 4, text: "One\nTwo\nThree")]
        })
        let owner = try await pausedPlayer(engine, session: session)
        let interaction = PlaybackInteractionController()
        var frames = [String: CGRect]()
        let host = NSHostingController(rootView: PlaybackContent(controller: owner, interaction: interaction)
            .frame(width: 720, height: 460)
            .onControlFramesChange { frames = $0 })
        let window = PreviewWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        interaction.attach(to: window, controller: owner)
        defer { interaction.detach(); window.contentViewController = nil; window.close() }
        func settle() async throws {
            for _ in 0..<4 {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await settle()
        let slider = try XCTUnwrap(find(PlaybackSeekSlider.self, in: host.view))
        try point(at: 6.6, on: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host.view))
        let image = try XCTUnwrap(find(NSImageView.self, in: bubble))
        track(until: { image.image != nil })
        let rail = try paintedRailCenter(on: slider)
        let initial = try anchor(of: bubble, above: rail)
        func check(_ state: String) async throws {
            try await settle()
            XCTAssertTrue(bubble.window === window, state)
            XCTAssertFalse(bubble.isHidden, state)
            XCTAssertNotNil(image.image, state)
            XCTAssertEqual(try paintedRailCenter(on: slider), rail, state)
            XCTAssertEqual(try anchor(of: bubble, above: rail), initial, state)
        }

        let subtitle = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).srt")
        defer { try? FileManager.default.removeItem(at: subtitle) }
        let longLine = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 4) + "End."
        try Data("""
        1
        00:00:02,000 --> 00:00:04,000
        Single

        2
        00:00:05,000 --> 00:00:08,000
        First
        Second
        Third

        3
        00:00:08,000 --> 00:00:10,000
        \(longLine)

        """.utf8).write(to: subtitle)
        _ = try await engine.addExternalSubtitle(url: subtitle)
        for (seconds, text) in [(1.0, ""), (3, "Single"), (6, "First\nSecond\nThird"), (9, longLine), (11, "")] {
            try await engine.seek(to: seconds)
            let deadline = ContinuousClock.now + .seconds(2)
            while (engine.snapshot.subtitleText ?? "") != text, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(engine.snapshot.subtitleText ?? "", text)
            owner.sample()
            XCTAssertNotNil(owner.selectedSubtitleTrackID)
            try await check("SRT at \(seconds)")
        }
        try await engine.selectSubtitleTrack(id: nil)
        owner.sample()
        XCTAssertNil(owner.selectedSubtitleTrackID)
        try await check("Subtitles off")

        var selection = session.selection
        selection.transcribe = true
        selection.translate = false
        selection.source = .english
        session.configure(selection)
        let audio = try XCTUnwrap(engine.snapshot.audioTracks.first)
        var singleHeight: CGFloat = 0
        for seconds: Double in [1, 3, 5] {
            session.consume(.init(seconds: seconds, duration: 12, audio: audio))
            try await check("AI at \(seconds)")
            if seconds == 5 {
                XCTAssertNil(session.speechText)
                XCTAssertNil(frames["ai-caption-block"])
            } else {
                let caption = try XCTUnwrap(frames["ai-caption-block"])
                XCTAssertLessThan(caption.maxY, try XCTUnwrap(frames["hud-dock"]).minY)
                if seconds == 1 { singleHeight = caption.height }
                else { XCTAssertGreaterThan(caption.height, singleHeight) }
            }
        }
        await owner.stop()
    }

    func testHostedPlaybackSliderDecodesDuringDragAndLeavesTheMainEnginePausedUntilRelease() async throws {
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        let owner = try await pausedPlayer(engine)
        let interaction = PlaybackInteractionController()
        let host = NSHostingController(rootView: PlaybackContent(controller: owner, interaction: interaction)
            .frame(width: 720, height: 460))
        let window = PreviewWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        interaction.attach(to: window, controller: owner)
        defer { interaction.detach(); window.contentViewController = nil; window.close() }
        for _ in 0 ..< 3 {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let slider = try XCTUnwrap(find(PlaybackSeekSlider.self, in: host.view))
        XCTAssertTrue(slider.isEnabled)
        let initial = engine.snapshot
        let initialFrame = slider.convert(slider.bounds, to: host.view)
        let initialValue = slider.doubleValue
        try point(at: 6.6, on: slider)
        let hover = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host.view))
        let image = try XCTUnwrap(find(NSImageView.self, in: hover))
        let rail = try paintedRailCenter(on: slider)
        let waiting = try anchor(of: hover, above: rail)
        XCTAssertNil(image.image)
        track(until: { image.image != nil })
        XCTAssertNotNil(image.image)
        XCTAssertEqual(try anchor(of: hover, above: rail), waiting)
        XCTAssertEqual(find(NSTextField.self, in: hover)?.stringValue, "00:06")
        XCTAssertEqual(slider.doubleValue, initialValue)
        XCTAssertEqual(engine.snapshot.seconds, initial.seconds, accuracy: 0.05)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertNil(owner.manualSeekTarget)
        interaction.setPointerOutside(true)
        XCTAssertNil(hover.superview, "Window exit must clear the thumbnail without waiting for a slider exit")
        XCTAssertFalse(interaction.controlsVisible)
        XCTAssertNil(owner.manualSeekTarget)
        interaction.setPointerOutside(false)
        XCTAssertTrue(interaction.controlsVisible)
        try point(at: 6.6, on: slider)
        let secondHover = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host.view))
        XCTAssertNotNil(find(NSImageView.self, in: secondHover)?.image, "Synchronous preview cache hit")
        XCTAssertEqual(try anchor(of: secondHover, above: rail), waiting)
        let cell = try XCTUnwrap(slider.cell as? NSSliderCell)
        slider.trackDrag {
            // The tracking helper bypasses the highlight normally set by AppKit.
            cell.isHighlighted = true
            defer { cell.isHighlighted = false }
            XCTAssertNil(secondHover.superview)
            slider.doubleValue = 8.5
            slider.valueChanged()
            interaction.setPointerOutside(true)
            XCTAssertTrue(interaction.controlsVisible, "Crossing the edge must not interrupt a captured slider")
            track(until: {
                guard let bubble = find(PlaybackPreviewBubble.self, in: host.view) else { return false }
                return find(NSImageView.self, in: bubble)?.image != nil
            })
            guard let bubble = find(PlaybackPreviewBubble.self, in: host.view) else { return XCTFail("Missing drag preview") }
            XCTAssertNotNil(find(NSImageView.self, in: bubble)?.image)
            XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:08")
            XCTAssertFalse(bubble.convert(bubble.bounds, to: host.view).intersects(initialFrame))
            XCTAssertTrue(bubble.superview?.bounds.contains(bubble.frame) == true)
            XCTAssertEqual(try? paintedRailCenter(on: slider), rail)
            XCTAssertEqual(bubble.convert(bubble.bounds, to: nil).minY, waiting.bottom)
            XCTAssertEqual(slider.convert(slider.bounds, to: host.view), initialFrame)
            XCTAssertEqual(engine.snapshot.seconds, initial.seconds, accuracy: 0.05)
            XCTAssertEqual(engine.snapshot.selectedAudioTrackID, initial.selectedAudioTrackID)
            XCTAssertTrue(engine.snapshot.paused)
            XCTAssertNil(owner.manualSeekTarget)
        }
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host.view))
        XCTAssertEqual(owner.manualSeekTarget, 8.5)
        XCTAssertFalse(interaction.controlsVisible, "Releasing outside commits the seek and hides without an idle delay")
        interaction.setPointerOutside(false)
        interaction.controlsAtTop = true
        for _ in 0 ..< 4 {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        let topSlider = try XCTUnwrap(find(PlaybackSeekSlider.self, in: host.view))
        let surface = try XCTUnwrap(find(PlaybackPreviewSurface.self, in: host.view))
        let topTrack = topSlider.convert(topSlider.bounds, to: surface)
        XCTAssertFalse(surface.bounds.intersects(topTrack))
        XCTAssertGreaterThan(surface.isFlipped ? surface.bounds.minY - topTrack.maxY : topTrack.minY - surface.bounds.maxY, 30)
        try point(at: 3.4, on: topSlider)
        let top = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: surface))
        let topClock = try XCTUnwrap(find(NSTextField.self, in: top))
        let topImage = try XCTUnwrap(find(NSImageView.self, in: top))
        top.layoutSubtreeIfNeeded()
        let edge = top.convert(top.bounds, to: nil).maxY
        let textY = topClock.convert(topClock.bounds, to: nil).maxY
        XCTAssertNil(topImage.image)
        XCTAssertLessThan(edge, topSlider.convert(topSlider.bounds, to: nil).minY)
        track(until: { topImage.image != nil })
        top.layoutSubtreeIfNeeded()
        XCTAssertNotNil(topImage.image)
        XCTAssertTrue(surface.bounds.contains(top.frame))
        XCTAssertEqual(top.convert(top.bounds, to: nil).maxY, edge)
        XCTAssertEqual(topClock.convert(topClock.bounds, to: nil).maxY, textY)
        XCTAssertLessThan(topImage.convert(topImage.bounds, to: nil).maxY, topClock.convert(topClock.bounds, to: nil).minY)
        await owner.stop()
    }

    func testFailedDecodeLeavesTheClockAtTheSamePaintedRailAnchor() async throws {
        _ = NSApplication.shared
        let invalid = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mkv")
        try Data([0x1A, 0x45, 0xDF, 0xA3]).write(to: invalid)
        defer { try? FileManager.default.removeItem(at: invalid) }
        let preview = PlaybackPreviewController()
        preview.attach(to: invalid)
        let host = NSHostingController(rootView: PlaybackTimelineSlider(
            position: 396, duration: 7200, timelinePreview: preview, canPreviewFrames: { true },
            canHover: { true }, preferences: .init(), pendingPosition: { nil }, preview: { _ in }, seek: { _ in })
            .frame(height: 20)
            .frame(width: 720, height: 300, alignment: .bottom)
            .playbackPreviewOverlay(preview, direction: .above))
        let window = PreviewWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { preview.stop(); window.contentViewController = nil; window.close() }
        for _ in 0..<3 {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let slider = try XCTUnwrap(find(PlaybackSeekSlider.self, in: host.view))
        XCTAssertTrue(slider.visibleRect.contains(NSPoint(x: slider.bounds.midX, y: slider.bounds.midY)))
        XCTAssertTrue(slider.timelinePreview === preview)
        XCTAssertNotNil(find(PlaybackPreviewSurface.self, in: host.view))
        try point(at: 830.2, on: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host.view))
        let rail = try paintedRailCenter(on: slider)
        XCTAssertTrue(preview.hasPendingDecode)
        let before = try anchor(of: bubble, above: rail)
        track(until: { !preview.hasPendingDecode })
        XCTAssertFalse(preview.hasPendingDecode)
        XCTAssertFalse(bubble.isHidden)
        XCTAssertNil(find(NSImageView.self, in: bubble)?.image)
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "13:50")
        XCTAssertEqual(slider.doubleValue, 396)
        XCTAssertEqual(bubble.frame.height, 28)
        XCTAssertEqual(try anchor(of: bubble, above: rail), before)
    }

    #endif

    func testTallerHitAreaUsesThePaintedRailInsteadOfTheNativeTrackingRect() async throws {
        _ = NSApplication.shared
        let preview = PlaybackPreviewController()
        let host = NSHostingController(rootView: PlaybackTimelineSlider(
            position: 2_611, duration: 10_267, timelinePreview: preview, canPreviewFrames: { false },
            canHover: { true }, preferences: .init(), pendingPosition: { nil }, preview: { _ in }, seek: { _ in })
            .frame(height: 24)
            .frame(width: 720, height: 300, alignment: .bottom)
            .playbackPreviewOverlay(preview, direction: .above))
        let window = PreviewWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { preview.stop(); window.contentViewController = nil; window.close() }
        for _ in 0..<3 {
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let slider = try XCTUnwrap(find(PlaybackSeekSlider.self, in: host.view))
        slider.setContentHuggingPriority(.defaultLow, for: .vertical)
        slider.setFrameSize(NSSize(width: slider.frame.width, height: 24))
        slider.updateTrackingAreas()
        XCTAssertEqual(slider.bounds.height, 24)
        try point(at: 7_100.25, on: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host.view))
        let rail = try paintedRailCenter(on: slider)
        let edge = try anchor(of: bubble, above: rail)
        XCTAssertTrue((10...12).contains(edge.bottom - (rail + 1.5)))
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "1:58:20")
        XCTAssertEqual(slider.doubleValue, 2_611)
    }

    // Sample the painted bar away from the thumb. The slider's larger hit
    // area, the overlay and the bubble can all have different local origins.
    private func paintedRailCenter(on slider: PlaybackSeekSlider) throws -> CGFloat {
        let bitmap = try XCTUnwrap(slider.bitmapImageRepForCachingDisplay(in: slider.bounds))
        slider.cacheDisplay(in: slider.bounds, to: bitmap)
        let x = bitmap.pixelsWide * (slider.doubleValue < slider.maxValue / 2 ? 3 : 1) / 4
        let rows = (0..<bitmap.pixelsHigh).filter { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.6 }
        let first = try XCTUnwrap(rows.first)
        let last = try XCTUnwrap(rows.last)
        let pixelHeight = slider.bounds.height / CGFloat(bitmap.pixelsHigh)
        let thickness = CGFloat(last - first + 1) * pixelHeight
        let cell = try XCTUnwrap(slider.cell as? NSSliderCell)
        XCTAssertEqual(thickness, cell.isHighlighted ? 5 : 3, accuracy: 1)
        let fromTop = CGFloat(first + last + 1) / 2 * pixelHeight
        let y = slider.isFlipped ? slider.bounds.minY + fromTop : slider.bounds.maxY - fromTop
        XCTAssertEqual(y, try XCTUnwrap(PlaybackPreviewTrack(slider)).centerY, accuracy: 0.5)
        return slider.convert(NSPoint(x: slider.bounds.midX, y: y), to: nil).y
    }

    private struct PreviewAnchor: Equatable {
        let bottom: CGFloat
        let clock: CGFloat
    }

    private func anchor(of bubble: PlaybackPreviewBubble, above rail: CGFloat,
                        file: StaticString = #filePath, line: UInt = #line) throws -> PreviewAnchor {
        bubble.layoutSubtreeIfNeeded()
        let frame = bubble.convert(bubble.bounds, to: nil)
        let clock = try XCTUnwrap(find(NSTextField.self, in: bubble))
        let label = clock.convert(clock.bounds, to: nil)
        let gap = frame.minY - rail
        XCTAssertFalse(bubble.isHiddenOrHasHiddenAncestor, file: file, line: line)
        XCTAssertTrue((10...12).contains(gap), "Gap \(gap) pt, rail \(rail), bubble \(frame)", file: file, line: line)
        XCTAssertTrue(try XCTUnwrap(bubble.superview).bounds.contains(bubble.frame), file: file, line: line)
        return PreviewAnchor(bottom: frame.minY, clock: label.minY)
    }

    #if !SEATSIX_SYSTEM_PLAYER
    func testTrackingLoopDeliversActualFrameBeforeReleaseAndReusesCache() throws {
        let controller = PlaybackPreviewController()
        let (window, slider, host) = fixture(controller)
        defer { window.close() }
        defer { controller.stop() }
        controller.attach(to: movie)
        slider.doubleValue = 2.75
        controller.update(slider.doubleValue, for: slider)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        let picture = try XCTUnwrap(find(NSImageView.self, in: bubble))
        XCTAssertNil(picture.image)
        track(until: { picture.image != nil })
        XCTAssertNotNil(picture.image)
        bubble.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(picture.visibleRect.width, 100)
        XCTAssertGreaterThan(bubble.frame.height, 70)
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:02")
        XCTAssertEqual(slider.doubleValue, 2.75)
        slider.doubleValue = 2.8
        controller.update(slider.doubleValue, for: slider)
        slider.doubleValue = 3.1
        controller.update(slider.doubleValue, for: slider)
        XCTAssertNotNil(picture.image, "Continuous movement can briefly use an adjacent sample")
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:03")
        slider.doubleValue = 10
        controller.update(slider.doubleValue, for: slider)
        XCTAssertNil(picture.image, "A distant jump must drop the previous sample immediately")
        controller.update(nil, for: slider)
        XCTAssertNil(bubble.superview)
        controller.update(2.9, for: slider)
        let hit = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        XCTAssertNotNil(find(NSImageView.self, in: hit)?.image, "Same half-second should be a synchronous cache hit")
        controller.attach(to: nil)
        XCTAssertNil(hit.superview)
        controller.update(2.9, for: slider)
        let reset = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        XCTAssertNil(find(NSImageView.self, in: reset)?.image, "A different source cannot inherit the old frame")
    }

    func testContinuousLongMovieDragBridgesOnlyRecentNearbyFrames() throws {
        let controller = PlaybackPreviewController()
        let (window, slider, host) = fixture(controller)
        defer { controller.stop(); window.close() }
        controller.attach(to: movie)
        slider.frame.size.width = 600
        slider.maxValue = 7200
        func move(_ seconds: Double) {
            slider.doubleValue = seconds
            controller.update(seconds, for: slider)
        }
        move(2.5)
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        let picture = try XCTUnwrap(find(NSImageView.self, in: bubble))
        track(until: { picture.image != nil })
        XCTAssertNotNil(picture.image)
        move(2.6)
        move(26.6)
        move(50.6)
        XCTAssertNotNil(picture.image)
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:50")
        move(26.6)
        XCTAssertNil(picture.image, "Reversing direction immediately drops the old picture")
        move(2.6)
        move(2.6) // Stop at the exact cached sample before moving forward again.
        move(26.6)
        move(50.6)
        XCTAssertNotNil(picture.image)
        track(for: 0.2, until: { picture.image == nil })
        XCTAssertNil(picture.image, "A delayed request cannot keep a stale picture on a stationary knob")
    }

    func testLatestDragWinsAndCancelledSourceCannotReopenBubble() throws {
        let controller = PlaybackPreviewController()
        let (window, slider, host) = fixture(controller)
        defer { window.close() }
        defer { controller.stop() }
        controller.attach(to: movie)
        for value in [0.5, 1.2, 4, 8.7] {
            slider.doubleValue = value
            controller.update(value, for: slider)
        }
        let bubble = try XCTUnwrap(find(PlaybackPreviewBubble.self, in: host))
        let picture = try XCTUnwrap(find(NSImageView.self, in: bubble))
        XCTAssertEqual(find(NSTextField.self, in: bubble)?.stringValue, "00:08")
        track(until: { picture.image != nil })
        XCTAssertNotNil(picture.image)
        slider.doubleValue = 2
        controller.update(2, for: slider)
        XCTAssertNil(picture.image)
        controller.cancel()
        XCTAssertNil(bubble.superview)
        controller.update(8.7, for: slider)
        XCTAssertNotNil(find(NSImageView.self, in: host)?.image, "Cancelling a drag keeps the source and completed frames")
        controller.stop()
        track(for: 0.18, until: { false })
        XCTAssertNil(find(PlaybackPreviewBubble.self, in: host))
    }

    private var movie: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/two-audio-tracks.mkv")
    }

    // Do not service the default mode. NSSlider.mouseDown runs a nested
    // tracking loop, and the preview must arrive before that method returns.
    private func track(for seconds: TimeInterval = 4, until done: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !done(), Date() < deadline {
            _ = RunLoop.main.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.01))
        }
    }
    #endif

    private func point(at seconds: Double, on slider: PlaybackSeekSlider) throws {
        let track = try XCTUnwrap(PlaybackPreviewTrack(slider))
        try move(to: NSPoint(x: track.x(at: seconds), y: slider.bounds.midY), on: slider)
    }

    private func move(to point: NSPoint, on slider: PlaybackSeekSlider) throws {
        let window = try XCTUnwrap(slider.window)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: slider.convert(point, to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
        slider.mouseMoved(with: event)
    }

    private func fixture(_ controller: PlaybackPreviewController) -> (PreviewWindow, PlaybackSeekSlider, NSView) {
        _ = NSApplication.shared
        let window = PreviewWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = window.contentView!
        let slider = PlaybackSeekSlider(frame: NSRect(x: 20, y: 40, width: 380, height: 20))
        slider.timelinePreview = controller
        slider.isVertical = false
        slider.maxValue = 12
        host.addSubview(slider)
        let surface = PlaybackPreviewSurface(frame: host.bounds)
        surface.controller = controller
        host.addSubview(surface)
        return (window, slider, host)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let found = find(type, in: child) { return found }
        }
        return nil
    }
}

private final class PreviewWindow: NSWindow {
    var simulatedKey = true
    override var isKeyWindow: Bool { simulatedKey }
}
