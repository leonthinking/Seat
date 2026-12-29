import AppKit
import SeatPlayback
import SwiftUI

/// A preview can temporarily follow the knob only within one continuous
/// movement. Distances are measured on the slider, independent of film length.
struct PlaybackPreviewMotion {
    struct Sample {
        fileprivate let point: Double
        fileprivate let time: TimeInterval
        fileprivate let movement: UInt64
    }

    private static let distance = 14.0
    private static let lifetime = 0.15
    private var point = 0.0
    private var lastChange = -Double.infinity
    private var direction = 0
    private var movement: UInt64 = 0

    mutating func move(to seconds: Double, duration: Double, width: Double, at time: TimeInterval) {
        let next = seconds / duration * width
        let delta = next - point
        let sign = delta == 0 ? 0 : delta > 0 ? 1 : -1
        if sign == 0 || abs(delta) > Self.distance || time - lastChange >= Self.lifetime
            || (direction != 0 && direction != sign) {
            movement &+= 1
        }
        direction = lastChange.isFinite ? sign : 0
        point = next
        lastChange = time
    }

    func sample(at time: TimeInterval) -> Sample {
        Sample(point: point, time: time, movement: movement)
    }

    func remaining(for sample: Sample, at time: TimeInterval) -> TimeInterval {
        let distance = (point - sample.point) * Double(direction)
        guard direction != 0, sample.movement == movement, (0 ... Self.distance).contains(distance) else { return 0 }
        return max(0, min(lastChange, sample.time) + Self.lifetime - time)
    }
}

/// Owned by the playback controller. Slider tracking runs a nested AppKit
/// loop, so neither the clock nor thumbnail delivery waits on a SwiftUI pass.
@MainActor
final class PlaybackPreviewController {
    enum Mode { case drag, hover, hoverClock }
    fileprivate let surfaces = NSHashTable<PlaybackPreviewSurface>.weakObjects()
    private var session: PlaybackPreviewSession?
    private weak var slider: NSSlider?
    private var bubble: PlaybackPreviewBubble?
    private var task: Task<Void, Never>?
    private var timer: Timer?
    private var expiry: Timer?
    private var generation: UInt64 = 0
    private var target: Double?
    private var position = 0.0
    private var mode = Mode.drag
    private var motion = PlaybackPreviewMotion()
    private var transition: (sample: PlaybackPreviewMotion.Sample, image: CGImage)?
    private var nextDecode = 0.0
    private var decodeInterval = 0.1
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var frames: [(key: Double, image: CGImage)] = []
    private var suspended = false

    // Keep the slider, clock and previously decoded thumbnails usable. Only
    // speculative reads compete with the active movie for the connection.
    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            suspendDecoding()
            present()
        } else {
            schedule()
        }
    }

    func attach(to url: URL?) {
        stop()
        if let url {
            session = try? PlaybackPreviewSession(url: url)
            decodeInterval = url.isFileURL ? 0.1 : 0.25
        }
    }

    func stop() {
        cancel()
        session = nil
        frames.removeAll()
        nextDecode = 0
    }

    func cancel() {
        suspendDecoding()
        target = nil
        slider = nil
        bubble?.removeFromSuperview()
        bubble = nil
    }

    func cancelHover(for owner: NSSlider? = nil) {
        guard mode != .drag, slider != nil, owner == nil || slider === owner else { return }
        cancel()
    }

    private func suspendDecoding() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        expiry?.invalidate()
        expiry = nil
        motion = PlaybackPreviewMotion()
        transition = nil
        task?.cancel()
        task = nil
        session?.releaseDecoder()
    }

    func update(_ seconds: Double?, for slider: NSSlider, mode: Mode = .drag) {
        // A late enter/exit from the other control group must never
        // interrupt an NSSlider tracking loop.
        if mode != .drag, self.mode == .drag, self.slider != nil { return }
        guard let seconds, seconds.isFinite, seconds >= 0, slider.isEnabled,
              slider.maxValue.isFinite, slider.maxValue > 0,
              let window = slider.window,
              let host = surfaces.allObjects.first(where: { $0.window === window }) else {
            if self.slider === slider { cancel() }
            return
        }
        if self.slider !== slider || bubble?.superview !== host || self.mode != mode {
            cancel()
            self.mode = mode
            self.slider = slider
            let view = PlaybackPreviewBubble()
            host.addSubview(view, positioned: .above, relativeTo: nil)
            bubble = view
        }
        let value = min(seconds, slider.maxValue)
        // Do not ask the decoder for the exclusive end timestamp.
        let key = floor(min(value, max(0, slider.maxValue - 0.15)) * 2) / 2
        let changed = key != target
        // Pointing shows the time immediately. A sweep across the bar
        // shouldn't read remote video until the pointer settles.
        if changed, mode == .hover {
            timer?.invalidate()
            timer = nil
        }
        motion.move(to: value, duration: slider.maxValue, width: slider.bounds.width, at: now)
        position = value
        target = key
        let hit = mode == .hoverClock ? nil : frames.firstIndex { $0.key == key }
        if let hit { frames.append(frames.remove(at: hit)) }
        present()
        if changed, hit == nil { schedule() }
    }

    private func present() {
        guard let slider, let target, let bubble else { return }
        expiry?.invalidate()
        expiry = nil
        if mode != .hoverClock, let image = frames.last(where: { $0.key == target })?.image {
            transition = (motion.sample(at: now), image)
        } else if let sample = transition?.sample {
            let remaining = motion.remaining(for: sample, at: now)
            if remaining > 0 {
                expiry = trackingTimer(after: remaining) { [weak self] in self?.present() }
            } else {
                transition = nil
            }
        }
        let hadRoom = bubble.canShowThumbnail
        bubble.present(at: position, on: slider, image: transition?.image)
        if hadRoom != bubble.canShowThumbnail {
            if bubble.canShowThumbnail { schedule() }
            else { suspendDecoding() }
        }
    }

    fileprivate func reposition(in surface: PlaybackPreviewSurface) {
        guard bubble?.superview === surface else { return }
        present()
    }

    private func trackingTimer(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
        return timer
    }

    private func schedule() {
        guard !suspended, mode != .hoverClock, session != nil, timer == nil, task == nil, bubble?.canShowThumbnail == true,
              let target, !frames.contains(where: { $0.key == target }) else { return }
        // Coalesce at the leading edge too. mouseDown can report the old knob
        // before the slider jumps to a clicked position on the track.
        let delay = mode == .hover ? 0.15 : 0.025
        timer = trackingTimer(after: max(delay, nextDecode - now)) { [weak self] in self?.startDecode() }
    }

    private func startDecode() {
        timer = nil
        guard let key = target, let session, !frames.contains(where: { $0.key == key }) else { return }
        nextDecode = now + decodeInterval
        let revision = generation
        let sample = motion.sample(at: now)
        task = Task.detached(priority: .utility) { [weak self] in
            let image = try? await session.frame(at: key).image
            guard !Task.isCancelled else { return }
            RunLoop.main.perform(inModes: [.eventTracking, .common]) { [weak self] in
                MainActor.assumeIsolated {
                    self?.finishDecode(key: key, image: image, sample: sample, revision: revision)
                }
            }
        }
    }

    private func finishDecode(key: Double, image: CGImage?, sample: PlaybackPreviewMotion.Sample, revision: UInt64) {
        guard revision == generation else { return }
        task = nil
        guard let slider, slider.window != nil else { cancel(); return }
        if let image {
            // 24 RGB0 thumbnails occupy less than 4.3 MiB per playback window.
            if frames.count >= 24 { frames.removeFirst() }
            frames.append((key, image))
            // A late result is useful for a moving knob, but never as an
            // approximate hit after a reversal, stop, source change or jump.
            if key != target, motion.remaining(for: sample, at: now) > 0 {
                transition = (sample, image)
            }
        } else {
            nextDecode = now + 1
        }
        present()
        if target != key { schedule() }
    }
}

/// Use the measured control and AI caption heights. mpv draws its own
/// subtitles into the video, so allow for their 720-point reference size
/// and bottom margin without moving them when a drag starts.
struct PlaybackPreviewArea: Equatable {
    var size: CGSize = .zero
    var top: CGFloat = 0
    var bottom: CGFloat = 0
    var aiHeight: CGFloat = 0
    var originalFontSize: CGFloat?
    var text: String?

    var insets: EdgeInsets {
        let height = size.height
        var region = EdgeInsets(top: top, leading: 0, bottom: bottom, trailing: 0)
        if let originalFontSize {
            region.bottom += height * 0.05 + captionHeight(fontSize: originalFontSize * height / 720)
            if aiHeight > 0 { region.top = max(top + 8, height * 0.08) + aiHeight }
        } else if aiHeight > 0 {
            region.bottom = max(bottom, height * 0.08) + aiHeight
        }
        region.top = min(height, region.top)
        region.bottom = min(height - region.top, region.bottom)
        return region
    }

    private func captionHeight(fontSize: CGFloat) -> CGFloat {
        guard let text, !text.isEmpty, fontSize > 0 else { return fontSize * 1.2 }
        // sub-text contains authored line breaks but not the renderer's soft
        // wraps. Allow for both. Never typeset arbitrarily large input here.
        guard text.utf8.count <= 2_048 else { return size.height }
        let explicit = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let measured = (text as NSString).boundingRect(
            with: CGSize(width: max(1, size.width * 0.86), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: fontSize)])
        return max(CGFloat(explicit) * fontSize * 1.2, ceil(measured.height))
    }
}

// The dock can be in the main window or a separate compact-controls popover.
// Give each SwiftUI tree its own native overlay instead of mutating the
// NSHostingView hierarchy or creating an extra application window.
extension View {
    func playbackPreviewOverlay(_ controller: PlaybackPreviewController, avoiding area: PlaybackPreviewArea = .init()) -> some View {
        overlay {
            PlaybackPreviewLayer(controller: controller, area: area)
                .equatable()
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

// Measure wrapped text only when the cue or geometry changes, never for
// each tick of the player's clock.
private struct PlaybackPreviewLayer: View, Equatable {
    let controller: PlaybackPreviewController
    let area: PlaybackPreviewArea

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.controller === rhs.controller && lhs.area == rhs.area
    }

    var body: some View {
        PlaybackPreviewOverlay(controller: controller)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(area.insets)
    }
}

private struct PlaybackPreviewOverlay: NSViewRepresentable {
    let controller: PlaybackPreviewController

    func makeNSView(context: Context) -> PlaybackPreviewSurface {
        let view = PlaybackPreviewSurface()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: PlaybackPreviewSurface, context: Context) {
        view.controller = controller
    }

    static func dismantleNSView(_ view: PlaybackPreviewSurface, coordinator: ()) {
        view.controller = nil
    }
}

final class PlaybackPreviewSurface: NSView {
    weak var controller: PlaybackPreviewController? {
        didSet {
            guard oldValue !== controller else { return }
            if subviews.contains(where: { $0 is PlaybackPreviewBubble }) { oldValue?.cancel() }
            oldValue?.surfaces.remove(self)
            controller?.surfaces.add(self)
        }
    }

    override func layout() {
        super.layout()
        controller?.reposition(in: self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
