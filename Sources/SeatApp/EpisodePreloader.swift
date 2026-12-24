import Foundation
import SeatCore

/// Owned by one playback controller. This object never creates a player or
/// participates in progress reporting, recovery decisions, or the EOF gate.
@MainActor
final class EpisodePreloader {
    enum State: Equatable { case idle, loading, ready, unavailable }
    var onStateChange: ((State) -> Void)?
    private(set) var state: State = .idle {
        didSet { if oldValue != state { onStateChange?(state) } }
    }

    private var pending: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var generation: UUID?
    private var attempted = false
    private var ready: EpisodePreload?
    private let timeout: Duration

    init(timeout: Duration = .seconds(8)) { self.timeout = timeout }
    deinit { pending?.cancel(); timer?.cancel() }

    static func isNearEnd(seconds: Double, duration: Double, settings: SeriesSkipSettings) -> Bool {
        guard duration.isFinite, duration > 0, seconds.isFinite, seconds > 0, seconds < duration else { return false }
        let outro = EpisodeSkipPolicy.isApplicable(duration: duration, settings: settings) ? Double(settings.outroSeconds) : 0
        let end = duration - outro
        // Allow short clips to enter the window too, without eagerly warming
        // their successors as soon as the first frame is shown.
        return end - seconds <= min(45, end / 3)
    }

    func observe(enabled: Bool, playing: Bool, seconds: Double, duration: Double, settings: SeriesSkipSettings,
                 current: MediaItem, sequence: EpisodeSequence?, mode: PlaybackMode, capability: PlaybackCapability,
                 client: MediaServerClient, buffering: Bool = false) {
        guard enabled, mode == .automatic, client.connection.usesStandardMediaBrowserStream,
              current.type == "Episode", let sequence, current.seriesID == nil || current.seriesID == sequence.seriesID else {
            cancel()
            return
        }
        guard Self.isNearEnd(seconds: seconds, duration: duration, settings: settings) else {
            // Rewinding out of the window releases speculative work.
            if seconds < duration { cancel() }
            return
        }
        if buffering {
            // Yield the connection to the current episode. Do not start another
            // speculative read each time a slow connection recovers.
            if pending != nil { discard(as: .unavailable) }
            return
        }
        // The owning controller cancels on sequence changes. Avoid another
        // O(n) adjacency search for every tick of a long show's final minute.
        guard playing, !attempted else { return }
        attempted = true
        guard let target = sequence.next(after: current.id) else { return }
        let id = UUID()
        generation = id
        let seriesID = sequence.seriesID
        pending = Task(priority: .utility) { [weak self] in
            let result = try? await client.preloadEpisode(target, seriesID: seriesID, capability: capability)
            guard let self, self.generation == id, !Task.isCancelled else { return }
            self.pending = nil
            self.timer?.cancel()
            self.ready = result
            self.timer = result == nil ? nil : self.deadline(id, after: EpisodePreload.lifetime)
            self.state = result == nil ? .unavailable : .ready
        }
        timer = deadline(id, after: timeout)
        state = .loading
    }

    private func deadline(_ id: UUID, after delay: Duration) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.generation == id else { return }
            self.discard(as: .unavailable)
        }
    }

    /// EOF never waits for an unfinished read. Keep a completed prefix just
    /// long enough for the normal continuation to fetch current episode data.
    func finish() {
        if state != .ready { cancel() }
    }

    func take(for item: MediaItem, connection: ServerConnection) -> EpisodePreload? {
        defer { cancel() }
        guard let ready, ready.matches(item: item, connection: connection) else { return nil }
        return ready
    }

    func cancel() {
        guard attempted else { return }
        attempted = false
        discard(as: .idle)
    }

    private func discard(as status: State) {
        generation = nil
        pending?.cancel()
        pending = nil
        timer?.cancel()
        timer = nil
        ready = nil
        state = status
    }
}
