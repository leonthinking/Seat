import AVKit
import Combine
import SeatPlayback
import SwiftUI

/// The source stays in the playback window, behind the inline renderer. AVKit
/// uses its frame for the system transition and presents the samples itself.
struct PictureInPictureSource: NSViewRepresentable {
    let display: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        display.videoGravity = .resizeAspect
        display.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(display)
        display.frame = view.bounds
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        if display.superlayer !== view.layer {
            view.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            view.layer?.addSublayer(display)
            display.frame = view.bounds
        }
    }
}

struct PictureInPicturePlaceholder: View {
    @ObservedObject var controller: NativePlaybackController

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 14) {
                Image(systemName: "pip").font(.system(size: 42, weight: .light)).accessibilityHidden(true)
                PictureInPictureStatus(session: controller.aiSubtitles, paused: controller.isPaused)
                Button("返回播放窗口") { controller.togglePictureInPicture() }
                    .seatGlassButton().controlSize(.large)
                    .accessibilityIdentifier("player-pip-return")
            }
        }
    }
}

private struct PictureInPictureStatus: View {
    @ObservedObject var session: AISubtitleSession
    let paused: Bool

    var body: some View {
        Text(paused ? "画中画已暂停" : "正在使用画中画").font(.headline)
            .accessibilityValue([session.translatedText, session.speechText].compactMap { $0 }.joined(separator: "\n"))
    }
}

/// One short-lived AVKit session per explicit PiP request. Both the transport
/// controls and the frames use the existing player, audio clock and reporter.
@MainActor
final class PlaybackPictureInPicture: NSObject, @preconcurrency AVPictureInPictureControllerDelegate,
                                      @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    let display = AVSampleBufferDisplayLayer()
    private weak var owner: NativePlaybackController?
    private weak var engine: LocalPlaybackEngine?
    private weak var window: NSWindow?
    private(set) var system: AVPictureInPictureController?
    private(set) var waitingForEpisode = false
    private var clock: CMTimebase?
    private var frames = PictureInPictureFrames()
    private var renderSize = CMVideoDimensions(width: 0, height: 0)
    private var startup: Task<Void, Never>?
    private var pendingRedraw: Task<Void, Never>?
    private var returning = false
    private var didStart = false
    private var state: ClockState?
    private var captionObservation: AnyCancellable?
    private let captions = PictureInPictureCaptions()

    init(owner: NativePlaybackController, engine: LocalPlaybackEngine) {
        self.owner = owner
        self.engine = engine
        self.window = engine.videoView.window
    }

    private struct ClockState: Equatable {
        let duration: Double
        let paused: Bool
        let rate: Double
    }

    func start() {
        guard system == nil, let owner, let engine, engine.videoView.window != nil,
              CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(),
                                              timebaseOut: &clock) == noErr, let clock else {
            finish(failed: true)
            return
        }
        display.controlTimebase = clock
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: display, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        system = controller
        updateClock()
        guard draw() else { finish(failed: true); return }
        observeCaptions(owner)
        // Window layout and initial sample presentation are asynchronous.
        // Bound both waits so a rejected start always restores the command.
        startup = Task { [weak self, weak controller] in
            for _ in 0..<120 {
                guard let self, let controller, self.system === controller, !Task.isCancelled else { return }
                if controller.isPictureInPicturePossible, !self.display.bounds.isEmpty,
                   self.display.superlayer != nil, self.hasDisplayedFrame {
                    controller.startPictureInPicture()
                    do { try await Task.sleep(for: .seconds(4)) } catch { return }
                    break
                }
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
            }
            guard let self, let controller, self.system === controller, !self.didStart else { return }
            self.finish(failed: true)
        }
    }

    private func observeCaptions(_ owner: NativePlaybackController) {
        let appearance = NSWorkspace.shared.notificationCenter.publisher(
            for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification).map { _ in () }
        captionObservation = owner.aiSubtitles.$translatedText
            .combineLatest(owner.aiSubtitles.$speechText, owner.$subtitlePresentation.removeDuplicates(),
                           owner.$selectedSubtitleTrackID.removeDuplicates())
            .dropFirst().map { _ in () }.merge(with: appearance)
            .receive(on: DispatchQueue.main).sink { [weak self] in
                guard let self, self.engine?.snapshot.paused == true else { return }
                self.presentFrame()
            }
    }

    /// Keep the last sample and AVKit window through the normal EOF handoff.
    /// The next engine is bound only after its fresh playback plan has loaded.
    func holdForContinuation() -> Bool {
        guard didStart, !returning, system?.isPictureInPictureActive == true else { return false }
        waitingForEpisode = true
        pendingRedraw?.cancel()
        pendingRedraw = nil
        captionObservation = nil
        engine?.onPictureInPictureFrame = nil
        engine = nil
        if let clock { CMTimebaseSetRate(clock, rate: 0) }
        system?.invalidatePlaybackState()
        return true
    }

    func move(to next: NativePlaybackController) {
        guard waitingForEpisode else { return }
        owner = next
    }

    func attachContinuation(engine: LocalPlaybackEngine) {
        guard waitingForEpisode, let owner, owner.localEngine === engine, system != nil else { return }
        waitingForEpisode = false
        self.engine = engine
        display.sampleBufferRenderer.flush()
        observeCaptions(owner)
        engine.onPictureInPictureFrame = { [weak self] in self?.presentFrame() }
        updateClock(force: true)
        presentFrame()
    }

    func finishContinuation() {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        stop()
    }

    private var hasDisplayedFrame: Bool {
        if #available(macOS 14.4, *) { return display.isReadyForDisplay }
        return display.sampleBufferRenderer.status == .rendering
    }

    func updateClock(force: Bool = false) {
        guard let clock, let owner, let engine, let system else { return }
        let video = engine.snapshot
        let duration = owner.durationSeconds
        let next = ClockState(duration: duration.isFinite && duration > 0 ? duration : 0,
                              paused: video.paused,
                              rate: video.paused || video.seeking || video.buffering ? 0 : video.playbackRate)
        let position = max(0, video.seconds.isFinite ? video.seconds : 0)
        let drift = abs(CMTimebaseGetTime(clock).seconds - position)
        if state != next || force || !drift.isFinite || drift > 0.25 {
            let previous = state
            state = next
            CMTimebaseSetTime(clock, time: CMTime(seconds: position, preferredTimescale: 600))
            CMTimebaseSetRate(clock, rate: next.rate)
            if force || previous != next { system.invalidatePlaybackState() }
        }
    }

    private func presentFrame() {
        if draw() || engine?.snapshot.paused != true || pendingRedraw != nil { return }
        // A paused seek or caption edit may have no following frame event.
        // Retry briefly if the renderer is still releasing previous samples.
        pendingRedraw = Task { [weak self] in
            defer { if !Task.isCancelled { self?.pendingRedraw = nil } }
            for _ in 0..<10 {
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                guard let self, self.engine?.snapshot.paused == true, !self.draw() else { return }
            }
        }
    }

    @discardableResult
    private func draw() -> Bool {
        guard let engine, let owner, system != nil, !engine.snapshot.seeking,
              engine.snapshot.loaded, owner.isActive else { return false }
        let renderer = display.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return false }
        do {
            let size = PictureInPictureFrames.target(aspect: engine.snapshot.displayAspectRatio, requested: renderSize)
            guard let buffer = try frames.next(size: size) else { return false }
            try engine.renderPictureInPictureFrame(in: buffer)
            captions.draw(on: buffer, translation: owner.aiSubtitles.translatedText,
                          transcript: owner.aiSubtitles.speechText, hasOriginal: owner.selectedSubtitleTrackID != nil,
                          presentation: owner.subtitlePresentation)
            let time = CMTime(seconds: max(0, engine.snapshot.seconds), preferredTimescale: 600)
            renderer.enqueue(try frames.sample(buffer: buffer, time: time))
            return true
        } catch {
            return false
        }
    }

    func returnToPlayer() {
        guard didStart, !returning, let system else { return }
        returning = true
        _ = revealPlayer()
        system.stopPictureInPicture()
    }

    private func revealPlayer() -> Bool {
        guard let window, owner?.isActive == true || waitingForEpisode else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    func stop() { finish(failed: false) }

    private func finish(failed: Bool, pause: Bool = false) {
        startup?.cancel()
        startup = nil
        pendingRedraw?.cancel()
        pendingRedraw = nil
        captionObservation = nil
        let controller = system
        system = nil
        controller?.delegate = nil
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        controller?.contentSource = nil
        engine?.onPictureInPictureFrame = nil
        display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        display.controlTimebase = nil
        display.removeFromSuperlayer()
        frames = PictureInPictureFrames()
        owner?.pictureEnded(self, failed: failed, pause: pause)
        owner = nil
        engine = nil
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === system else { return }
        startup?.cancel()
        startup = nil
        didStart = true
        engine?.onPictureInPictureFrame = { [weak self] in self?.presentFrame() }
        owner?.pictureStarted(self)
        updateClock(force: true)
        presentFrame()
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        guard controller === system else { return }
        finish(failed: true)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard controller === system else { completionHandler(false); return }
        returning = revealPlayer()
        completionHandler(returning)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === system else { return }
        // Closing the floating window pauses playback. Returning to the
        // inline player preserves the viewer's explicit play/pause choice.
        finish(failed: false, pause: didStart && !returning)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        guard controller === system, let owner, owner.isActive || waitingForEpisode else { return }
        owner.setPlaybackRequested(playing)
        if waitingForEpisode { controller.invalidatePlaybackState() }
        else { updateClock(force: true) }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        guard controller === system, let state else { return .invalid }
        return CMTimeRange(start: .zero, duration: state.duration > 0
            ? CMTime(seconds: state.duration, preferredTimescale: 600) : .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        guard controller === system else { return true }
        return waitingForEpisode ? owner?.explicitPauseRequested != false : engine?.snapshot.paused != false
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        guard controller === system, newRenderSize.width > 0, newRenderSize.height > 0 else { return }
        renderSize = newRenderSize
        if didStart, engine?.snapshot.paused == true { presentFrame() }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval interval: CMTime, completion: @escaping () -> Void) {
        guard controller === system, let operation = owner?.requestPictureSeek(by: interval.seconds) else {
            completion()
            return
        }
        Task { [weak self] in
            defer { completion() }
            await operation.value
            guard controller === self?.system else { return }
            self?.updateClock(force: true)
        }
    }
}
