import AVFoundation
import Foundation

public enum PlaybackRate {
    public static let allowedRange: ClosedRange<Double> = 0.5...2
    public static let presets: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    public static func validate(_ rate: Double) throws {
        guard rate.isFinite, allowedRange.contains(rate) else { throw LocalPlaybackError.invalidPlaybackRate }
    }
}

/// AVFoundation can flush queued PCM on an arbitrary thread. A notification
/// may also belong to a different player, so it is only a hint. The engine
/// must see a discontinuity in its own clock before taking action.
final class AudioOutputRestarts: @unchecked Sendable {
    private let lock = NSLock()
    private var lastRestart = -Double.infinity
    private var observers: [NSObjectProtocol] = []

    init() {
        for name in [Notification.Name.AVSampleBufferAudioRendererOutputConfigurationDidChange,
                     .AVSampleBufferAudioRendererWasFlushedAutomatically] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let self, note.object is AVSampleBufferAudioRenderer else { return }
                self.lock.withLock { self.lastRestart = ProcessInfo.processInfo.systemUptime }
            })
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    var latest: TimeInterval { lock.withLock { lastRestart } }
}
