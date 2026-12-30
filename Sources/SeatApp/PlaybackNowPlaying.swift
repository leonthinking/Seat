import AppKit
import Combine
import MediaPlayer

enum PlaybackMediaCommand: CaseIterable {
    case play, pause, toggle, previous, next
}

@MainActor
protocol PlaybackMediaCenter: AnyObject {
    func install(_ perform: @escaping @MainActor (PlaybackMediaCommand) -> MPRemoteCommandHandlerStatus)
    func setNavigation(previous: Bool, next: Bool)
    func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState)
    func clear()
}

@MainActor
final class SystemMediaCenter: PlaybackMediaCenter {
    // MPRemoteCommand requires the result of this command, including rejection
    // after an account change. Never enqueue an unchecked success.
    nonisolated static func dispatch(_ action: PlaybackMediaCommand,
                                     perform: @MainActor (PlaybackMediaCommand) -> MPRemoteCommandHandlerStatus)
        -> MPRemoteCommandHandlerStatus {
        if Thread.isMainThread { return MainActor.assumeIsolated { perform(action) } }
        return DispatchQueue.main.sync { perform(action) }
    }

    private let commands = MPRemoteCommandCenter.shared()
    private let infoCenter = MPNowPlayingInfoCenter.default()
    private var targets: [(MPRemoteCommand, Any)] = []

    func install(_ perform: @escaping @MainActor (PlaybackMediaCommand) -> MPRemoteCommandHandlerStatus) {
        for action in PlaybackMediaCommand.allCases {
            let command: MPRemoteCommand
            switch action {
            case .play: command = commands.playCommand
            case .pause: command = commands.pauseCommand
            case .toggle: command = commands.togglePlayPauseCommand
            case .previous: command = commands.previousTrackCommand
            case .next: command = commands.nextTrackCommand
            }
            command.isEnabled = action != .previous && action != .next
            let token = command.addTarget { @Sendable _ in
                Self.dispatch(action, perform: perform)
            }
            targets.append((command, token))
        }
    }

    func setNavigation(previous: Bool, next: Bool) {
        commands.previousTrackCommand.isEnabled = previous
        commands.nextTrackCommand.isEnabled = next
    }

    func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) {
        infoCenter.nowPlayingInfo = info
        if infoCenter.playbackState != state { infoCenter.playbackState = state }
    }

    func clear() {
        for (command, token) in targets {
            command.removeTarget(token)
            command.isEnabled = false
        }
        targets.removeAll()
        infoCenter.playbackState = .stopped
        infoCenter.nowPlayingInfo = nil
    }
}

/// Only the playback window may bind the process-wide media controls.
/// A preview, a delayed callback or an old window cannot become the owner.
@MainActor
final class PlaybackNowPlaying {
    static let shared = PlaybackNowPlaying(center: SystemMediaCenter())
    private let center: PlaybackMediaCenter
    private weak var owner: NativePlaybackController?
    private var last: Snapshot?
    private var navigation: (previous: Bool, next: Bool)?
    private var publishesEpisodeQueue = false
    private var queueRefresh: Task<Void, Never>?
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private var invalidation: AnyCancellable?
    private var artworkRevoked = false

    init(center: PlaybackMediaCenter) { self.center = center }

    func attach(to player: NativePlaybackController) {
        guard owner !== player else { return }
        if let owner { detach(from: owner) }
        else { reset() }
        owner = player
        player.nowPlaying = self
        invalidation = PosterCache.shared.invalidated.sink { [weak self, weak player] id in
            guard let self, let player, player.connection.id == id, self.owner === player else { return }
            self.artworkRevoked = true
            self.artworkTask?.cancel()
            self.artworkTask = nil
            if self.artwork != nil {
                self.artwork = nil
                self.refreshMetadata(for: player)
            }
        }
    }

    func detach(from player: NativePlaybackController) {
        guard owner === player else { return }
        player.nowPlaying = nil
        owner = nil
        reset()
    }

    private func reset() {
        artworkTask?.cancel()
        artworkTask = nil
        invalidation = nil
        artwork = nil
        artworkRevoked = false
        queueRefresh?.cancel()
        queueRefresh = nil
        publishesEpisodeQueue = false
        navigation = nil
        if last != nil { center.clear() }
        last = nil
    }

    func update(_ player: NativePlaybackController, advancing: Bool, force: Bool = false) {
        guard owner === player, player.isActive, !player.preparing, !player.switchingEpisode,
              advancing || last != nil else { return }
        let current = Snapshot(player, advancing: advancing, hasArtwork: artwork != nil)
        if last == nil {
            loadArtwork(for: player)
            center.install { [weak self, weak player] action in
                guard let player, self?.owner === player, player.isActive, !player.preparing,
                      !player.switchingEpisode else { return .noActionableNowPlayingItem }
                switch action {
                case .play: player.setPlaybackRequested(true, fromMediaCommand: true)
                case .pause: player.setPlaybackRequested(false, fromMediaCommand: true)
                case .toggle: player.togglePause(fromMediaCommand: true)
                case .previous, .next:
                    let steps = player.episodeNavigation
                    guard player.canNavigateFromMediaCenter,
                          let episode = action == .previous ? steps.previous : steps.next else {
                        return .noSuchContent
                    }
                    player.selectEpisode(id: episode.id, fromMediaCommand: true)
                    guard player.switchingEpisode else { return .commandFailed }
                }
                return .success
            }
        }
        updateNavigation(player)
        // macOS extrapolates from elapsed time and rate. Rewriting on every
        // frame would keep reasserting our session over other media apps.
        if let last, current.follows(last, force: force) { return }
        publish(player, current)
    }

    private func updateNavigation(_ player: NativePlaybackController) {
        let selectable = player.isActive && player.canNavigateFromMediaCenter
        let previous = selectable && player.episodeNavigation.previous != nil
        let next = selectable && player.episodeNavigation.next != nil
        guard navigation?.previous != previous || navigation?.next != next else { return }
        navigation = (previous, next)
        center.setNavigation(previous: previous, next: next)
        let available = previous || next
        queueRefresh?.cancel()
        guard last != nil else { publishesEpisodeQueue = available; return }
        guard publishesEpisodeQueue != available, !player.switchingEpisode else { return }
        // Control Center caches the arrows on a paused card. Publishing
        // the queue synchronously sees the previous command flags on macOS.
        // Coalesce only the queue metadata, never the commands or clock.
        queueRefresh = Task { [weak self, weak player] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, let player, self.owner === player, let last = self.last,
                  player.isActive, !player.switchingEpisode, !Task.isCancelled else { return }
            self.publishesEpisodeQueue = available
            self.publish(player, Snapshot(player, advancing: last.rate != 0, hasArtwork: self.artwork != nil))
        }
    }

    private func loadArtwork(for player: NativePlaybackController) {
        guard !artworkRevoked else { return }
        artworkTask = Task { [weak self, weak player] in
            guard let player, let image = try? await player.loadNowPlayingArtwork(),
                  !Task.isCancelled, let self, self.owner === player, !self.artworkRevoked else { return }
            let side = min(image.width, image.height)
            guard let square = image.cropping(to: CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2,
                                                         width: side, height: side)) else { return }
            self.artwork = Self.makeArtwork(square)
            self.refreshMetadata(for: player)
        }
    }

    // MediaPlayer can ask for a size on any thread. Capture only immutable,
    // already decoded pixels. No controller, URL, credentials or network access.
    nonisolated private static func makeArtwork(_ image: CGImage) -> MPMediaItemArtwork {
        let size = CGSize(width: image.width, height: image.height)
        return MPMediaItemArtwork(boundsSize: size) { requested in
            NSImage(cgImage: image, size: requested.width > 0 && requested.height > 0 ? requested : size)
        }
    }

    func refreshMetadata(for player: NativePlaybackController) {
        guard owner === player, let last, player.isActive, !player.preparing else { return }
        let hasArtwork = artwork != nil
        updateNavigation(player)
        // A cancelled switch keeps this player. Defer a late cover until
        // then, but never defer removal of a revoked cover.
        guard last.hasArtwork != hasArtwork,
              !player.switchingEpisode || (last.hasArtwork && !hasArtwork) else { return }
        publish(player, Snapshot(player, advancing: last.rate != 0, hasArtwork: hasArtwork))
    }

    private func publish(_ player: NativePlaybackController, _ current: Snapshot) {
        last = current
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: player.item.name,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: current.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: current.rate
        ]
        if current.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = current.duration }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        // Only the current episode is available while navigation is blocked.
        if let episodes = player.episodeSequence?.orderedEpisodes {
            let index = publishesEpisodeQueue ? episodes.firstIndex { $0.id == player.item.id } : nil
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index ?? 0
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = index == nil ? 1 : episodes.count
        }
        center.publish(info, state: current.paused ? .paused : .playing)
    }

    private struct Snapshot {
        let hasArtwork: Bool
        let paused: Bool
        let duration: Double
        let elapsed: Double
        let rate: Double
        let time = ProcessInfo.processInfo.systemUptime

        @MainActor init(_ player: NativePlaybackController, advancing: Bool, hasArtwork: Bool) {
            self.hasArtwork = hasArtwork
            paused = player.isPaused
            duration = player.durationSeconds.isFinite ? player.durationSeconds : 0
            elapsed = player.elapsedSeconds.isFinite ? max(0, player.elapsedSeconds) : 0
            rate = advancing ? (player.localEngine == nil ? Double(player.player.rate) : player.playbackRate) : 0
        }

        func follows(_ prior: Self, force: Bool) -> Bool {
            // Subsecond positioning is visible across clock boundaries. A
            // paused clock never advances by extrapolation.
            if (force || paused) && elapsed != prior.elapsed { return false }
            let predicted = prior.elapsed + (time - prior.time) * prior.rate
            return hasArtwork == prior.hasArtwork && paused == prior.paused && duration == prior.duration && rate == prior.rate
                && abs(predicted - elapsed) < 1
        }
    }
}
