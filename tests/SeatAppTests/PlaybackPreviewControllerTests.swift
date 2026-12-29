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
                        let frame = PlaybackPreviewBubble.placement(in: host, flipped: flipped, track: track,
                                                                    anchor: x, clockWidth: 60, hasImage: true)
                        let waiting = PlaybackPreviewBubble.placement(in: host, flipped: flipped, track: track,
                                                                      anchor: x, clockWidth: 60, hasImage: false)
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
                                                      flipped: false, track: NSRect(x: 12, y: 20, width: 130, height: 20),
                                                      anchor: 50, clockWidth: 60, hasImage: true)
        XCTAssertEqual(compact.height, 28)
    }

    func testPreviewStaysBetweenTheDockAndOriginalOrAICaptions() {
        let full = PlaybackPreviewArea(size: CGSize(width: 850, height: 520), top: 62, bottom: 112,
                                       aiHeight: 45, originalFontSize: 48, text: "Line one\nLine two").insets
        XCTAssertGreaterThanOrEqual(full.top, 62 + 8 + 45)
        XCTAssertGreaterThan(full.bottom, 112 + 2 * 34)
        let speech = PlaybackPreviewArea(size: CGSize(width: 850, height: 520), top: 152, aiHeight: 57).insets
        XCTAssertEqual(speech.top, 152)
        XCTAssertGreaterThanOrEqual(speech.bottom, 520 * 0.08 + 57)
        for insets in [full, speech] {
            for flipped in [false, true] {
                let rect = NSRect(x: 0, y: flipped ? insets.top : insets.bottom,
                                  width: 850, height: 520 - insets.top - insets.bottom)
                for y: CGFloat in [0, 493] {
                    let track = NSRect(x: 45, y: y, width: 750, height: 20)
                    for loaded in [false, true] {
                        let bubble = PlaybackPreviewBubble.placement(in: rect, flipped: flipped, track: track,
                                                                     anchor: 365, clockWidth: 58, hasImage: loaded)
                        XCTAssertTrue(rect.insetBy(dx: 5, dy: 5).contains(bubble))
                        XCTAssertEqual(bubble.height, loaded ? 113 : 28)
                        XCTAssertEqual(bubble.midX, 365)
                    }
                }
            }
        }
    }

    func testLongAndExplicitlyWrappedOriginalCuesShrinkTheThumbnailBeforeItCanCoverText() {
        let track = NSRect(x: 40, y: 395, width: 740, height: 20)
        func bubble(_ area: PlaybackPreviewArea) -> NSRect {
            let insets = area.insets
            let free = NSRect(x: 0, y: insets.top, width: area.size.width,
                              height: area.size.height - insets.top - insets.bottom)
            return PlaybackPreviewBubble.placement(in: free, flipped: true, track: track,
                                                   anchor: 415, clockWidth: 50, hasImage: true)
        }
        var area = PlaybackPreviewArea(size: CGSize(width: 850, height: 488), top: 60, bottom: 111,
                                       aiHeight: 37, originalFontSize: 48, text: "Welcome to the cinema.")
        let single = bubble(area)
        XCTAssertEqual(single.height, 113)
        for text in ["First\nSecond\nThird", "First\r\nSecond\r\nThird\r\nFourth",
                     String(repeating: "Welcome to the cinema. ", count: 6),
                     String(repeating: "欢迎来到电影院。", count: 9)] {
            area.text = text
            let frame = bubble(area)
            XCTAssertGreaterThanOrEqual(frame.height, 28)
            XCTAssertLessThan(frame.maxY, single.maxY - 65)
            XCTAssertLessThan(frame.maxY + 32, 287, "Measured top of a three-line cue in the window")
        }
        area.size = CGSize(width: 510, height: 343)
        area.bottom = 153
        area.text = "One\nTwo\nThree\nFour"
        XCTAssertTrue(bubble(area).isEmpty)
        area.size = CGSize(width: 850, height: 488)
        area.text = String(repeating: "x", count: 50_000)
        XCTAssertTrue(bubble(area).isEmpty)
        area.size = .zero
        XCTAssertEqual(bubble(area), .zero)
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

    func testHostedPlaybackSliderDecodesDuringDragAndLeavesTheMainEnginePausedUntilRelease() async throws {
        _ = NSApplication.shared
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(
            #"{"Id":"preview","Name":"Preview fixture","Type":"Movie"}"#.utf8))
        let connection = ServerConnection(kind: .emby, name: "Test", baseURL: URL(string: "https://example.test")!,
                                          serverID: "server", userID: "user", username: "test")
        let owner = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture"), save: { _, _ in true })
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.setVolume(0)
        try await engine.load(url: movie, startSeconds: 1)
        await owner.restorePreferences(engine: engine, mediaSourceID: "fixture", streamURL: movie)
        owner.preparing = false
        owner.sample()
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
        track(until: { image.image != nil })
        XCTAssertNotNil(image.image)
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
        slider.trackDrag {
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
            // The whole dock is excluded from the preview surface, not just
            // the slider's narrow track. This also protects the button row.
            let safe = bubble.superview!
            XCTAssertTrue(safe.bounds.contains(bubble.frame))
            XCTAssertFalse(safe.bounds.intersects(slider.convert(slider.bounds, to: safe)))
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
        await owner.stop()
    }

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
