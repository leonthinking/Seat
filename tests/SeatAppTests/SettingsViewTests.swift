import AppKit
import SwiftUI
import XCTest
import SeatCore
import SeatPlayback
@testable import SeatApp

@MainActor
final class SettingsViewTests: XCTestCase {
    func testNativeSettingsTabsKeepParentTitleWhenSelectingCategories() async throws {
        _ = NSApplication.shared
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for page in SettingsPage.availablePages {
            let child = NSViewController()
            child.title = page.title
            child.view = NSView(frame: NSRect(x: 0, y: 0, width: 620, height: 500))
            let item = NSTabViewItem(viewController: child)
            item.label = page.title
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.isReleasedWhenClosed = false
        let mainWindow = NSWindow()
        mainWindow.isReleasedWhenClosed = false
        mainWindow.title = "Seat"
        defer { window.contentViewController = nil; window.close(); mainWindow.close() }
        XCTAssertTrue(tabs.canPropagateSelectedChildViewControllerTitle)
        let titleView = SettingsWindowTitle.TitleView()
        window.contentView?.addSubview(titleView)
        try await settle(tabs.view)
        XCTAssertFalse(tabs.canPropagateSelectedChildViewControllerTitle)
        for index in SettingsPage.availablePages.indices {
            tabs.selectedTabViewItemIndex = index
            try await settle(tabs.view)
            XCTAssertEqual(tabs.title, "设置")
            XCTAssertEqual(window.title, "设置")
            XCTAssertEqual(tabs.tabViewItems[index].label, SettingsPage.availablePages[index].title)
            XCTAssertEqual(mainWindow.title, "Seat")
        }
        // SwiftUI Settings also writes directly after a category switch. The
        // visible title must be corrected in that same change, without a timer.
        for page in SettingsPage.availablePages {
            window.title = page.title
            XCTAssertEqual(window.title, "设置")
            XCTAssertEqual(tabs.tabViewItems.map(\.label), SettingsPage.availablePages.map(\.title))
        }
        titleView.removeFromSuperview()
        window.title = "已脱离设置视图"
        XCTAssertEqual(window.title, "已脱离设置视图", "Detaching must remove the window observation")
        mainWindow.contentView?.addSubview(titleView)
        window.title = "原窗口"
        mainWindow.title = "新设置分类"
        XCTAssertEqual(window.title, "原窗口", "Moving the view must leave its previous window untouched")
        XCTAssertEqual(mainWindow.title, "设置")
        SettingsWindowTitle.dismantleNSView(titleView, coordinator: ())
        mainWindow.title = "Seat"
        XCTAssertEqual(mainWindow.title, "Seat", "Dismantling must release the title constraint")
    }

    func testSettingsWindowUsesParentTitleForEveryCategory() async throws {
        _ = NSApplication.shared
        let model = makeModel(storage: SettingsFixtureStorage())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        for page in SettingsPage.availablePages {
            window.contentViewController = nil
            let controller = NSHostingController(rootView: SeatSettingsView(model: model, initialPage: page))
            window.title = page.title
            XCTAssertEqual(window.title, page.title, "A detached settings view must not mask the next category's title test")
            window.contentViewController = controller
            try await settle(controller.view)
            XCTAssertEqual(window.title, "设置", "The category label belongs below the settings window title")
        }
    }

    func testSettingsWindowStaysLightAndLegibleWhenAppIsDark() async throws {
        let app = NSApplication.shared
        let previous = app.appearance
        app.appearance = NSAppearance(named: .darkAqua)
        defer { app.appearance = previous }
        let model = makeModel(storage: SettingsFixtureStorage())
        let controller = NSHostingController(rootView: SeatSettingsView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 620, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentViewController = controller
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        try await settle(controller.view)
        XCTAssertEqual(app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        XCTAssertEqual(controller.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
        let view = controller.view
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let margin = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 10, y: bitmap.pixelsHigh / 3)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(min(margin.redComponent, margin.greenComponent, margin.blueComponent), 0.94)
        XCTAssertGreaterThan(margin.alphaComponent, 0.98)
        for color in [SettingsAppearance.accent, SettingsAppearance.warning, SettingsAppearance.error] {
            let rgb = try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB))
            let ink = SeatChromeRGB(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent)
            XCTAssertGreaterThanOrEqual(1.05 / (ink.relativeLuminance + 0.05), 4.5)
        }
    }

    func testTicketRedAndMacAccentOverridesRemainReadableOnWhite() throws {
        let red = NSColor(srgbRed: 200 / 255, green: 16 / 255, blue: 46 / 255, alpha: 1)
        let fallback = try XCTUnwrap(NSColor(SettingsAppearance.accent).usingColorSpace(.sRGB))
        XCTAssertEqual(fallback.redComponent, red.redComponent, accuracy: 0.001)
        XCTAssertEqual(fallback.greenComponent, red.greenComponent, accuracy: 0.001)
        XCTAssertEqual(fallback.blueComponent, red.blueComponent, accuracy: 0.001)
        for source in [red, .yellow, .systemBlue, .systemOrange, .white] {
            let rgb = try XCTUnwrap(SettingsAppearance.readableAccent(source).usingColorSpace(.sRGB))
            let ink = SeatChromeRGB(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent)
            XCTAssertGreaterThanOrEqual(1.05 / (ink.relativeLuminance + 0.05), 4.5)
        }
    }

    func testLanguageAvailabilityUsesTheSettingsAccentAndKeepsPlayerContrast() throws {
        for scheme in [ColorScheme.light, .dark] {
            let foreground = scheme == .light ? SettingsAppearance.accent : SeatStyle.accent
            for ready in [true, false] {
                // Render a reference swatch through the same display color transform.
                let row = HStack(spacing: 0) {
                    SubtitleLanguageStatus(text: ready ? "可用" : "未下载", installed: ready)
                        .frame(width: 90, height: 26)
                    foreground.frame(width: 10, height: 26)
                }
                .background(scheme == .light ? Color.white : .black)
                .environment(\.colorScheme, scheme)
                .environment(\.layoutDirection, .leftToRight)
                let renderer = ImageRenderer(content: row)
                renderer.scale = 2
                let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                let target = try XCTUnwrap(image.colorAt(x: image.pixelsWide - 10, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                var matches = 0
                for x in 0..<(image.pixelsWide - 20) {
                    for y in 0..<image.pixelsHigh {
                        guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(pixel.redComponent - target.redComponent) < 0.04,
                           abs(pixel.greenComponent - target.greenComponent) < 0.04,
                           abs(pixel.blueComponent - target.blueComponent) < 0.04 { matches += 1 }
                    }
                }
                XCTAssertEqual(matches > 4, ready, "Found \(matches) samples of \(target) for the check in \(scheme)")
            }
        }
    }

    func testPreferenceBindingsMergeLatestValuesAndReflectRejectedSaves() {
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let posters = ApplicationPreferenceBinding.value(\.posterSize, model: model)
        let recent = ApplicationPreferenceBinding.value(\.showRecentlyAdded, model: model)
        let seek = ApplicationPreferenceBinding.value(\.seekForwardSeconds, model: model)

        // These bindings were created before any of the edits. An edit from
        // another settings page must never resurrect their older snapshot.
        posters.wrappedValue = .large
        seek.wrappedValue = 30
        recent.wrappedValue = false
        XCTAssertEqual(model.applicationPreferences.posterSize, .large)
        XCTAssertEqual(model.applicationPreferences.seekForwardSeconds, 30)
        XCTAssertFalse(model.applicationPreferences.showRecentlyAdded)

        storage.failSaving = true
        posters.wrappedValue = .compact
        XCTAssertEqual(posters.wrappedValue, .large)
        XCTAssertEqual(model.applicationPreferences.seekForwardSeconds, 30)
        XCTAssertNotNil(model.preferencesError)

        storage.failSaving = false
        posters.wrappedValue = .compact
        XCTAssertEqual(posters.wrappedValue, .compact)
        XCTAssertNil(model.preferencesError)
    }

    func testHomeRecommendationBindingsKeepHiddenRotationChoiceAndOtherPreferences() {
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let visibility = ApplicationPreferenceBinding.value(\.showHomeRecommendations, model: model)
        let rotation = ApplicationPreferenceBinding.value(\.autoRotateHomeRecommendations, model: model)
        let seek = ApplicationPreferenceBinding.value(\.seekForwardSeconds, model: model)
        XCTAssertTrue(visibility.wrappedValue)
        XCTAssertTrue(rotation.wrappedValue)

        rotation.wrappedValue = false
        seek.wrappedValue = 30
        visibility.wrappedValue = false
        XCTAssertFalse(rotation.wrappedValue, "Hiding the banner must preserve its auto-rotation choice")
        XCTAssertEqual(model.applicationPreferences.seekForwardSeconds, 30)
        visibility.wrappedValue = true
        XCTAssertFalse(rotation.wrappedValue)
        XCTAssertEqual(model.applicationPreferences.seekForwardSeconds, 30)

        storage.failSaving = true
        rotation.wrappedValue = true
        visibility.wrappedValue = false
        XCTAssertTrue(visibility.wrappedValue)
        XCTAssertFalse(rotation.wrappedValue)
        XCTAssertEqual(storage.value.applicationPreferences, model.applicationPreferences)
        storage.failSaving = false
        rotation.wrappedValue = true
        visibility.wrappedValue = false
        XCTAssertTrue(rotation.wrappedValue, "A hidden banner must also remember an enabled rotation choice")
        let reopened = makeModel(storage: storage)
        XCTAssertFalse(reopened.applicationPreferences.showHomeRecommendations)
        XCTAssertTrue(reopened.applicationPreferences.autoRotateHomeRecommendations)
        XCTAssertEqual(reopened.applicationPreferences.seekForwardSeconds, 30)
    }

    func testGeneralSettingsGroupHomeAndLibraryPreferences() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let model = makeModel(storage: SettingsFixtureStorage())
        let host = makeHost(SettingsPageView(model: model, page: .general), size: NSSize(width: 604, height: 500))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)
        let expected = [
            "settings-startup-page",
            "settings-home-content", "settings-show-home-recommendations", "settings-auto-rotate-home-recommendations",
            "settings-show-recent", "settings-library", "settings-library-sort", "settings-poster-size",
            "settings-hide-episode-overview"
        ]
        try assertVisibleInOrder(expected, in: host.controller.view)
        let start = try controlFrame("settings-startup-page", in: host.controller.view)
        let recommendations = try controlFrame("settings-show-home-recommendations", in: host.controller.view)
        XCTAssertEqual(start.minX, recommendations.minX, accuracy: 4, "Menus and checkboxes share a control column")
        let librarySort = try controlFrame("settings-library-sort", in: host.controller.view)
        let posterSize = try controlFrame("settings-poster-size", in: host.controller.view)
        XCTAssertEqual(librarySort.minX, start.minX, accuracy: 2)
        XCTAssertEqual(librarySort.minX, posterSize.minX, accuracy: 2)
        if #available(macOS 26, *) {
            // Earlier systems size native pop-up buttons to their menu contents.
            XCTAssertEqual(librarySort.width, start.width, accuracy: 2)
            XCTAssertEqual(librarySort.width, posterSize.width, accuracy: 2)
        }
        let checkboxes = accessibilityIdentifiers(in: host.controller.view, role: .checkBox)
        XCTAssertEqual(checkboxes.filter(expected.contains), [
            "settings-show-home-recommendations", "settings-auto-rotate-home-recommendations",
            "settings-show-recent", "settings-hide-episode-overview"
        ], "General options must expose their native checkbox roles")
        try savePreviewIfRequested(host.controller.view, name: "settings-general-sections")
    }

    func testGeneralControlsAndRestoreActionFollowOnlySuccessfulChangesOnThisPage() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let host = makeHost(SettingsPageView(model: model, page: .general), size: NSSize(width: 604, height: 420))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settle(view)

        func check(reset: Bool, rotation: Bool) throws {
            XCTAssertEqual(try element("settings-reset-general", in: view).value(forKey: "accessibilityEnabled") as? Bool, reset)
            XCTAssertEqual(try element("settings-auto-rotate-home-recommendations", in: view)
                .value(forKey: "accessibilityEnabled") as? Bool, rotation)
        }
        try check(reset: false, rotation: true)
        ApplicationPreferenceBinding.value(\.rememberVolume, model: model).wrappedValue = false
        try await settle(view)
        try check(reset: false, rotation: true)
        ApplicationPreferenceBinding.value(\.sidebarWidth, model: model).wrappedValue = 280
        try await settle(view)
        try check(reset: true, rotation: true)
        ApplicationPreferenceBinding.value(\.sidebarWidth, model: model).wrappedValue = SidebarLayout.defaultWidth
        try await settle(view)
        try check(reset: false, rotation: true)

        func pressRecommendations() async throws {
            let toggle = try element("settings-show-home-recommendations", in: view)
            _ = (toggle as AnyObject).accessibilityPerformPress?()
            try await settle(view)
        }
        storage.failSaving = true
        try await pressRecommendations()
        try check(reset: false, rotation: true)
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("settings-save-error"))
        storage.failSaving = false
        try await pressRecommendations()
        try check(reset: true, rotation: false)
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("settings-save-error"))
        XCTAssertTrue(storage.value.applicationPreferences.autoRotateHomeRecommendations)
        try await pressRecommendations()
        try check(reset: false, rotation: true)
        XCTAssertFalse(storage.value.applicationPreferences.rememberVolume)
    }

    func testResetConfirmationCanCancelRejectAndRetryWithoutOverwritingAnotherPage() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        var saved = SavedApplication()
        saved.applicationPreferences.sidebarWidth = 272
        saved.applicationPreferences.showHomeRecommendations = false
        let storage = SettingsFixtureStorage(saved)
        let model = makeModel(storage: storage)
        let controller = NSHostingController(rootView: SeatSettingsView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 620, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentViewController = controller
        window.isReleasedWhenClosed = false
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.contentViewController = nil
            window.close()
        }
        window.orderFront(nil)
        try await settle(controller.view)

        func respond(_ title: String, beforeResponse: () -> Void = {}) async throws {
            let button = try element("settings-reset-general", in: controller.view)
            XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
            for _ in 0..<80 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
            let sheet = try XCTUnwrap(window.attachedSheet?.contentView)
            try await settle(sheet)
            XCTAssertFalse(storage.value.applicationPreferences.showHomeRecommendations, "A prompt alone must not reset the page")
            beforeResponse()
            func findButton(in view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.title == title { return button }
                return view.subviews.compactMap(findButton).first
            }
            try XCTUnwrap(findButton(in: sheet), title).performClick(nil)
            for _ in 0..<80 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(window.attachedSheet)
            try await settle(controller.view)
        }

        try await respond("取消")
        XCTAssertEqual(storage.value.applicationPreferences, saved.applicationPreferences)
        storage.failSaving = true
        try await respond("恢复默认")
        XCTAssertEqual(model.applicationPreferences, saved.applicationPreferences)
        XCTAssertNotNil(model.preferencesError)
        storage.failSaving = false
        try await respond("恢复默认") {
            ApplicationPreferenceBinding.value(\.pauseWhenMinimized, model: model).wrappedValue = true
        }
        var expected = ApplicationPreferences()
        expected.pauseWhenMinimized = true
        XCTAssertEqual(storage.value.applicationPreferences, expected)
        XCTAssertEqual(model.applicationPreferences, expected)
        XCTAssertNil(model.preferencesError)
    }

    func testSubtitleSampleAndLanguagePickerReflectSavedDefaults() async throws {
        guard LocalPlaybackEngine.isAvailable else {
            XCTAssertFalse(SettingsPage.availablePages.contains(.subtitles))
            return
        }
        let restore = enableAccessibility()
        defer { restore() }
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let host = makeHost(SettingsPageView(model: model, page: .subtitles), size: NSSize(width: 604, height: 490))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settle(view)
        try assertVisibleInOrder(["settings-subtitle-mode", "settings-subtitle-language", "settings-audio-language",
                                  "settings-subtitle-font-size", "settings-subtitle-style", "settings-subtitle-sample"], in: view)

        func check(_ value: String, languageEnabled: Bool) throws {
            let sample = try element("settings-subtitle-sample", in: view)
            XCTAssertEqual(sample.value(forKey: "accessibilityValue") as? String, value)
            XCTAssertEqual(try element("settings-subtitle-language", in: view)
                .value(forKey: "accessibilityEnabled") as? Bool, languageEnabled)
        }
        try check("原始样式，字号 48", languageEnabled: false)
        try savePreviewIfRequested(view, name: "settings-subtitle-original")
        ApplicationPreferenceBinding.value(\.subtitleStyle, model: model).wrappedValue = .outlined
        try await settle(view)
        try check("白字描边，字号 48", languageEnabled: false)
        try savePreviewIfRequested(view, name: "settings-subtitle-outlined")
        ApplicationPreferenceBinding.value(\.subtitleStyle, model: model).wrappedValue = .boxed
        ApplicationPreferenceBinding.value(\.subtitleFontSize, model: model).wrappedValue = 32
        try await settle(view)
        try check("黑底白字，字号 32", languageEnabled: false)
        try savePreviewIfRequested(view, name: "settings-subtitle-boxed")
        ApplicationPreferenceBinding.value(\.subtitleMode, model: model).wrappedValue = .preferredLanguage
        ApplicationPreferenceBinding.value(\.subtitleStyle, model: model).wrappedValue = .yellow
        ApplicationPreferenceBinding.value(\.subtitleFontSize, model: model).wrappedValue = 72
        try await settle(view)
        try check("黄色描边，字号 72", languageEnabled: true)
        try savePreviewIfRequested(view, name: "settings-subtitle-yellow")
        storage.failSaving = true
        ApplicationPreferenceBinding.value(\.subtitleStyle, model: model).wrappedValue = .boxed
        try await settle(view)
        try check("黄色描边，字号 72", languageEnabled: true)
        XCTAssertNil(model.player)
        XCTAssertEqual(storage.value.applicationPreferences.preferredSubtitleLanguage, .chinese)
        XCTAssertTrue(storage.value.playbackPreferences.isEmpty)
    }

    func testAboutSettingsExposeProjectFeedbackAndLocalLogWithoutPreferenceReset() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let model = makeModel(storage: SettingsFixtureStorage())
        let host = makeHost(SettingsPageView(model: model, page: .about), size: NSSize(width: 604, height: 560))
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        let expected = ["about-version", "about-build", "about-check-update", "about-license",
                        "about-source", "about-star", "about-error-log", "about-feature", "about-bug"]
        try assertVisibleInOrder(expected, in: view)
        let ids = accessibilityIdentifiers(in: view)
        XCTAssertTrue(ids.contains("about-error-count"))
        XCTAssertFalse(ids.contains("settings-reset-about"))
        XCTAssertFalse(ids.contains("about-release"))
        XCTAssertFalse(ids.contains("error-log-content"))
        try savePreviewIfRequested(view, name: "settings-about-page")
    }

    #if !SEAT_OFFLINE_DEMO
    func testAboutUpdateButtonShowsCurrentFailureAndReleaseWithoutAutomaticRequests() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        var checks = 0
        let update = SeatSoftwareUpdate { request in
            checks += 1
            if checks == 2 { throw URLError(.notConnectedToInternet) }
            let tag = checks == 1 ? "v\(SeatVersion.current)" : "v999.0.0"
            let data = Data(#"{"tag_name":"\#(tag)","draft":false,"prerelease":false}"#.utf8)
            let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }
        let host = makeHost(SettingsForm { AboutSettings(update: update) },
                            size: NSSize(width: 604, height: 480))
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        try await settle(view)
        XCTAssertEqual(checks, 0)
        let states = ["about-update-current", "about-update-failed", "about-release"]
        for (index, expected) in states.enumerated() {
            var button: NSObject?
            _ = accessibilityIdentifiers(in: view) { id, element in
                if id == "about-check-update" { button = element }
            }
            let target = try XCTUnwrap(button)
            XCTAssertTrue((target as AnyObject).accessibilityPerformPress?() == true)
            try await settle(view)
            XCTAssertEqual(checks, index + 1)
            let ids = accessibilityIdentifiers(in: view)
            XCTAssertEqual(ids.filter(states.contains), [expected])
            XCTAssertEqual(ids.filter { $0 == "about-check-update" }.count, 1,
                           "The check button must remain a separate control after each response")
            try savePreviewIfRequested(view, name: "settings-\(expected)")
        }
    }
    #endif

    func testErrorLogSheetShowsEmptyAndReadableStatesWithoutRealStorage() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        var rows: [SeatErrorLog.Row] = []
        let viewer = ErrorLogViewer(read: { rows }, remove: { rows.removeAll() })
        let host = makeHost(ErrorLogView(viewer: viewer)
            .background(Color(nsColor: .windowBackgroundColor)), size: NSSize(width: 550, height: 385))
        defer { host.window.contentViewController = nil; host.window.close() }
        let view = host.controller.view
        await viewer.refresh()
        try await settle(view)
        let actions = ["error-log-clear", "error-log-copy", "error-log-export"]
        func assertActions(enabled: Bool) {
            var actual = [String: Bool]()
            _ = accessibilityIdentifiers(in: view) { id, element in
                if actions.contains(id), element.responds(to: NSSelectorFromString("isAccessibilityEnabled")) {
                    actual[id] = element.value(forKey: "accessibilityEnabled") as? Bool
                }
            }
            XCTAssertEqual(actual, Dictionary(uniqueKeysWithValues: actions.map { ($0, enabled) }))
        }
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("error-log-empty"))
        assertActions(enabled: false)
        try savePreviewIfRequested(view, name: "settings-error-log-empty")
        rows = [.init(context: "2026-01-02 19:06:00  Seat 0.1.3", issue: "结束同步进度 · mpv  HTTP 503 · 服务器请求失败"),
                .init(context: "2026-01-02 19:05:00  Seat 0.1.3", issue: "加载字幕 · AVPlayer  URL -1001 · 网络请求超时")]
        NotificationCenter.default.post(name: .seatErrorLogDidChange, object: nil)
        try await settle(view)
        XCTAssertEqual(viewer.state, .loaded(rows))
        XCTAssertEqual(accessibilityIdentifiers(in: view).filter { $0 == "error-log-content" || $0.hasPrefix("error-log-row-") },
                       ["error-log-content", "error-log-row-0", "error-log-row-1"])
        XCTAssertEqual(viewer.report, rows.map(\.line).joined(separator: "\n"))
        assertActions(enabled: true)
        try savePreviewIfRequested(view, name: "settings-error-log")
    }

    func testPreloadHelpNamesSupportedServersOnlyWhenAvailable() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let model = makeModel(storage: SettingsFixtureStorage())
        let host = makeHost(SettingsPageView(model: model, page: .playback), size: NSSize(width: 604, height: 500))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)
        var help: String?
        let ids = accessibilityIdentifiers(in: host.controller.view) { id, element in
            if id == "settings-preload-help" {
                help = ["accessibilityValue", "accessibilityLabel", "accessibilityTitle"].compactMap { key in
                    element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) as? String : nil
                }.joined()
            }
        }
        #if SEAT_OFFLINE_DEMO
        XCTAssertFalse(ids.contains("settings-preload-next"))
        XCTAssertFalse(ids.contains("settings-preload-help"))
        XCTAssertNil(help)
        #else
        XCTAssertEqual(ids.contains("settings-preload-next"), LocalPlaybackEngine.isAvailable)
        XCTAssertEqual(ids.contains("settings-preload-help"), LocalPlaybackEngine.isAvailable)
        if LocalPlaybackEngine.isAvailable {
            let copy = try XCTUnwrap(help)
            XCTAssertTrue(copy.contains("仅标准 Emby 和 Jellyfin"))
            XCTAssertTrue(copy.contains("取消"))
        }
        #endif
    }

    func testMinimizeHelpTracksTheSavedPauseSetting() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let host = makeHost(SettingsPageView(model: model, page: .playback), size: NSSize(width: 620, height: 500))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        let binding = ApplicationPreferenceBinding.value(\.pauseWhenMinimized, model: model)
        func check(_ enabled: Bool) async throws {
            try await settle(view)
            let note = try element("settings-pause-minimized-help", in: view)
            let text = ["accessibilityValue", "accessibilityLabel", "accessibilityTitle"].compactMap { key in
                note.responds(to: NSSelectorFromString(key)) ? note.value(forKey: key) as? String : nil
            }.joined()
            XCTAssertEqual(text.contains("手动播放"), enabled)
            XCTAssertEqual(text.contains("不会暂停"), !enabled)
            XCTAssertEqual(text.contains("画中画"), enabled && LocalPlaybackEngine.isAvailable)
            XCTAssertEqual(storage.value.applicationPreferences.pauseWhenMinimized, enabled)
        }
        try await check(false)
        binding.wrappedValue = true
        try await check(true)
        storage.failSaving = true
        binding.wrappedValue = false
        try await check(true)
        storage.failSaving = false
        binding.wrappedValue = false
        try await check(false)
    }

    func testPlaybackStepMenusShareOneRowWithDistinctAccessibleNames() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let model = makeModel(storage: SettingsFixtureStorage())
        let host = makeHost(SettingsPageView(model: model, page: .playback), size: NSSize(width: 604, height: 500))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settle(view)
        let menus = ["settings-seek-backward", "settings-seek-forward"]
        guard LocalPlaybackEngine.isAvailable else {
            XCTAssertTrue(accessibilityIdentifiers(in: view).filter(menus.contains).isEmpty)
            return
        }
        try assertVisibleInOrder(menus, in: view)
        let backward = try controlFrame(menus[0], in: view)
        let forward = try controlFrame(menus[1], in: view)
        XCTAssertEqual(backward.midY, forward.midY, accuracy: 2)
        XCTAssertLessThan(backward.maxX, forward.minX)
        for (id, name) in zip(menus, ["快退步长", "快进步长"]) {
            let menu = try element(id, in: view)
            let labels = ["accessibilityLabel", "accessibilityTitle"].compactMap { key in
                menu.responds(to: NSSelectorFromString(key)) ? menu.value(forKey: key) as? String : nil
            }
            XCTAssertTrue(labels.joined().contains(name), "Missing spoken name \(name) in \(labels)")
        }
    }

    func testControlLayoutAndPreviewAreVisibleWithoutScrollingOnlyWithLocalPlayback() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let model = makeModel(storage: SettingsFixtureStorage())
        let host = makeHost(SettingsPageView(model: model, page: .controls), size: NSSize(width: 604, height: 500))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settle(view)
        let localControls = ["settings-auto-hide-controls", "settings-controls-delay", "settings-controls-pointer-help",
                             "settings-control-layout", "settings-seek-previews", "settings-time-display"]
        let windowControls = ["settings-playback-window-mode", "settings-window-on-top", "settings-reset-player-window"]
        if LocalPlaybackEngine.isAvailable {
            try assertVisibleInOrder(localControls + windowControls, in: view)
            let hide = try controlFrame("settings-auto-hide-controls", in: view)
            let delay = try controlFrame("settings-controls-delay", in: view)
            XCTAssertEqual(hide.midY, delay.midY, accuracy: 3)
            XCTAssertLessThan(hide.maxX, delay.minX)
        } else {
            XCTAssertTrue(accessibilityIdentifiers(in: view).filter(localControls.contains).isEmpty)
            try assertVisibleInOrder(windowControls, in: view)
        }
        try savePreviewIfRequested(view, name: "settings-player-interface")
    }

    private func assertVisibleInOrder(_ expected: [String], in view: NSView) throws {
        var frames: [String: NSRect] = [:]
        let ids = accessibilityIdentifiers(in: view) { id, element in
            if expected.contains(id), element.responds(to: NSSelectorFromString("accessibilityFrame")) {
                frames[id] = (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
            }
        }
        XCTAssertEqual(ids.filter(expected.contains), expected)
        let viewport = try XCTUnwrap(scrollViews(in: view).first?.contentView)
        let visible = try XCTUnwrap(view.window).convertToScreen(viewport.convert(viewport.bounds, to: nil))
        for id in expected {
            let frame = try XCTUnwrap(frames[id], id)
            XCTAssertFalse(frame.isEmpty)
            XCTAssertTrue(visible.contains(frame), "\(id) at \(frame) outside \(visible)")
        }
    }

    func testControlVisibilityHelpFollowsSavedPreferenceAndRetainsIdleDelay() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let host = makeHost(SettingsPageView(model: model, page: .controls), size: NSSize(width: 604, height: 500))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settle(view)
        guard LocalPlaybackEngine.isAvailable else {
            XCTAssertFalse(accessibilityIdentifiers(in: view).contains("settings-controls-pointer-help"))
            return
        }
        func checkControls(enabled: Bool) throws {
            var help: String?
            var delayEnabled: Bool?
            _ = accessibilityIdentifiers(in: view) { id, element in
                if id == "settings-controls-pointer-help" {
                    help = ["accessibilityValue", "accessibilityLabel", "accessibilityTitle"].compactMap { key in
                        element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) as? String : nil
                    }.joined()
                }
                if id == "settings-controls-delay", element.responds(to: NSSelectorFromString("isAccessibilityEnabled")) {
                    delayEnabled = element.value(forKey: "accessibilityEnabled") as? Bool
                }
            }
            XCTAssertEqual(delayEnabled, enabled)
            let copy = try XCTUnwrap(help)
            XCTAssertTrue(copy.contains("移出播放窗口"))
            XCTAssertEqual(copy.contains("立即隐藏"), enabled)
            XCTAssertEqual(copy.contains("原画播放时指针静止"), enabled)
            XCTAssertEqual(copy.contains("兼容播放由系统计时"), enabled)
            XCTAssertEqual(copy.contains("暂停"), enabled)
            XCTAssertEqual(copy.contains("始终显示"), !enabled)
        }
        let autoHide = ApplicationPreferenceBinding.value(\.autoHideControls, model: model)
        let delay = ApplicationPreferenceBinding.value(\.controlsHideDelay, model: model)
        try checkControls(enabled: true)
        delay.wrappedValue = 8
        autoHide.wrappedValue = false
        try await settle(view)
        try checkControls(enabled: false)
        storage.failSaving = true
        autoHide.wrappedValue = true
        try await settle(view)
        XCTAssertNotNil(model.preferencesError)
        try checkControls(enabled: false)
        storage.failSaving = false
        autoHide.wrappedValue = true
        try await settle(view)
        try checkControls(enabled: true)
        XCTAssertEqual(makeModel(storage: storage).applicationPreferences.controlsHideDelay, 8)
    }

    func testAutoHideStepperChangesByOneSecondAndRejectsFailedSaves() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let host = makeHost(SettingsPageView(model: model, page: .controls), size: NSSize(width: 620, height: 500))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        let view = host.controller.view
        try await settle(view)
        guard LocalPlaybackEngine.isAvailable else {
            XCTAssertFalse(accessibilityIdentifiers(in: view).contains("settings-controls-delay"))
            return
        }
        func stepper() throws -> NSObject { try element("settings-controls-delay", in: view) }
        func check(_ seconds: Int) async throws {
            try await settle(view)
            let control = try stepper()
            XCTAssertEqual((control as AnyObject).accessibilityRole?(), .incrementor)
            XCTAssertEqual(model.applicationPreferences.controlsHideDelay, Double(seconds))
            XCTAssertEqual(storage.value.applicationPreferences.controlsHideDelay, Double(seconds))
            XCTAssertEqual((control.value(forKey: "accessibilityValue") as? NSNumber)?.doubleValue, Double(seconds))
            let names = ["accessibilityLabel", "accessibilityTitle"].compactMap { key in
                control.responds(to: NSSelectorFromString(key)) ? control.value(forKey: key) as? String : nil
            }
            XCTAssertTrue(names.joined().contains("自动隐藏延时（秒）"))
        }
        try await check(3)
        // AppKit can return false for the handled increment. Read back the
        // native number, application preference and stored value after each action.
        _ = (try stepper() as AnyObject).accessibilityPerformIncrement?()
        try await check(4)
        storage.failSaving = true
        _ = (try stepper() as AnyObject).accessibilityPerformIncrement?()
        try await check(4)
        XCTAssertNotNil(model.preferencesError)
        storage.failSaving = false
        _ = (try stepper() as AnyObject).accessibilityPerformDecrement?()
        try await check(3)
        XCTAssertNil(model.preferencesError)
        let delay = ApplicationPreferenceBinding.value(\.controlsHideDelay, model: model)
        delay.wrappedValue = 10
        try await check(10)
        _ = (try stepper() as AnyObject).accessibilityPerformIncrement?()
        try await check(10)
        delay.wrappedValue = 1
        try await check(1)
        _ = (try stepper() as AnyObject).accessibilityPerformDecrement?()
        try await check(1)
    }

    func testAISubtitleControlsFollowOSFeaturesAndDecoderAvailability() async throws {
        #if SEAT_OFFLINE_DEMO
        XCTAssertFalse(SubtitleLanguageResources.offersDownloads, "The offline demo only reports installed language assets")
        #else
        XCTAssertTrue(SubtitleLanguageResources.offersDownloads, "The offline demo policy must not disable normal language installation")
        #endif
        let basics: [SettingsPage] = [.general, .playback, .controls]
        XCTAssertFalse(AISubtitleSupport.none.frameExportHelp.contains("AI"))
        XCTAssertTrue(AISubtitleSupport.translation.frameExportHelp.contains("AI 字幕"))
        XCTAssertEqual(SettingsPage.pages(localDecoder: false, ai: .translationAndSpeech), basics + [.about])
        XCTAssertEqual(SettingsPage.pages(localDecoder: true, ai: .none), basics + [.subtitles, .about])
        XCTAssertEqual(SettingsPage.pages(localDecoder: true, ai: .translation), basics + [.subtitles, .aiSubtitles, .about])
        XCTAssertEqual(SettingsPage.pages(localDecoder: true, ai: .translationAndSpeech), SettingsPage.allCases)
        for bitmap in [false, true] {
            XCTAssertFalse(AISubtitleSupport.translation.missingTextHint(bitmap: bitmap).contains("语音"))
            XCTAssertTrue(AISubtitleSupport.translationAndSpeech.missingTextHint(bitmap: bitmap).contains("语音转字幕"))
        }
        guard #available(macOS 15, *), LocalPlaybackEngine.isAvailable else {
            XCTAssertFalse(SettingsPage.availablePages.contains(.aiSubtitles))
            return
        }
        let restore = enableAccessibility()
        defer { restore() }
        let model = makeModel(storage: SettingsFixtureStorage())
        let host = makeHost(SettingsPageView(model: model, page: .aiSubtitles), size: NSSize(width: 620, height: 780))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)
        let ids = accessibilityIdentifiers(in: host.controller.view)
        let expected = ["settings-ai-translate", "settings-ai-source", "settings-ai-target",
                        "ai-browse-languages", "ai-refresh-languages"]
        XCTAssertEqual(ids.filter(expected.contains), expected)
        XCTAssertEqual(ids.contains("ai-speech-engine"), AISubtitleSupport.current == .translationAndSpeech)
        XCTAssertEqual(ids.contains("ai-translation-quality"), SubtitleLanguagePair.canPreferQuality)
        #if SEAT_OFFLINE_DEMO
        XCTAssertFalse(ids.contains("ai-download-speech"))
        XCTAssertFalse(ids.contains("ai-download-translation"))
        #endif
        XCTAssertFalse(ids.contains("player-ai-transcribe"))
        XCTAssertEqual(model.applicationPreferences.aiSubtitles, AISubtitleOptions())
        try savePreviewIfRequested(host.controller.view, name: "settings-ai-subtitles")
    }

    func testLanguageInspectionCanReturnAndFollowsOnlySavedSourceChanges() async throws {
        guard #available(macOS 15, *), LocalPlaybackEngine.isAvailable else {
            XCTAssertFalse(SettingsPage.availablePages.contains(.aiSubtitles))
            return
        }
        let restore = enableAccessibility()
        defer { restore() }
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let host = makeHost(SettingsPageView(model: model, page: .aiSubtitles), size: NSSize(width: 620, height: 570))
        let view = host.controller.view
        defer {
            if let sheet = host.window.attachedSheet { host.window.endSheet(sheet) }
            host.window.contentViewController = nil
            host.window.close()
        }
        host.window.orderFront(nil)
        try await settle(view)
        func press(_ id: String, in root: NSView) throws {
            let button = try element(id, in: root)
            XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true, id)
        }
        func table(in root: NSView) -> NSTableView? {
            if let table = root as? NSTableView { return table }
            return root.subviews.lazy.compactMap { table(in: $0) }.first
        }
        func inspectJapanese() async throws {
            try press("ai-browse-languages", in: view)
            for _ in 0..<80 where host.window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
            let sheet = try XCTUnwrap(host.window.attachedSheet?.contentView)
            try await settle(sheet)
            let list = try XCTUnwrap(table(in: sheet))
            let index = try XCTUnwrap(CaptionLanguage.allCases.firstIndex(of: .japanese))
            XCTAssertEqual(list.numberOfRows, CaptionLanguage.allCases.count)
            list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            try await settle(sheet)
            try press("ai-inspect-language", in: sheet)
            for _ in 0..<80 where host.window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
            try await settle(view)
            let message = try element("ai-inspecting-language", in: view)
            XCTAssertEqual(message.value(forKey: "accessibilityValue") as? String, "正在查看日语")
            XCTAssertEqual(storage.value.applicationPreferences.aiSubtitles, AISubtitleOptions())
        }
        try await inspectJapanese()
        try press("ai-return-to-default-language", in: view)
        try await settle(view)
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("ai-inspecting-language"))
        XCTAssertEqual(model.applicationPreferences.aiSubtitles.fallbackLanguage, .english)

        try await inspectJapanese()
        let source = ApplicationPreferenceBinding.value(\.aiSubtitles.fallbackLanguage, model: model)
        storage.failSaving = true
        source.wrappedValue = .french
        try await settle(view)
        XCTAssertEqual(source.wrappedValue, .english)
        XCTAssertEqual(storage.value.applicationPreferences.aiSubtitles.fallbackLanguage, .english)
        let inspection = try element("ai-inspecting-language", in: view)
        XCTAssertEqual(inspection.value(forKey: "accessibilityValue") as? String, "正在查看日语")
        XCTAssertTrue(accessibilityIdentifiers(in: view).contains("ai-return-to-default-language"))
        storage.failSaving = false
        source.wrappedValue = .french
        try await settle(view)
        XCTAssertEqual(storage.value.applicationPreferences.aiSubtitles.fallbackLanguage, .french)
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("ai-return-to-default-language"))
        XCTAssertFalse(accessibilityIdentifiers(in: view).contains("ai-inspecting-language"))
    }

    func testAISubtitlePanelRetainsIndividualAccessibleControlsInsideDock() async throws {
        guard #available(macOS 15, *) else {
            XCTAssertEqual(AISubtitleSupport.current, .none)
            return
        }
        let restore = enableAccessibility()
        defer { restore() }
        let connection = fixtureConnection()
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"m","Name":"Film","Type":"Movie"}"#.utf8))
        var defaults = ApplicationPreferences()
        defaults.aiSubtitles.translateByDefault = true
        let controller = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture"),
            applicationPreferences: defaults) { _, _ in true }
        let panel = AISubtitlePanel(controller: controller, session: controller.aiSubtitles)
            .buttonStyle(.plain).menuStyle(.button).menuIndicator(.hidden)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = makeHost(panel, size: NSSize(width: 358, height: 410), settings: false)
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)
        let ids = accessibilityIdentifiers(in: host.controller.view)
        let expected = ["player-ai-translate", "player-ai-source", "player-ai-target"]
        XCTAssertEqual(ids.filter(expected.contains), expected)
        XCTAssertEqual(ids.contains("ai-translation-quality"), SubtitleLanguagePair.canPreferQuality)
        XCTAssertEqual(ids.contains("player-ai-transcribe"), AISubtitleSupport.current == .translationAndSpeech)
        // This host disables automatic sizing, so NSView.fittingSize may be
        // zero even when a child is wider than the playback popover.
        let fitting = host.controller.sizeThatFits(in: NSSize(width: 720, height: 900))
        XCTAssertEqual(fitting.width, 358, accuracy: 1)
        XCTAssertGreaterThan(fitting.height, 100)
        XCTAssertLessThanOrEqual(fitting.height, 410)
        try savePreviewIfRequested(host.controller.view, name: "player-ai-subtitles")
    }

    func testPageResetPreservesOtherPagesAndSavedPersonalData() throws {
        XCTAssertTrue(SettingsPage.general.resetExplanation.contains("侧栏"))
        XCTAssertEqual(SettingsPage.controls.resetExplanation.contains("控制栏"), LocalPlaybackEngine.isAvailable)
        XCTAssertEqual(SettingsPage.controls.resetExplanation.contains("自动隐藏及延时"), LocalPlaybackEngine.isAvailable)
        var saved = SavedApplication()
        let connection = fixtureConnection()
        saved.connections = [connection]
        saved.selectedID = connection.id
        saved.deviceID = "settings-fixture-device"
        let film = FilmPlaybackPreferences(identity: .init(connection: connection, itemID: "film", mediaSourceID: "source"),
            subtitle: .off, presentation: .init(delaySeconds: 2, fontSize: 60, style: .boxed))
        let series = SeriesPlaybackPreferences(identity: .init(connection: connection, seriesID: "series"),
            settings: .init(introSeconds: 60, outroSeconds: 45))
        saved.playbackPreferences = [film]
        saved.seriesPlaybackPreferences = [series]
        let storage = SettingsFixtureStorage(saved)
        let model = makeModel(storage: storage)
        var custom = model.applicationPreferences
        custom.startupPage = .lastBrowsed
        custom.sidebarWidth = 300
        custom.sidebarCollapsed = true
        custom.defaultLibrarySort = .yearAscending
        custom.posterSize = .large
        custom.showRecentlyAdded = false
        custom.showHomeRecommendations = false
        custom.autoRotateHomeRecommendations = false
        custom.hideUnwatchedEpisodeOverview = true
        custom.autoPlayNextEpisode = false
        custom.preloadNextEpisode = true
        custom.playbackCache.mode = .custom
        custom.playbackCache.customMiB = 336
        custom.playbackCache.extendOnStalls = false
        custom.playbackCache.adaptiveStartup = false
        custom.suspendPreviewsWhenBuffering = false
        custom.showSeekPreviews = false
        custom.controlLayout = .init(order: [.audio, .volume], hidden: [.rate], showSeeking: false)
        custom.rememberVolume = false
        custom.resumeRewindSeconds = 10
        custom.pauseWhenMinimized = true
        custom.seekBackwardSeconds = 60
        custom.seekForwardSeconds = 30
        custom.autoHideControls = false
        custom.controlsHideDelay = 8
        custom.timeDisplay = .remaining
        custom.playbackWindowMode = .fullScreen
        custom.keepPlaybackWindowOnTop = true
        custom.subtitleMode = .off
        custom.preferredSubtitleLanguage = .japanese
        custom.preferredAudioLanguage = .english
        custom.subtitleFontSize = 72
        custom.subtitleStyle = .yellow
        custom.aiSubtitles.translateByDefault = true
        custom.aiSubtitles.target = .german
        custom.aiSubtitles.fallbackLanguage = .traditional
        custom.aiSubtitles.preferQuality = true
        let defaults = ApplicationPreferences()

        #if SEATSIX_SYSTEM_PLAYER
        let hasDecoderSettings = false
        XCTAssertEqual(SettingsPage.availablePages, [.general, .playback, .controls, .about])
        #else
        let hasDecoderSettings = true
        if #available(macOS 15, *) {
            XCTAssertEqual(SettingsPage.availablePages, [.general, .playback, .controls, .subtitles, .aiSubtitles, .about])
        } else {
            XCTAssertEqual(SettingsPage.availablePages, [.general, .playback, .controls, .subtitles, .about])
        }
        #endif

        for page in SettingsPage.availablePages {
            XCTAssertTrue(model.updateApplicationPreferences(custom))
            XCTAssertTrue(model.updateApplicationPreferences(page.restoringDefaults(in: model.applicationPreferences)))
            // Re-open the persisted model just as an installation with the other
            // decoder would. Both distributions read this same preference format.
            let persisted = try JSONEncoder().encode(storage.value)
            let reopened = try JSONDecoder().decode(SavedApplication.self, from: persisted)
            let actual = makeModel(storage: SettingsFixtureStorage(reopened)).applicationPreferences
            XCTAssertEqual(actual, model.applicationPreferences)
            let resetDecoderPlayback = page == .playback && hasDecoderSettings
            let resetDecoderControls = page == .controls && hasDecoderSettings
            XCTAssertEqual(actual.startupPage, page == .general ? defaults.startupPage : custom.startupPage)
            XCTAssertEqual(actual.sidebarWidth, page == .general ? defaults.sidebarWidth : custom.sidebarWidth)
            XCTAssertEqual(actual.sidebarCollapsed, page == .general ? defaults.sidebarCollapsed : custom.sidebarCollapsed)
            XCTAssertEqual(actual.posterSize, page == .general ? defaults.posterSize : custom.posterSize)
            XCTAssertEqual(actual.defaultLibrarySort, page == .general ? defaults.defaultLibrarySort : custom.defaultLibrarySort)
            XCTAssertEqual(actual.showRecentlyAdded, page == .general ? defaults.showRecentlyAdded : custom.showRecentlyAdded)
            XCTAssertEqual(actual.showHomeRecommendations, page == .general ? defaults.showHomeRecommendations : custom.showHomeRecommendations)
            XCTAssertEqual(actual.autoRotateHomeRecommendations, page == .general ? defaults.autoRotateHomeRecommendations : custom.autoRotateHomeRecommendations)
            XCTAssertEqual(actual.hideUnwatchedEpisodeOverview, page == .general ? defaults.hideUnwatchedEpisodeOverview : custom.hideUnwatchedEpisodeOverview)
            XCTAssertEqual(actual.autoPlayNextEpisode, page == .playback ? defaults.autoPlayNextEpisode : custom.autoPlayNextEpisode)
            #if SEAT_OFFLINE_DEMO
            XCTAssertEqual(actual.preloadNextEpisode, custom.preloadNextEpisode)
            #else
            XCTAssertEqual(actual.preloadNextEpisode, resetDecoderPlayback ? defaults.preloadNextEpisode : custom.preloadNextEpisode)
            #endif
            XCTAssertEqual(actual.playbackCache, resetDecoderPlayback ? defaults.playbackCache : custom.playbackCache)
            XCTAssertEqual(actual.suspendPreviewsWhenBuffering,
                           resetDecoderPlayback ? defaults.suspendPreviewsWhenBuffering : custom.suspendPreviewsWhenBuffering)
            XCTAssertEqual(actual.showSeekPreviews, resetDecoderControls ? defaults.showSeekPreviews : custom.showSeekPreviews)
            XCTAssertEqual(actual.controlLayout, resetDecoderControls ? defaults.controlLayout : custom.controlLayout)
            XCTAssertEqual(actual.rememberVolume, page == .playback ? defaults.rememberVolume : custom.rememberVolume)
            XCTAssertEqual(actual.resumeRewindSeconds, page == .playback ? defaults.resumeRewindSeconds : custom.resumeRewindSeconds)
            XCTAssertEqual(actual.pauseWhenMinimized, page == .playback ? defaults.pauseWhenMinimized : custom.pauseWhenMinimized)
            XCTAssertEqual(actual.seekBackwardSeconds, resetDecoderPlayback ? defaults.seekBackwardSeconds : custom.seekBackwardSeconds)
            XCTAssertEqual(actual.seekForwardSeconds, resetDecoderPlayback ? defaults.seekForwardSeconds : custom.seekForwardSeconds)
            XCTAssertEqual(actual.autoHideControls, resetDecoderControls ? defaults.autoHideControls : custom.autoHideControls)
            XCTAssertEqual(actual.controlsHideDelay, resetDecoderControls ? defaults.controlsHideDelay : custom.controlsHideDelay)
            XCTAssertEqual(actual.timeDisplay, resetDecoderControls ? defaults.timeDisplay : custom.timeDisplay)
            XCTAssertEqual(actual.playbackWindowMode, page == .controls ? defaults.playbackWindowMode : custom.playbackWindowMode)
            XCTAssertEqual(actual.keepPlaybackWindowOnTop, page == .controls ? defaults.keepPlaybackWindowOnTop : custom.keepPlaybackWindowOnTop)
            XCTAssertEqual(actual.subtitleMode, page == .subtitles ? defaults.subtitleMode : custom.subtitleMode)
            XCTAssertEqual(actual.preferredSubtitleLanguage, page == .subtitles ? defaults.preferredSubtitleLanguage : custom.preferredSubtitleLanguage)
            XCTAssertEqual(actual.preferredAudioLanguage, page == .subtitles ? defaults.preferredAudioLanguage : custom.preferredAudioLanguage)
            XCTAssertEqual(actual.subtitleFontSize, page == .subtitles ? defaults.subtitleFontSize : custom.subtitleFontSize)
            XCTAssertEqual(actual.subtitleStyle, page == .subtitles ? defaults.subtitleStyle : custom.subtitleStyle)
            var expectedAI = page == .aiSubtitles ? defaults.aiSubtitles : custom.aiSubtitles
            if !SubtitleLanguagePair.canPreferQuality { expectedAI.preferQuality = custom.aiSubtitles.preferQuality }
            XCTAssertEqual(actual.aiSubtitles, expectedAI)
            XCTAssertEqual(storage.value.connections.map(\.id), [connection.id])
            XCTAssertEqual(storage.value.selectedID, connection.id)
            XCTAssertEqual(storage.value.deviceID, "settings-fixture-device")
            XCTAssertEqual(storage.value.playbackPreferences, [film])
            XCTAssertEqual(storage.value.seriesPlaybackPreferences, [series])
        }
    }

    func testResetDoesNotOfferOrClearUnsupportedTranslationQuality() {
        var hiddenOnly = ApplicationPreferences()
        hiddenOnly.aiSubtitles.preferQuality = true
        let page = SettingsPage.aiSubtitles
        XCTAssertEqual(page.restoringDefaults(in: hiddenOnly, canPreferQuality: false), hiddenOnly)
        var visibleChanges = hiddenOnly
        visibleChanges.aiSubtitles.translateByDefault = true
        visibleChanges.aiSubtitles.target = .italian
        visibleChanges.aiSubtitles.fallbackLanguage = .german
        XCTAssertEqual(page.restoringDefaults(in: visibleChanges, canPreferQuality: false), hiddenOnly)
        XCTAssertEqual(page.restoringDefaults(in: visibleChanges, canPreferQuality: true), ApplicationPreferences())
    }

    func testPlayerSettingsUpgradeKeepsExistingPreferencesAndPreloadOptIn() throws {
        for json in [#"{"autoPlayNextEpisode":false,"controlsHideDelay":8}"#,
                     #"{"autoPlayNextEpisode":false,"controlsHideDelay":8,"controlLayout":true,"preloadNextEpisode":"yes","showSeekPreviews":2}"#] {
            let options = try JSONDecoder().decode(ApplicationPreferences.self, from: Data(json.utf8))
            XCTAssertEqual(options.controlsHideDelay, 8)
            XCTAssertFalse(options.autoPlayNextEpisode)
            XCTAssertFalse(options.preloadNextEpisode)
            XCTAssertEqual(options.playbackCache, PlaybackCacheSettings())
            XCTAssertTrue(options.suspendPreviewsWhenBuffering)
            XCTAssertTrue(options.showSeekPreviews)
            XCTAssertEqual(options.controlLayout, PlaybackControlLayout())
        }
    }

    func testCacheControlsPersistOnlyValidChangesAndStayOutOfSystemPlayer() async throws {
        let corrupted = Data(#"{"playbackCache":{"mode":"other","customMiB":200000,"extendOnStalls":false},"rememberVolume":false}"#.utf8)
        let restored = try JSONDecoder().decode(ApplicationPreferences.self, from: corrupted)
        XCTAssertEqual(restored.playbackCache.mode, .smart)
        XCTAssertEqual(restored.playbackCache.customMiB, 256)
        XCTAssertFalse(restored.playbackCache.extendOnStalls)
        XCTAssertTrue(restored.playbackCache.adaptiveStartup)
        let invalidStartup = Data(#"{"adaptiveStartup":"broken","extendOnStalls":false}"#.utf8)
        let recovered = try JSONDecoder().decode(PlaybackCacheSettings.self, from: invalidStartup)
        XCTAssertTrue(recovered.adaptiveStartup)
        XCTAssertFalse(recovered.extendOnStalls)
        XCTAssertFalse(restored.rememberVolume)
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        defer { app.accessibilitySetValue(previous, forAttribute: attribute) }
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let host = makeHost(SettingsPageView(model: model, page: .playback).background(Color(nsColor: .windowBackgroundColor)),
                            size: NSSize(width: 604, height: 850))
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.appearance = NSAppearance(named: .darkAqua)
        host.window.animationBehavior = .none
        host.window.orderFront(nil)
        let view = host.controller.view
        let mode = ApplicationPreferenceBinding.value(\.playbackCache.mode, model: model)
        var previewHeight: CGFloat?
        for choice in PlaybackCacheSettings.Mode.allCases {
            mode.wrappedValue = choice
            try await settle(view)
            var previewFrame: NSRect?
            let ids = accessibilityIdentifiers(in: view) { id, element in
                if id == "settings-cache-suspend-preview" { previewFrame = (element as AnyObject).accessibilityFrame?() }
            }
            let local = LocalPlaybackEngine.isAvailable
            XCTAssertEqual(ids.contains("settings-cache-mode"), local)
            XCTAssertEqual(ids.contains("settings-cache-extend"), local && choice == .smart)
            XCTAssertEqual(ids.contains("settings-cache-startup"), local && choice == .smart)
            XCTAssertEqual(ids.contains("settings-cache-limit"), local && choice == .custom)
            XCTAssertEqual(ids.contains("settings-cache-suspend-preview"), local)
            XCTAssertEqual(ids.contains("settings-cache-help"), local)
            XCTAssertEqual(ids.contains("settings-seek-backward"), local)
            XCTAssertEqual(ids.contains("settings-seek-forward"), local)
            if local {
                // Cache remains available after the UI overhaul without displacing
                // the seeking controls or wrapping the always-available checkbox.
                let backwards = try controlFrame("settings-seek-backward", in: view)
                let forwards = try controlFrame("settings-seek-forward", in: view)
                XCTAssertEqual(backwards.midY, forwards.midY, accuracy: 2)
                XCTAssertLessThan(backwards.maxX, forwards.minX)
                let frame = try XCTUnwrap(previewFrame)
                XCTAssertFalse(frame.isEmpty)
                if let previewHeight {
                    XCTAssertEqual(frame.height, previewHeight, accuracy: 1, "The \(choice) size control must not wrap the preview checkbox")
                } else {
                    previewHeight = frame.height
                }
            }
            XCTAssertEqual(storage.value.applicationPreferences.playbackCache.mode, choice)
            try savePreviewIfRequested(view, name: "cache-settings-\(choice.rawValue)")
        }
        let startup = ApplicationPreferenceBinding.value(\.playbackCache.adaptiveStartup, model: model)
        startup.wrappedValue = false
        let saved = try JSONEncoder().encode(storage.value.applicationPreferences)
        XCTAssertFalse(try JSONDecoder().decode(ApplicationPreferences.self, from: saved).playbackCache.adaptiveStartup)
        let size = ApplicationPreferenceBinding.value(\.playbackCache.customMiB, model: model)
        size.wrappedValue = 224
        storage.failSaving = true
        startup.wrappedValue = true
        XCTAssertFalse(startup.wrappedValue)
        size.wrappedValue = 512
        XCTAssertEqual(size.wrappedValue, 224)
        XCTAssertEqual(storage.value.applicationPreferences.playbackCache.customMiB, 224)
    }

    func testPlayerLayoutRejectsStaleWindowsAndMergesOnlyOnSuccessfulSave() async throws {
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let connection = fixtureConnection()
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"m","Name":"Film","Type":"Movie"}"#.utf8))
        let controller = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture")) { _, _ in true }
        model.bindControlLayout(to: controller)
        let changed = PlaybackControlLayout(order: [.audio], hidden: [.volume], showEpisodeNavigation: false)
        XCTAssertFalse(controller.setControlLayout(changed))
        model.player = controller
        var options = model.applicationPreferences
        options.preloadNextEpisode = true
        options.showSeekPreviews = false
        options.keepPlaybackWindowOnTop = true
        XCTAssertTrue(model.updateApplicationPreferences(options))
        storage.failSaving = true
        XCTAssertFalse(controller.setControlLayout(changed))
        XCTAssertEqual(controller.interfacePreferences, options)
        storage.failSaving = false
        XCTAssertTrue(controller.setControlLayout(changed))
        options.controlLayout = changed
        XCTAssertEqual(controller.interfacePreferences, options)
        XCTAssertEqual(storage.value.applicationPreferences, options)
        model.player = nil
        XCTAssertFalse(controller.setControlLayout(.init()))
        XCTAssertEqual(storage.value.applicationPreferences, options)
        await controller.stop()
    }

    func testLanguageBindingsKeepModeAndTrackChoicesIndependent() {
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let mode = ApplicationPreferenceBinding.value(\.subtitleMode, model: model)
        let subtitle = ApplicationPreferenceBinding.value(\.preferredSubtitleLanguage, model: model)
        let audio = ApplicationPreferenceBinding.value(\.preferredAudioLanguage, model: model)
        subtitle.wrappedValue = .japanese
        audio.wrappedValue = .english
        XCTAssertEqual(mode.wrappedValue, .mediaDefault, "Changing a preferred language must not silently replace media-default mode")
        mode.wrappedValue = .preferredLanguage
        XCTAssertEqual(subtitle.wrappedValue, .japanese)
        mode.wrappedValue = .off
        XCTAssertEqual(subtitle.wrappedValue, .japanese)
        XCTAssertEqual(audio.wrappedValue, .english)
        audio.wrappedValue = nil
        XCTAssertNil(storage.value.applicationPreferences.preferredAudioLanguage)
        XCTAssertEqual(storage.value.applicationPreferences.subtitleMode, .off)
    }

    func testSettingsDisplayFollowsTitleBarAcrossStackedAndAdjacentDisplays() {
        let upper = NSRect(x: -434, y: 1169, width: 2560, height: 1440)
        let lower = NSRect(x: 0, y: 0, width: 1800, height: 1169)
        let left = NSRect(x: -1280, y: 0, width: 1280, height: 720)
        let screens = [(upper, upper.insetBy(dx: 0, dy: 30)), (lower, lower.insetBy(dx: 0, dy: 39)), (left, left)]
        // Native Settings keeps its top edge at 1682 while the new tab grows.
        // At that point AppKit reports the display below the title bar.
        for height: CGFloat in [512, 744] {
            let window = NSRect(x: 447, y: 1682 - height, width: 620, height: height)
            XCTAssertEqual(SeatSettingsView.displayFrame(for: window, screens: screens, fallback: lower), screens[0].1)
        }
        let moved = NSRect(x: -310, y: 100, width: 620, height: 512)
        XCTAssertEqual(SeatSettingsView.displayFrame(for: moved.offsetBy(dx: -1, dy: 0), screens: screens, fallback: lower), left)
        XCTAssertEqual(SeatSettingsView.displayFrame(for: moved.offsetBy(dx: 1, dy: 0), screens: screens, fallback: left), screens[1].1)
        // A gap between displays or a disconnected display has no title-bar owner.
        let gap = NSRect(x: -800, y: 500, width: 620, height: 512)
        XCTAssertEqual(SeatSettingsView.displayFrame(for: gap, screens: screens, fallback: left), left)
        XCTAssertNil(SeatSettingsView.displayFrame(for: gap, screens: [], fallback: nil))
    }

    func testSettingsWindowFitsSelectedForm() async throws {
        _ = NSApplication.shared
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 1100)
        var heights = Set<CGFloat>()
        for page in SettingsPage.availablePages {
            let window = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 620, height: 500),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingController(rootView: SeatSettingsView(model: model, initialPage: page,
                                                                      visibleFrame: { _ in screen }))
            window.contentViewController = host
            defer { window.contentViewController = nil; window.close() }
            try await settle(host.view)
            window.setFrameTopLeftPoint(NSPoint(x: 80, y: 900))
            let original = window.frame
            heights.insert(original.height)
            for failed in [false, true, false] {
                storage.failSaving = failed
                var changed = model.applicationPreferences
                changed.showRecentlyAdded.toggle()
                _ = model.updateApplicationPreferences(changed)
                try await settle(host.view)
                let scroll = try XCTUnwrap(scrollViews(in: host.view).first { !$0.isHiddenOrHasHiddenAncestor })
                let document = try XCTUnwrap(scroll.documentView)
                XCTAssertEqual(document.frame.height, scroll.contentView.bounds.height, accuracy: 1,
                               "\(page) should fit its content without scrolling or excess empty space")
                XCTAssertEqual(window.frame.minX, original.minX)
                XCTAssertEqual(window.frame.maxY, original.maxY)
                if failed && page != .about {
                    XCTAssertGreaterThan(window.frame.height, original.height, "The save error needs its own space")
                } else {
                    XCTAssertEqual(window.frame.height, original.height, accuracy: 1)
                }
            }
        }
        XCTAssertGreaterThan(heights.count, 1)
    }

    func testSettingsWindowStaysOnScreenAndScrollsWhenNeeded() async throws {
        _ = NSApplication.shared
        let model = makeModel(storage: SettingsFixtureStorage())
        var screen = NSRect(x: 0, y: 140, width: 1200, height: 320)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 620, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: SeatSettingsView(model: model, initialPage: .playback,
                                                                  visibleFrame: { _ in screen }))
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        try await settle(host.view)
        let scroll = try XCTUnwrap(scrollViews(in: host.view).first { !$0.isHiddenOrHasHiddenAncestor })
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(screen.contains(window.frame))
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
        let last = NSRect(x: 0, y: document.bounds.maxY - 1, width: 1, height: 1)
        document.scrollToVisible(last)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        screen.size.height = 1000
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        try await settle(host.view)
        XCTAssertTrue(screen.contains(window.frame))
        XCTAssertEqual(document.frame.height, scroll.contentView.bounds.height, accuracy: 1)
        screen.size.height = 320
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await settle(host.view)
        XCTAssertTrue(screen.contains(window.frame))
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
    }

    func testSettingsWindowToolbarTabsResize() async throws {
        _ = NSApplication.shared
        let model = makeModel(storage: SettingsFixtureStorage())
        let window = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 620, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let screen = NSRect(x: 0, y: 120, width: 1440, height: 1100)
        let below = screen.offsetBy(dx: 0, dy: -screen.height)
        let host = NSHostingController(rootView: SeatSettingsView(model: model, visibleFrame: { window in
            let reported = window.frame.minY < screen.minY ? below : screen
            return SeatSettingsView.displayFrame(for: window.frame, screens: [(screen, screen), (below, below)],
                                                  fallback: reported)
        }))
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        try await settle(host.view)
        func find(_ view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl { return control }
            return view.subviews.compactMap(find).first
        }
        let tabs = try XCTUnwrap(window.toolbar?.items.compactMap(\.view).compactMap(find).first)
        XCTAssertTrue(window.styleMask.contains(.miniaturizable))
        XCTAssertEqual(window.standardWindowButton(.miniaturizeButton)?.isEnabled, true)
        window.setFrameTopLeftPoint(NSPoint(x: 100, y: 950))
        let original = window.frame
        var heights: [Int: CGFloat] = [:]
        XCTAssertEqual(tabs.segmentCount, SettingsPage.availablePages.count)
        func select(_ i: Int) async throws {
            tabs.selectedSegment = i
            XCTAssertTrue(tabs.sendAction(tabs.action, to: tabs.target))
            try await settle(host.view)
        }
        for i in Array(SettingsPage.availablePages.indices) + [0] {
            try await select(i)
            let scroll = try XCTUnwrap(scrollViews(in: host.view).first { !$0.isHiddenOrHasHiddenAncestor })
            let document = try XCTUnwrap(scroll.documentView)
            heights[i] = window.frame.height
            XCTAssertEqual(window.frame.maxY, original.maxY)
            XCTAssertEqual(window.frame.width, 620, accuracy: 1)
            XCTAssertEqual(window.title, "设置")
            XCTAssertTrue(window.styleMask.contains(.miniaturizable))
            XCTAssertEqual(document.frame.height, scroll.contentView.bounds.height, accuracy: 1)
            if SettingsPage.availablePages[i] == .playback, LocalPlaybackEngine.isAvailable {
                let mode = ApplicationPreferenceBinding.value(\.playbackCache.mode, model: model)
                for choice in PlaybackCacheSettings.Mode.allCases.reversed() {
                    mode.wrappedValue = choice
                    try await settle(host.view)
                    XCTAssertEqual(window.frame.maxY, original.maxY, "Changing \(choice) moved the settings toolbar")
                    XCTAssertEqual(document.frame.height, scroll.contentView.bounds.height, accuracy: 1)
                }
            }
        }
        XCTAssertGreaterThan(Set(heights.values).count, 1)
        XCTAssertEqual(window.frame.height, original.height, accuracy: 1)

        let shortest = try XCTUnwrap(heights.min { $0.value < $1.value })
        let tallest = try XCTUnwrap(heights.max { $0.value < $1.value })
        try await select(shortest.key)
        window.setFrameOrigin(NSPoint(x: 100, y: screen.minY + 1))
        try await select(tallest.key)
        XCTAssertEqual(window.frame.height, tallest.value, accuracy: 1)
        XCTAssertEqual(window.frame.minY, screen.minY, accuracy: 1, "Grow upward just enough to stay on the title-bar display")
        XCTAssertEqual(window.frame.minX, 100, accuracy: 1)
    }

    func testEverySettingsPageFitsItsWindowIncludingSaveError() async throws {
        _ = NSApplication.shared
        let storage = SettingsFixtureStorage()
        let model = makeModel(storage: storage)
        var languagePreferences = model.applicationPreferences
        languagePreferences.subtitleMode = .preferredLanguage
        languagePreferences.preferredAudioLanguage = .cantonese
        XCTAssertTrue(model.updateApplicationPreferences(languagePreferences))
        let size = NSSize(width: 620, height: 500)
        for page in SettingsPage.availablePages {
            let host = NSHostingController(rootView: SeatSettingsView(model: model, initialPage: page,
                visibleFrame: { _ in NSRect(origin: .zero, size: size) }))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            defer { window.contentViewController = nil; window.close() }
            for failed in [false, true] {
                storage.failSaving = failed
                var changed = model.applicationPreferences
                changed.showRecentlyAdded.toggle()
                _ = model.updateApplicationPreferences(changed)
                try await settle(host.view)
                let fitting = host.sizeThatFits(in: size)
                XCTAssertLessThanOrEqual(fitting.width, size.width + 1)
                XCTAssertLessThanOrEqual(fitting.height, size.height + 1)
                XCTAssertLessThanOrEqual(window.frame.height, size.height + 1)
                for scroll in scrollViews(in: host.view) {
                    guard let document = scroll.documentView else { continue }
                    XCTAssertLessThanOrEqual(document.frame.width, scroll.contentView.bounds.width + 1,
                                             "Settings controls must fit without horizontal clipping")
                }
                try savePreviewIfRequested(host.view, name: "settings-\(page.rawValue)\(failed ? "-error" : "")")
            }
        }
    }

    func testSettingsEntryIsAvailableWithoutAConnection() async throws {
        let restore = enableAccessibility()
        defer { restore() }
        let model = makeModel(storage: SettingsFixtureStorage())
        XCTAssertNil(model.connection)
        let host = makeHost(SeatRootView(model: model), size: NSSize(width: 930, height: 650), settings: false)
        defer { host.window.contentViewController = nil; host.window.close() }
        host.window.orderFront(nil)
        try await settle(host.controller.view)
        let identifiers = accessibilityIdentifiers(in: host.controller.view)
        XCTAssertTrue(identifiers.contains("navigation-home"))
        XCTAssertTrue(identifiers.contains("navigation-settings"))
    }

    func testHidingRecentItemsClampsHomeReturnPosition() async throws {
        _ = NSApplication.shared
        let connection = fixtureConnection()
        var saved = SavedApplication()
        saved.connections = [connection]; saved.selectedID = connection.id
        let model = makeModel(storage: SettingsFixtureStorage(saved))
        model.libraries = try JSONDecoder().decode([MediaLibrary].self,
            from: Data(#"[{"Id":"movies","Name":"合成电影","CollectionType":"movies"}]"#.utf8))
        model.selectedLibraryID = "movies"
        model.items = try (0..<24).map { index in
            try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: [
                "Id": "settings-movie-\(index)", "Name": "合成影片 \(index)", "Type": "Movie",
                "DateCreated": "2026-10-24T12:00:00Z", "UserData": ["PlaybackPositionTicks": 120000000]
            ]))
        }
        model.continuing = Array(model.items.prefix(3))
        model.total = model.items.count
        let host = makeHost(SeatRootView(model: model), size: NSSize(width: 930, height: 650), settings: false)
        defer { host.window.contentViewController = nil; host.window.close() }
        try await settle(host.controller.view)
        let candidates = scrollViews(in: host.controller.view).filter {
            $0.contentView.bounds.width > 500 && ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 50
        }
        let home = try XCTUnwrap(candidates.min { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) })
        let oldMaximum = try XCTUnwrap(home.documentView).bounds.height - home.contentView.bounds.height
        XCTAssertGreaterThan(oldMaximum, 50)
        home.contentView.scroll(to: NSPoint(x: 0, y: oldMaximum))
        home.reflectScrolledClipView(home.contentView)
        try await settle(host.controller.view)
        model.detail = model.items[0]
        try await settle(host.controller.view)
        ApplicationPreferenceBinding.value(\.showRecentlyAdded, model: model).wrappedValue = false
        model.dismissDetail()
        try await settle(host.controller.view)
        try await Task.sleep(for: .milliseconds(150))
        let newMaximum = max(0, try XCTUnwrap(home.documentView).bounds.height - home.contentView.bounds.height)
        XCTAssertLessThan(newMaximum, oldMaximum)
        XCTAssertGreaterThanOrEqual(home.contentView.bounds.origin.y, 0)
        XCTAssertLessThanOrEqual(home.contentView.bounds.origin.y, newMaximum + 1)
    }

    private func fixtureConnection() -> ServerConnection {
        ServerConnection(kind: .emby, name: "设置验收", baseURL: URL(string: "https://never-request.invalid")!,
                         serverID: "fixture", userID: "fixture", username: "fixture", libraryIDs: ["movies"])
    }

    private func makeModel(storage: SettingsFixtureStorage) -> ApplicationModel {
        ApplicationModel(storage: storage,
            credentials: CredentialAccess(read: { _ in throw ApplicationPersistenceError.unavailable }, save: { _, _ in }, remove: { _ in }),
            subtitleArchive: SubtitleArchive(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("seat-settings-unused-\(UUID().uuidString)", isDirectory: true)))
    }

    private func enableAccessibility() -> () -> Void {
        let app = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(attribute) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: attribute)
        return { app.accessibilitySetValue(previous, forAttribute: attribute) }
    }

    private func makeHost<V: View>(_ view: V, size: NSSize, settings: Bool = true) -> (controller: NSHostingController<AnyView>, window: NSWindow) {
        let content = settings ? AnyView(view.modifier(SettingsAppearance()))
                               : AnyView(view.preferredColorScheme(.dark).tint(SeatStyle.accent))
        let controller = NSHostingController(rootView: AnyView(content.transaction { $0.disablesAnimations = true }))
        controller.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        controller.view.frame = NSRect(origin: .zero, size: size)
        return (controller, window)
    }

    private func settle(_ view: NSView) async throws {
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        view.layoutSubtreeIfNeeded()
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    private func element(_ identifier: String, in view: NSView) throws -> NSObject {
        var match: NSObject?
        let ids = accessibilityIdentifiers(in: view) { id, element in
            if id == identifier { match = element }
        }
        return try XCTUnwrap(match, "Missing \(identifier) in \(ids)")
    }

    private func controlFrame(_ identifier: String, in view: NSView) throws -> NSRect {
        let control = try element(identifier, in: view)
        let frame = try XCTUnwrap(control.value(forKey: "accessibilityFrame") as? NSValue, identifier).rectValue
        XCTAssertFalse(frame.isEmpty, identifier)
        return frame
    }

    private func accessibilityIdentifiers(in view: NSView, role: NSAccessibility.Role? = nil,
                                          inspect: (String, NSObject) -> Void = { _, _ in }) -> [String] {
        var visited: Set<ObjectIdentifier> = []
        var identifiers: [String] = []
        func walk(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            // SwiftUI exposes hosted accessibility nodes through AppKit selectors.
            // Some of those nodes do not declare NSAccessibilityProtocol conformance.
            if element.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               let identifier = element.value(forKey: "accessibilityIdentifier") as? String {
                if !identifiers.contains(identifier), role == nil || (element as AnyObject).accessibilityRole?() == role {
                    identifiers.append(identifier)
                    inspect(identifier, element)
                }
            }
            if element.responds(to: NSSelectorFromString("accessibilityChildren")),
               let children = element.value(forKey: "accessibilityChildren") as? [NSObject] {
                children.forEach(walk)
            }
        }
        walk(view)
        return identifiers
    }

    private func savePreviewIfRequested(_ view: NSView, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["SEATSIX_UI_PREVIEW_DIRECTORY"], directory.hasPrefix("/") else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url.appendingPathComponent("\(name).png"))
    }
}

private final class SettingsFixtureStorage: ApplicationPersisting {
    var value: SavedApplication
    var failSaving = false
    init(_ value: SavedApplication = SavedApplication()) { self.value = value }
    func load() throws -> SavedApplication { value }
    func save(_ data: SavedApplication) throws {
        if failSaving { throw ApplicationPersistenceError.saveFailed }
        value = data
    }
}
