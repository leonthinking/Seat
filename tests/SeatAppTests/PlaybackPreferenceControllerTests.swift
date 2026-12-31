import AppKit
import SwiftUI
import XCTest
import SeatCore
import SeatPlayback
@testable import SeatApp

@MainActor
final class PlaybackPreferenceControllerTests: XCTestCase {
    private func pausedCaptionPlayer(at seconds: Double = 3) async throws -> (NativePlaybackController, LocalPlaybackEngine) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let movie = try fixture(directory, languageTracks: true)
        let connection = ServerConnection(kind: .emby, name: "test", baseURL: URL(string: "https://example.test")!,
                                          serverID: "s", userID: "u", username: "test")
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"e1","Name":"Episode","Type":"Episode","SeriesId":"s1"}"#.utf8))
        var defaults = ApplicationPreferences()
        defaults.subtitleMode = .preferredLanguage
        defaults.preferredSubtitleLanguage = .english
        defaults.aiSubtitles.target = .simplified
        let session = AISubtitleSession(defaults: defaults, recognize: { url, id, _, speech in
            XCTAssertEqual(url, movie)
            return [.init(start: 0, end: 10, text: "\(id) \(speech.language.speechLocale.identifier)")]
        }, checkTranslation: { _ in .installed })
        let controller = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "fixture"),
            applicationPreferences: defaults, aiSubtitles: session) { _, _ in true }
        let engine = try LocalPlaybackEngine()
        engine.setVolume(0)
        try await engine.load(url: movie, startSeconds: seconds)
        await controller.restorePreferences(engine: engine, mediaSourceID: "cut", streamURL: movie)
        controller.preparing = false
        controller.startLocalPlaybackUpdates()
        controller.sample()
        return (controller, engine)
    }

    private func waitFor(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < limit else {
                XCTFail("Timed out waiting for the paused player to update", file: file, line: line)
                throw LocalPlaybackError.timeout
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testPausedAISubtitlesUseCurrentTracksAndClearBeforeEpisodeSwitch() async throws {
        _ = NSApplication.shared
        guard LocalPlaybackEngine.isAvailable, #available(macOS 15, *) else {
            XCTAssertFalse(SettingsPage.availablePages.contains(.aiSubtitles))
            return
        }
        let (controller, engine) = try await pausedCaptionPlayer()
        defer { engine.shutdown() }
        let session = controller.aiSubtitles
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertTrue(controller.canExportFrame)
        try await waitFor { engine.snapshot.subtitleText == "Embedded caption" }
        XCTAssertFalse(session.selection.enabled)
        XCTAssertNil(session.translationRequest)
        var enabled = session.selection
        enabled.translate = true
        var selectionPublished = false
        let observation = controller.objectWillChange.sink { selectionPublished = true }
        controller.configureAISubtitles(enabled)
        observation.cancel()
        XCTAssertTrue(selectionPublished, "Changing the selection must also update the paused player's menu")
        try await waitFor { session.translationRequest != nil }
        let first = try XCTUnwrap(session.translationRequest)
        XCTAssertEqual(first.text, "Embedded caption")
        XCTAssertEqual(first.pair.source, .english)
        await controller.selectSubtitleTrack(try XCTUnwrap(engine.snapshot.subtitleTracks.first { $0.language == "jpn" }?.id))
        try await waitFor { session.translationRequest?.pair.source == .japanese && session.translationRequest?.text == "日本語の字幕" }
        let second = try XCTUnwrap(session.translationRequest)
        session.finish(first, result: "过期")
        XCTAssertNil(session.translatedText)
        session.finish(second, result: "切换后字幕")
        XCTAssertEqual(session.translatedText, "切换后字幕")
        XCTAssertEqual(controller.captionSource, .language(second.pair.source))
        XCTAssertFalse(controller.playbackDefaults.aiSubtitles.translateByDefault)

        // Measure a real hosted player with an episode header, a persistent
        // progress warning and the controls on either edge of a narrow window.
        controller.markUncertain()
        controller.nextEpisodeMessage = "下一集加载失败，请稍后重试。"
        let interaction = PlaybackInteractionController()
        var frames: [String: CGRect] = [:]
        let host = NSHostingController(rootView: PlaybackContent(controller: controller, interaction: interaction)
            .background(SeatSidebarGeometry(id: "stage"))
            .onControlFramesChange { frames = $0 })
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 460),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.setContentSize(.init(width: 320, height: 460))
        window.orderFront(nil)
        defer { window.contentViewController = nil; window.close() }
        for top in [true, false] {
            interaction.controlsAtTop = top
            for _ in 0..<4 {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            let dock = try XCTUnwrap(frames["hud-dock"])
            let caption = try XCTUnwrap(frames["ai-caption-block"])
            let warning = try XCTUnwrap(frames["player-sync-warning"])
            let stage = try XCTUnwrap(frames["stage"])
            XCTAssertEqual(stage.size, NSSize(width: 320, height: 460))
            XCTAssertTrue(stage.contains(caption), "stage \(stage), caption \(caption), warning \(warning), dock \(dock)")
            XCTAssertGreaterThan(caption.minY, warning.maxY)
            if top { XCTAssertGreaterThan(caption.minY, dock.maxY) }
            else { XCTAssertLessThan(caption.maxY, dock.minY) }
        }
        // A normal playback window has no external frame observer. Only the
        // header (including the warning) should constrain the preview surface.
        let stageBounds = try XCTUnwrap(frames["stage"])
        let warningBottom = try XCTUnwrap(frames["player-sync-warning"]).maxY - stageBounds.minY
        let captionTop = try XCTUnwrap(frames["ai-caption-block"]).minY - stageBounds.minY
        let plain = NSHostingController(rootView: PlaybackStage(controller: controller, interaction: interaction) {
            Color.clear
        })
        plain.sizingOptions = []
        window.contentViewController = plain
        window.setContentSize(stageBounds.size)
        func preview(in node: NSView) -> PlaybackPreviewSurface? {
            if let surface = node as? PlaybackPreviewSurface { return surface }
            for child in node.subviews {
                if let surface = preview(in: child) { return surface }
            }
            return nil
        }
        try await waitFor {
            let view = plain.view
            view.layoutSubtreeIfNeeded()
            guard let surface = preview(in: view) else { return false }
            let bounds = surface.convert(surface.bounds, to: view)
            let top = view.isFlipped ? bounds.minY : view.bounds.height - bounds.maxY
            return top >= warningBottom - 1 && top <= captionTop + 1
                && abs(top + bounds.height - stageBounds.height) <= 1
        }
        if #available(macOS 26, *) {
            enabled.translate = false
            enabled.transcribe = true
            controller.configureAISubtitles(enabled)
            try await waitFor { session.speechText == "1 en-US" }
            await controller.selectAudioTrack(try XCTUnwrap(engine.snapshot.audioTracks.last?.id))
            try await waitFor { session.speechText == "2 fr-FR" }
            XCTAssertEqual(controller.captionSource, .language(.french))
            XCTAssertNil(session.translatedText)
        }
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, 3, accuracy: 0.15)
        _ = controller.beginEpisodeSwitch()
        XCTAssertFalse(controller.canExportFrame)
        XCTAssertNil(session.speechText)
        XCTAssertNil(session.translatedText)
        XCTAssertFalse(controller.canConfigureSubtitles)
        controller.sample()
        XCTAssertNil(session.translationRequest)
        await controller.stop()
        XCTAssertFalse(controller.canConfigureSubtitles)
    }

    func testPausedRapidCaptionSwitchesNeverSubmitTextFromAnotherTrack() async throws {
        _ = NSApplication.shared
        guard LocalPlaybackEngine.isAvailable, #available(macOS 15, *) else { return }
        let (controller, engine) = try await pausedCaptionPlayer()
        defer { engine.shutdown() }
        let session = controller.aiSubtitles
        let english = try XCTUnwrap(engine.snapshot.subtitleTracks.first { $0.language == "eng" })
        let japanese = try XCTUnwrap(engine.snapshot.subtitleTracks.first { $0.language == "jpn" })
        // Capture every intermediate request, even when the final one is correct.
        var requests = [SubtitleTranslationRequest]()
        let observation = session.$translationRequest.sink { if let request = $0 { requests.append(request) } }
        defer { observation.cancel() }
        var enabled = session.selection
        enabled.translate = true
        controller.configureAISubtitles(enabled)
        try await waitFor { session.translationRequest?.pair.source == .english }
        let original = try XCTUnwrap(session.translationRequest)
        for _ in 0..<8 {
            await controller.selectSubtitleTrack(japanese.id)
            XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, japanese.id)
            await controller.selectSubtitleTrack(english.id)
            XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, english.id)
        }
        await controller.selectSubtitleTrack(nil)
        XCTAssertNil(session.translationRequest)
        XCTAssertNil(session.translatedText)
        await controller.selectSubtitleTrack(japanese.id)
        try await waitFor { session.translationRequest?.text == "日本語の字幕" }
        XCTAssertEqual(session.translationRequest?.pair.source, .japanese)
        session.finish(original, result: "过期")
        XCTAssertNil(session.translatedText)
        for request in requests {
            XCTAssertEqual(request.text, request.pair.source == .japanese ? "日本語の字幕" : "Embedded caption")
        }
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, 3, accuracy: 0.15)
        await controller.stop()
    }

    func testPausedSubtitleGapAndIdenticalTextOnDifferentTracks() async throws {
        _ = NSApplication.shared
        guard LocalPlaybackEngine.isAvailable, #available(macOS 15, *) else { return }
        let (controller, engine) = try await pausedCaptionPlayer(at: 6)
        defer { engine.shutdown() }
        let session = controller.aiSubtitles
        let english = try XCTUnwrap(engine.snapshot.subtitleTracks.first { $0.language == "eng" })
        let japanese = try XCTUnwrap(engine.snapshot.subtitleTracks.first { $0.language == "jpn" })
        var enabled = session.selection
        enabled.translate = true
        controller.configureAISubtitles(enabled)
        try await waitFor { session.translationRequest?.pair.source == .english }
        let first = try XCTUnwrap(session.translationRequest)
        session.finish(first, result: "上一句")
        var gapRequests = [SubtitleTranslationRequest]()
        let observation = session.$translationRequest.sink { if let request = $0 { gapRequests.append(request) } }
        await controller.selectSubtitleTrack(japanese.id)
        XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, japanese.id)
        // Wait for a confirmed blank cue, not a pending read (nil).
        try await waitFor { engine.snapshot.subtitleText == "" }
        observation.cancel()
        XCTAssertTrue(gapRequests.isEmpty)
        XCTAssertNil(session.translatedText)
        await controller.seek(to: 9)
        try await waitFor { session.translationRequest?.pair.source == .japanese }
        let shared = try XCTUnwrap(session.translationRequest)
        XCTAssertEqual(shared.text, "Embedded caption")
        for track in [english, japanese, english] {
            let previous = session.translationRequest?.id
            await controller.selectSubtitleTrack(track.id)
            let source: CaptionLanguage = track.id == english.id ? .english : .japanese
            try await waitFor { session.translationRequest?.pair.source == source }
            XCTAssertEqual(session.translationRequest?.text, shared.text)
            XCTAssertNotEqual(session.translationRequest?.id, previous)
        }
        session.finish(shared, result: "过期")
        XCTAssertNil(session.translatedText)
        XCTAssertTrue(engine.snapshot.paused)
        await controller.stop()
    }

    func testApplicationDefaultsFieldOverridesResetAndSessionSnapshot() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try fixture(directory)
        let connection = ServerConnection(kind: .emby, name: "test", baseURL: URL(string: "https://example.test")!, serverID: "s", userID: "u", username: "test")
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"movie","Name":"Test","Type":"Movie"}"#.utf8))
        var saved = FilmPlaybackPreferences(identity: .init(connection: connection, itemID: item.id, mediaSourceID: "source"))
        let access = PlaybackPreferencesAccess(load: { _ in saved }, save: { saved = $0 },
            archive: { _ in throw SubtitleArchiveError.unavailable }, url: { _ in throw SubtitleArchiveError.invalidReference }, discard: { _ in })
        var defaults = ApplicationPreferences()
        defaults.subtitleMode = .off
        defaults.subtitleFontSize = 60
        defaults.subtitleStyle = .boxed
        defaults.autoPlayNextEpisode = false
        func controller(defaults: ApplicationPreferences) async throws -> NativePlaybackController {
            let value = NativePlaybackController(item: item, connection: connection,
                client: MediaServerClient(connection: connection, token: "", deviceID: "test"), applicationPreferences: defaults) { _, _ in true }
            value.preferenceAccess = access
            let engine = try LocalPlaybackEngine(); engine.setVolume(0)
            try await engine.load(url: movie, startSeconds: 3)
            // Establish a selected media track so the default-off assertion is meaningful.
            try await engine.selectSubtitleTrack(id: try XCTUnwrap(engine.snapshot.subtitleTracks.first?.id))
            await value.restorePreferences(engine: engine, mediaSourceID: "source")
            value.preparing = false
            return value
        }
        let first = try await controller(defaults: defaults)
        let engine = try XCTUnwrap(first.localEngine)
        XCTAssertEqual(first.subtitlePresentation, SubtitlePresentation(fontSize: 60, style: .boxed))
        XCTAssertNil(engine.snapshot.selectedSubtitleTrackID)
        XCTAssertFalse(first.autoPlayNextEpisode)
        await first.selectAudioTrack(try XCTUnwrap(engine.snapshot.audioTracks.last?.id))
        XCTAssertNil(saved.subtitleFontSizeOverride)
        XCTAssertNil(saved.subtitleStyleOverride)
        await first.setSubtitleDelay(2)
        XCTAssertNil(saved.subtitleFontSizeOverride)
        XCTAssertNil(saved.subtitleStyleOverride)
        await first.setSubtitleFontSize(48)
        XCTAssertEqual(saved.subtitleFontSizeOverride, 48)
        XCTAssertNil(saved.subtitleStyleOverride)
        await first.setSubtitleStyle(.yellow)
        let subtitleID = try XCTUnwrap(engine.snapshot.subtitleTracks.first?.id)
        await first.selectSubtitleTrack(subtitleID)
        let savedAudio = saved.audio, savedSubtitle = saved.subtitle
        var changedDefaults = defaults
        changedDefaults.subtitleFontSize = 72
        changedDefaults.subtitleStyle = .original
        first.updateInterfacePreferences(changedDefaults)
        XCTAssertEqual(first.interfacePreferences, changedDefaults)
        XCTAssertEqual(first.playbackDefaults, defaults)
        var invalidInterface = changedDefaults
        invalidInterface.seekBackwardSeconds = .infinity
        invalidInterface.seekForwardSeconds = -.infinity
        invalidInterface.controlsHideDelay = .nan
        first.updateInterfacePreferences(invalidInterface)
        XCTAssertEqual(first.interfacePreferences.seekBackwardSeconds, 10)
        XCTAssertEqual(first.interfacePreferences.seekForwardSeconds, 10)
        XCTAssertEqual(first.interfacePreferences.controlsHideDelay, 3)
        XCTAssertEqual(first.playbackDefaults, defaults)
        XCTAssertEqual(first.subtitlePresentation, SubtitlePresentation(delaySeconds: 2, fontSize: 48, style: .yellow),
                       "Changing application preferences must not change the active playback session")
        await first.useApplicationSubtitleDefaults()
        XCTAssertEqual(first.subtitlePresentation, SubtitlePresentation(delaySeconds: 2, fontSize: 60, style: .boxed))
        XCTAssertNil(saved.subtitleFontSizeOverride)
        XCTAssertNil(saved.subtitleStyleOverride)
        XCTAssertEqual(saved.audio, savedAudio)
        XCTAssertEqual(saved.subtitle, savedSubtitle)
        XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, subtitleID)
        await first.stop()

        // A genuinely new session receives changed defaults, while the explicit
        // single-film subtitle selection still takes priority over default-off.
        let second = try await controller(defaults: changedDefaults)
        XCTAssertEqual(second.subtitlePresentation, SubtitlePresentation(delaySeconds: 2, fontSize: 72, style: .original))
        XCTAssertEqual(second.localEngine?.snapshot.selectedSubtitleTrackID, subtitleID)
        XCTAssertNil(second.trackMessage)
        await second.stop()
    }

    func testApplicationDefaultsApplyWithoutPreferenceStorage() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try fixture(directory)
        let connection = ServerConnection(kind: .emby, name: "test", baseURL: URL(string: "https://example.test")!, serverID: "s", userID: "u", username: "test")
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"movie","Name":"Test","Type":"Movie"}"#.utf8))
        var defaults = ApplicationPreferences()
        defaults.subtitleFontSize = 72
        defaults.subtitleStyle = .yellow
        for mode in DefaultSubtitleMode.allCases {
            defaults.subtitleMode = mode
            let controller = NativePlaybackController(item: item, connection: connection,
                client: MediaServerClient(connection: connection, token: "", deviceID: "test"), applicationPreferences: defaults) { _, _ in true }
            let engine = try LocalPlaybackEngine(); engine.setVolume(0)
            try await engine.load(url: movie, startSeconds: 3)
            let subtitleID = try XCTUnwrap(engine.snapshot.subtitleTracks.first?.id)
            try await engine.selectSubtitleTrack(id: subtitleID)
            await controller.restorePreferences(engine: engine, mediaSourceID: "source")
            controller.preparing = false
            XCTAssertEqual(controller.subtitlePresentation, SubtitlePresentation(fontSize: 72, style: .yellow))
            XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, mode == .off ? nil : subtitleID)
            await controller.setSubtitleDelay(-1)
            await controller.setSubtitleStyle(.boxed)
            await controller.useApplicationSubtitleDefaults()
            XCTAssertEqual(controller.subtitlePresentation, SubtitlePresentation(delaySeconds: -1, fontSize: 72, style: .yellow))
            await controller.stop()
        }
    }

    func testSelectionsAppearanceOffAndArchivedSubtitleSurviveFreshControllers() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try fixture(directory)
        let connection = ServerConnection(kind: .emby, name: "test", baseURL: URL(string: "https://example.test")!, serverID: "s", userID: "u", username: "test")
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"movie","Name":"Test","Type":"Movie"}"#.utf8))
        let archive = SubtitleArchive(directory: directory.appendingPathComponent("archive"))
        var saved = FilmPlaybackPreferences(identity: .init(connection: connection, itemID: item.id, mediaSourceID: "source"))
        let storage = try ApplicationStorage(directory: directory.appendingPathComponent("application"))
        var initial = SavedApplication(); initial.connections = [connection]; initial.playbackPreferences = [saved]
        try storage.save(initial)
        var failSave = false
        let access = PlaybackPreferencesAccess(load: { _ in
            // Each fresh controller reads a fresh disk snapshot.
            (try? storage.load().playbackPreferences.first) ?? saved
        }, save: { value in
            if failSave { throw ApplicationPersistenceError.saveFailed }
            var state = try storage.load()
            state.playbackPreferences = [value]
            try storage.save(state)
            saved = try XCTUnwrap(storage.load().playbackPreferences.first)
        }, archive: { try await archive.archive(url: $0, connectionID: connection.id) }, url: { try archive.url(for: $0) }, discard: { archive.discard($0) })
        func controller() async throws -> NativePlaybackController {
            let value = NativePlaybackController(item: item, connection: connection, client: MediaServerClient(connection: connection, token: "", deviceID: "test")) { _, _ in true }
            value.preferenceAccess = access
            let engine = try LocalPlaybackEngine(); engine.setVolume(0)
            try await engine.load(url: movie, startSeconds: 3)
            await value.restorePreferences(engine: engine, mediaSourceID: "source")
            value.preparing = false
            return value
        }
        let first = try await controller()
        let firstEngine = try XCTUnwrap(first.localEngine)
        let audio = try XCTUnwrap(firstEngine.snapshot.audioTracks.last)
        let subtitle = try XCTUnwrap(firstEngine.snapshot.subtitleTracks.first)
        await first.selectAudioTrack(audio.id)
        await first.selectSubtitleTrack(subtitle.id)
        let presentation = SubtitlePresentation(delaySeconds: 1.5, fontSize: 60, style: .yellow)
        await first.setSubtitlePresentation(presentation)
        XCTAssertEqual(saved.presentation, presentation)
        XCTAssertNotNil(saved.audio)
        XCTAssertNotNil(saved.subtitle)
        await first.stop()

        let second = try await controller()
        let secondEngine = try XCTUnwrap(second.localEngine)
        XCTAssertEqual(secondEngine.snapshot.selectedAudioTrackID, audio.id)
        XCTAssertEqual(secondEngine.snapshot.selectedSubtitleTrackID, subtitle.id)
        XCTAssertEqual(secondEngine.snapshot.subtitlePresentation, presentation)
        XCTAssertEqual(secondEngine.snapshot.seconds, 3, accuracy: 0.15)
        XCTAssertTrue(secondEngine.snapshot.paused)
        await second.selectSubtitleTrack(nil)
        XCTAssertEqual(saved.subtitle, .off)
        await second.stop()

        let third = try await controller()
        XCTAssertNil(third.localEngine?.snapshot.selectedSubtitleTrackID)
        let external = directory.appendingPathComponent("Caption.srt")
        try Data("1\n00:00:00,000 --> 00:00:10,000\nDurable caption\n".utf8).write(to: external)
        await third.importSubtitle(url: external)
        guard case .local(let reference) = saved.subtitle else { return XCTFail("External choice was not persisted") }
        try FileManager.default.removeItem(at: external)
        await third.stop()

        let fourth = try await controller()
        let fourthEngine = try XCTUnwrap(fourth.localEngine)
        XCTAssertTrue(fourthEngine.snapshot.subtitleTracks.contains { $0.id == fourthEngine.snapshot.selectedSubtitleTrackID && $0.isExternal })
        XCTAssertEqual(saved.subtitle, .local(reference))
        failSave = true
        await fourth.selectSubtitleTrack(nil)
        XCTAssertNil(fourthEngine.snapshot.selectedSubtitleTrackID)
        XCTAssertTrue(fourth.trackMessage?.contains("未能保存") == true)
        XCTAssertEqual(saved.subtitle, .local(reference), "Failed persistence cannot claim the off choice was saved")
        await fourth.stop()

        archive.discard(reference)
        failSave = false
        let fifth = try await controller()
        XCTAssertNil(fifth.localEngine?.snapshot.selectedSubtitleTrackID)
        XCTAssertTrue(fifth.trackMessage?.contains("已不可用") == true)
        XCTAssertEqual(saved.subtitle, .local(reference), "Missing captions should not replace the stored preference")
        await fifth.stop()
    }

    func testLanguageDefaultsRespectFilmSelectionsAndEachFollowApplicationAction() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try fixture(directory, languageTracks: true)
        let connection = ServerConnection(kind: .emby, name: "test", baseURL: URL(string: "https://example.test")!, serverID: "s", userID: "u", username: "test")
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"movie","Name":"Test","Type":"Movie"}"#.utf8))
        let engine = try LocalPlaybackEngine(); engine.setVolume(0)
        try await engine.load(url: movie, startSeconds: 3)
        let englishAudio = try XCTUnwrap(engine.snapshot.audioTracks.first { $0.language == "eng" })
        let frenchAudio = try XCTUnwrap(engine.snapshot.audioTracks.first { $0.language == "fra" })
        let englishSubtitle = try XCTUnwrap(engine.snapshot.subtitleTracks.first { $0.language == "eng" })
        let japaneseSubtitle = try XCTUnwrap(engine.snapshot.subtitleTracks.first { $0.language == "jpn" })
        try await engine.selectAudioTrack(id: englishAudio.id)
        try await engine.selectSubtitleTrack(id: englishSubtitle.id)
        var saved = FilmPlaybackPreferences(identity: .init(connection: connection, itemID: item.id, mediaSourceID: "source"),
            presentation: SubtitlePresentation(delaySeconds: 1.5, fontSize: 60, style: .yellow))
        saved.audio = SavedTrackSelection(track: englishAudio, among: engine.snapshot.audioTracks)
        saved.subtitle = .embedded(SavedTrackSelection(track: englishSubtitle, among: engine.snapshot.subtitleTracks))
        let oldSubtitle = saved.subtitle
        let presentation = saved.presentation
        var defaults = ApplicationPreferences()
        defaults.preferredAudioLanguage = .french
        defaults.subtitleMode = .preferredLanguage
        defaults.preferredSubtitleLanguage = .japanese
        let controller = NativePlaybackController(item: item, connection: connection,
            client: MediaServerClient(connection: connection, token: "", deviceID: "test"), applicationPreferences: defaults) { _, _ in true }
        controller.preferenceAccess = PlaybackPreferencesAccess(load: { _ in saved }, save: { saved = $0 },
            archive: { _ in throw SubtitleArchiveError.unavailable }, url: { _ in throw SubtitleArchiveError.invalidReference }, discard: { _ in })
        await controller.restorePreferences(engine: engine, mediaSourceID: "source")
        controller.preparing = false
        XCTAssertEqual(engine.snapshot.selectedAudioTrackID, englishAudio.id)
        XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, englishSubtitle.id)
        XCTAssertFalse(controller.followsApplicationAudio)
        XCTAssertFalse(controller.followsApplicationSubtitle)
        await controller.useApplicationAudioSelection()
        XCTAssertEqual(engine.snapshot.selectedAudioTrackID, frenchAudio.id)
        XCTAssertNil(saved.audio)
        XCTAssertEqual(saved.subtitle, oldSubtitle)
        XCTAssertEqual(saved.presentation, presentation)
        await controller.useApplicationSubtitleSelection()
        XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, japaneseSubtitle.id)
        XCTAssertNil(saved.subtitle)
        XCTAssertEqual(saved.presentation, presentation)
        XCTAssertTrue(controller.followsApplicationAudio)
        XCTAssertTrue(controller.followsApplicationSubtitle)
        // A current session still uses its original defaults when global settings change.
        var newDefaults = defaults; newDefaults.preferredSubtitleLanguage = .english
        controller.updateInterfacePreferences(newDefaults)
        await controller.useApplicationSubtitleSelection()
        XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, japaneseSubtitle.id)
        await controller.stop()
    }

    func testPreferredLanguageFallbackAndMissingSingleFilmChoice() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try fixture(directory, languageTracks: true)
        let connection = ServerConnection(kind: .emby, name: "test", baseURL: URL(string: "https://example.test")!, serverID: "s", userID: "u", username: "test")
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"movie","Name":"Test","Type":"Movie"}"#.utf8))
        var saved = FilmPlaybackPreferences(identity: .init(connection: connection, itemID: item.id, mediaSourceID: "source"))
        let missingTrack = LocalPlaybackTrack(id: 99, kind: .subtitle, language: "kor")
        let missingChoice = SavedSubtitleSelection.embedded(SavedTrackSelection(track: missingTrack, among: [missingTrack]))
        let missingAudio = LocalPlaybackTrack(id: 98, kind: .audio, language: "kor")
        for choice in [nil, SavedSubtitleSelection.off, missingChoice] {
            saved.subtitle = choice
            saved.audio = choice == missingChoice ? .init(track: missingAudio, among: [missingAudio]) : nil
            let diagnostics = SeatErrorRecorder(log: SeatErrorLog(directory: nil))
            var defaults = ApplicationPreferences()
            defaults.preferredAudioLanguage = .korean
            defaults.subtitleMode = .preferredLanguage
            defaults.preferredSubtitleLanguage = choice == nil ? .korean : .japanese
            let controller = NativePlaybackController(item: item, connection: connection,
                client: MediaServerClient(connection: connection, token: "", deviceID: "test"), applicationPreferences: defaults,
                diagnostics: diagnostics) { _, _ in true }
            controller.preferenceAccess = PlaybackPreferencesAccess(load: { _ in saved }, save: { saved = $0 },
                archive: { _ in throw SubtitleArchiveError.unavailable }, url: { _ in throw SubtitleArchiveError.invalidReference }, discard: { _ in })
            let engine = try LocalPlaybackEngine(); engine.setVolume(0)
            try await engine.load(url: movie, startSeconds: 3)
            let mediaAudio = try XCTUnwrap(engine.snapshot.audioTracks.first?.id)
            let mediaSubtitle = try XCTUnwrap(engine.snapshot.subtitleTracks.first?.id)
            try await engine.selectAudioTrack(id: mediaAudio)
            try await engine.selectSubtitleTrack(id: mediaSubtitle)
            await controller.restorePreferences(engine: engine, mediaSourceID: "source")
            controller.preparing = false
            XCTAssertEqual(engine.snapshot.selectedAudioTrackID, mediaAudio)
            XCTAssertEqual(engine.snapshot.selectedSubtitleTrackID, choice == nil ? mediaSubtitle : nil)
            XCTAssertEqual(saved.subtitle, choice)
            if choice == missingChoice { XCTAssertTrue(controller.trackMessage?.contains("已不可用") == true) }
            await diagnostics.flush()
            let issues = try await diagnostics.log.rows().map(\.issue)
            if choice == missingChoice {
                XCTAssertEqual(issues.count, 2)
                for event in [SeatErrorLog.Event.trackSelection, .subtitle] {
                    XCTAssertTrue(issues.contains { $0.contains(event.title) && $0.contains("TRACK") })
                }
            } else {
                XCTAssertTrue(issues.isEmpty, "A language fallback with no saved track is expected")
            }
            await controller.stop()
        }
    }

    func testContinuationAppliesCurrentRateBeforeTheNewClockStarts() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try fixture(directory)
        let connection = ServerConnection(kind: .emby, name: "test", baseURL: URL(string: "https://example.test")!, serverID: "s", userID: "u", username: "test")
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"episode","Name":"Test","Type":"Episode"}"#.utf8))
        func makeController() -> NativePlaybackController {
            NativePlaybackController(item: item, connection: connection,
                client: MediaServerClient(connection: connection, token: "", deviceID: "test")) { _, _ in true }
        }
        let previous = makeController()
        let firstEngine = try LocalPlaybackEngine(); firstEngine.setVolume(0)
        try await firstEngine.load(url: movie, startSeconds: 3)
        await previous.restorePreferences(engine: firstEngine, mediaSourceID: "source")
        previous.preparing = false
        await previous.setPlaybackRate(1.5)
        XCTAssertEqual(previous.playbackRate, 1.5)
        await previous.stop()
        let next = makeController()
        next.inheritContinuationPlaybackRate(from: previous)
        let nextEngine = try LocalPlaybackEngine(); nextEngine.setVolume(0)
        try await nextEngine.load(url: movie, startSeconds: 3)
        await next.applyInitialPlaybackRate(engine: nextEngine)
        XCTAssertTrue(nextEngine.snapshot.paused)
        XCTAssertEqual(nextEngine.snapshot.seconds, 3, accuracy: 0.15)
        XCTAssertEqual(nextEngine.snapshot.playbackRate, 1.5)
        XCTAssertEqual(next.playbackRate, 1.5)
        nextEngine.shutdown()
        await next.stop()
        let independent = makeController()
        XCTAssertEqual(independent.playbackRate, 1)
        await independent.stop()
    }

    private func fixture(_ directory: URL, languageTracks: Bool = false) throws -> URL {
        let sub = directory.appendingPathComponent("embedded.srt")
        try Data("1\n00:00:00,000 --> 00:00:12,000\nEmbedded caption\n".utf8).write(to: sub)
        let movie = directory.appendingPathComponent("fixture.mkv")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=navy:size=320x180:rate=24", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-i", sub.path, "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-t", "12", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-c:s", "copy", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=fra", movie.path]
        if languageTracks {
            let japanese = directory.appendingPathComponent("japanese.srt")
            let cues = """
            1
            00:00:00,000 --> 00:00:05,000
            日本語の字幕

            2
            00:00:08,000 --> 00:00:12,000
            Embedded caption

            """
            try Data(cues.utf8).write(to: japanese)
            let firstMap = try XCTUnwrap(process.arguments?.firstIndex(of: "-map"))
            process.arguments!.insert(contentsOf: ["-i", japanese.path], at: firstMap)
            process.arguments!.removeLast()
            process.arguments! += ["-map", "4:s", "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=jpn", movie.path]
        }
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0); process.terminationHandler = { _ in done.signal() }
        try process.run()
        guard done.wait(timeout: .now() + 30) == .success else { process.terminate(); throw LocalPlaybackError.timeout }
        guard process.terminationStatus == 0 else { throw LocalPlaybackError.invalidSubtitle }
        return movie
    }
}
