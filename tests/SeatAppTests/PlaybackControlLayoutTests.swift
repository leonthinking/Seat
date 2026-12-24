import AppKit
import SeatCore
import SwiftUI
import XCTest
@testable import SeatApp

final class PlaybackControlLayoutTests: XCTestCase {
    private typealias Layout = PlaybackControlLayout
    private typealias Item = Layout.Item

    func testDefaultsPreserveTheOriginalDockAndKeepPictureInPictureInMore() throws {
        let layout = Layout()
        XCTAssertTrue(layout.showEpisodeNavigation)
        XCTAssertTrue(layout.showSeeking)
        for width: CGFloat in [280, 320, 700, 1600] {
            let placement = layout.placement(width: width)
            XCTAssertEqual(placement.leading, [.volume, .rate])
            XCTAssertEqual(placement.trailing, [.subtitles, .audio])
            XCTAssertEqual(placement.end, .fullScreen)
            XCTAssertEqual(placement.overflow, [.pictureInPicture])
        }
        let old = try JSONDecoder().decode(ApplicationPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(old.controlLayout, layout)
    }

    func testLayoutDecodesDuplicateUnknownAndMalformedEntriesIndependently() throws {
        let data = Data(#"""
        {
          "controlLayout": {
            "order": ["audio", 5, "future", null, "audio", "volume", {}, "rate"],
            "hidden": ["subtitles", "subtitles", [], "future", "volume"],
            "showSeeking": false,
            "showEpisodeNavigation": "invalid"
          },
          "seekForwardSeconds": 30
        }
        """#.utf8)
        let preferences = try JSONDecoder().decode(ApplicationPreferences.self, from: data)
        let expected = Layout(order: [.audio, .volume, .rate], hidden: [.subtitles, .volume], showSeeking: false)
        XCTAssertEqual(preferences.controlLayout, expected)
        XCTAssertEqual(expected.order, [.audio, .volume, .rate, .subtitles, .fullScreen, .pictureInPicture])
        XCTAssertEqual(preferences.seekForwardSeconds, 30)
        let saved = try JSONEncoder().encode(preferences)
        XCTAssertEqual(try JSONDecoder().decode(ApplicationPreferences.self, from: saved), preferences)
        for bad in ["null", "42", "[]", #"{"order":false,"hidden":"broken"}"#] {
            XCTAssertEqual(try JSONDecoder().decode(Layout.self, from: Data(bad.utf8)), Layout())
        }
    }

    func testDragAndKeyboardMovesPreserveHiddenToolsAndIgnoreStaleOffsets() throws {
        var layout = Layout(order: [.rate, .rate, .volume], hidden: [.audio], showEpisodeNavigation: false)
        layout.move(fromOffsets: [0], toOffset: 2)
        XCTAssertEqual(layout.order, Item.allCases)
        layout.move(fromOffsets: [4, 5], toOffset: 0)
        XCTAssertEqual(layout.order, [.fullScreen, .pictureInPicture, .volume, .rate, .subtitles, .audio])
        XCTAssertEqual(layout.hidden, [.audio])
        XCTAssertFalse(layout.showEpisodeNavigation)
        let reordered = layout
        layout.move(fromOffsets: [0], toOffset: -1)
        layout.move(fromOffsets: [0], toOffset: 7)
        layout.move(fromOffsets: [6], toOffset: 1)
        XCTAssertEqual(layout, reordered)
        XCTAssertEqual(try JSONDecoder().decode(Layout.self, from: JSONEncoder().encode(layout)), reordered)
    }

    func testEveryVisibilityCombinationKeepsItsOrderAndHasAReachableAction() {
        let items = Array(Item.allCases.reversed())
        for mask in 0..<(1 << items.count) {
            let hidden = Set(items.indices.filter { mask & (1 << $0) != 0 }.map { items[$0] })
            let layout = Layout(order: items, hidden: hidden)
            for width: CGFloat in [280, 699, 700, 1280] {
                let placement = layout.placement(width: width)
                let direct = placement.leading + placement.trailing + [placement.end].compactMap { $0 }
                let expected = items.filter { !hidden.contains($0) && ($0 != .pictureInPicture || width >= 700) }
                XCTAssertEqual(direct, expected)
                XCTAssertEqual(placement.overflow, items.filter { hidden.contains($0) || $0 == .pictureInPicture })
                XCTAssertEqual(Set(direct + placement.overflow), Set(items))
            }
        }
    }

    @MainActor
    func testSliderCommitsOnceAndCancelsAReplacedEpisodeDuringTracking() throws {
        let slider = PlaybackSeekSlider()
        slider.maxValue = 100
        slider.doubleValue = 20
        var previews = [Double?]()
        var seeks = [Double]()
        slider.preview = { previews.append($0) }
        slider.seek = { seeks.append($0) }
        let arrow = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\u{F703}",
            charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124))
        func simultaneousInput() {
            let position = slider.doubleValue
            XCTAssertFalse(slider.accessibilityPerformIncrement())
            XCTAssertFalse(slider.accessibilityPerformDecrement())
            slider.setAccessibilityValue(80)
            slider.keyDown(with: arrow)
            XCTAssertEqual(slider.doubleValue, position)
        }
        slider.trackDrag {
            slider.doubleValue = 30
            slider.valueChanged()
            slider.doubleValue = 40
            slider.valueChanged()
            simultaneousInput()
            XCTAssertTrue(seeks.isEmpty)
        }
        XCTAssertEqual(previews, [20, 30, 40, nil])
        XCTAssertEqual(seeks, [40])
        previews.removeAll()
        slider.trackDrag {
            slider.cancelDrag()
            slider.cancelDrag()
            slider.doubleValue = 50
            slider.valueChanged()
            simultaneousInput()
        }
        XCTAssertEqual(previews, [40, nil])
        XCTAssertEqual(seeks, [40], "A late mouse-up cannot seek the next episode")
        XCTAssertFalse(slider.isDragging)
        slider.trackDrag { slider.doubleValue = 60 }
        XCTAssertEqual(seeks, [40, 60])
        slider.setAccessibilityValue(22)
        XCTAssertEqual(seeks, [40, 60, 22])
        XCTAssertTrue(slider.accessibilityPerformIncrement())
        XCTAssertEqual(seeks.count, 4)
    }

    @MainActor
    func testLiveEpisodeDockReordersAndHidesToolsWithoutLosingTransportOrTimeline() async throws {
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(
            #"{"Id":"current","Name":"Test","Type":"Episode","IndexNumber":1,"ParentIndexNumber":1}"#.utf8))
        let connection = ServerConnection(kind: .emby, name: "Test", baseURL: URL(string: "https://example.test")!,
                                          serverID: "server", userID: "user", username: "test")
        let controller = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture"), save: { _, _ in true })
        var next = item
        next.id = "next"
        next.indexNumber = 2
        controller.episodeSequence = EpisodeSequence(seriesID: "fixture", episodes: [item, next])
        controller.preparing = false
        for width: CGFloat in [280, 320, 700, 1000] {
            var preferences = ApplicationPreferences()
            preferences.controlLayout = Layout(order: [.fullScreen, .audio, .volume, .pictureInPicture, .rate, .subtitles],
                                               hidden: [])
            controller.updateInterfacePreferences(preferences)
            var frames: [String: CGRect] = [:]
            let root = LocalPlaybackControls(controller: controller, interaction: PlaybackInteractionController(),
                                             availableWidth: width)
                .frame(width: width, height: 240)
                .onPreferenceChange(SeatSidebarFrameKey.self) { frames = $0 }
            let host = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            defer { window.contentViewController = nil; window.close() }
            try await settle(host.view)
            let dock = try XCTUnwrap(frames["hud-dock"])
            let play = try XCTUnwrap(frames["播放"])
            XCTAssertEqual(play.midX, dock.midX, accuracy: 1)
            let titles = ["进入全屏", "音轨", "音量", "播放速度", "字幕", "更多播放选项", "下一集"]
                + (width >= 700 ? ["进入画中画"] : [])
            for title in titles {
                let frame = try XCTUnwrap(frames[title], title)
                XCTAssertTrue(dock.contains(frame), "\(title) outside \(width)-point dock")
                XCTAssertFalse(frame.intersects(play))
            }
            XCTAssertEqual(frames["进入画中画"] != nil, width >= 700)
            XCTAssertEqual(frames["hud-volume-slider"] != nil, width >= 760)
            if let volume = frames["hud-volume-slider"] {
                XCTAssertTrue(dock.contains(volume))
                XCTAssertFalse(volume.intersects(play))
            }
            XCTAssertLessThan(try XCTUnwrap(frames["进入全屏"]).midX, try XCTUnwrap(frames["音轨"]).midX)

            preferences.controlLayout = Layout(hidden: Set(Item.allCases), showSeeking: false, showEpisodeNavigation: false)
            controller.updateInterfacePreferences(preferences)
            try await settle(host.view)
            XCTAssertEqual(try XCTUnwrap(frames["播放"]).midX, dock.midX, accuracy: 1)
            XCTAssertNotNil(frames["更多播放选项"])
            XCTAssertNil(frames["hud-volume-slider"])
            XCTAssertEqual(seekSliders(in: host.view).count, 1)
            for title in ["进入全屏", "音轨", "音量", "播放速度", "字幕", "进入画中画", "下一集", "前进 10 秒", "后退 10 秒"] {
                XCTAssertNil(frames[title], "Hidden control \(title) still occupies the dock")
            }
        }
    }

    @MainActor
    func testAccessibleReorderVisibilityAndResetDoNotApplyARejectedSave() async throws {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }
        let original = Layout(order: [.rate, .volume])
        var attempts: [Layout] = []
        let editor = PlaybackControlLayoutEditor(selection: original) { requested in
            attempts.append(requested)
            return false
        }
        let host = NSHostingController(rootView: editor)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        try await settle(host.view)
        func press(_ name: String) async throws {
            let button = try XCTUnwrap(control(in: host.view, named: name), name)
            // A native checkbox can return false when the setter rejects
            // the change. Assert the resulting edit, exactly once.
            let count = attempts.count
            _ = (button as AnyObject).accessibilityPerformPress?()
            try await settle(host.view)
            XCTAssertEqual(attempts.count, count + 1, name)
            if name.hasPrefix("显示") {
                let restored = try XCTUnwrap(control(in: host.view, named: name))
                let isOn = restored.value(forKey: "accessibilityValue") as? NSNumber
                XCTAssertEqual(isOn?.boolValue, true, "A rejected save must restore the checkbox for \(name)")
                XCTAssertEqual(restored.value(forKey: "accessibilityRole") as? String,
                               NSAccessibility.Role.checkBox.rawValue)
            }
        }
        try await press("上移音量")
        XCTAssertEqual(attempts, [Layout()])
        XCTAssertNotNil(control(in: host.view, named: "control-layout-save-error"))
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{F701}",
            charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        XCTAssertTrue(window.performKeyEquivalent(with: down))
        try await settle(host.view)
        let moved = Layout(order: [.rate, .subtitles, .volume])
        XCTAssertEqual(attempts.last, moved, "Option-down must move the selected tool by one row")
        try await press("显示字幕")
        var hidden = original
        hidden.hidden.insert(.subtitles)
        XCTAssertEqual(attempts.last, hidden, "The failed reorder must not be carried into the next edit")
        try await press("显示后退与前进")
        var transport = original
        transport.showSeeking = false
        XCTAssertEqual(attempts.last, transport)
        try await press("显示上一集与下一集")
        var episodes = original
        episodes.showEpisodeNavigation = false
        XCTAssertEqual(attempts.last, episodes)
        try await press("恢复默认")
        XCTAssertEqual(attempts, [Layout(), moved, hidden, transport, episodes, Layout()])
    }

    @MainActor
    private func control(in root: NSObject, named name: String) -> NSObject? {
        for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityIdentifier"] {
            if root.responds(to: NSSelectorFromString(key)), root.value(forKey: key) as? String == name { return root }
        }
        // A native List exposes proxy rows through AXOutline. The actual
        // SwiftUI buttons are accessibility children of its visible row views.
        if let table = root as? NSTableView {
            for index in 0..<table.numberOfRows {
                if let row = table.rowView(atRow: index, makeIfNecessary: false),
                   let result = control(in: row, named: name) { return result }
            }
        }
        guard root.responds(to: NSSelectorFromString("accessibilityChildren")),
              let children = root.value(forKey: "accessibilityChildren") as? [NSObject] else { return nil }
        for child in children {
            if let result = control(in: child, named: name) { return result }
        }
        return nil
    }

    @MainActor
    private func seekSliders(in view: NSView) -> [PlaybackSeekSlider] {
        if let slider = view as? PlaybackSeekSlider { return [slider] }
        return view.subviews.flatMap(seekSliders)
    }

    @MainActor
    private func settle(_ view: NSView) async throws {
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
