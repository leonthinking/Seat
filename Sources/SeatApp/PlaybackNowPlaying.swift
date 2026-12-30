import Foundation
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
private final class SystemMediaCenter: PlaybackMediaCenter {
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
                if Thread.isMainThread {
                    return MainActor.assumeIsolated { perform(action) }
                }
                // Never block a MediaPlayer callback on the UI thread. The
                // handler checks the originating player again on delivery.
                DispatchQueue.main.async { _ = perform(action) }
                return .success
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

    init(center: PlaybackMediaCenter) { self.center = center }

    func attach(to player: NativePlaybackController) {
        guard owner !== player else { return }
        if last != nil { center.clear() }
        last = nil
        owner?.nowPlaying = nil
        owner = player
        player.nowPlaying = self
    }

    func detach(from player: NativePlaybackController) {
        guard owner === player else { return }
        player.nowPlaying = nil
        owner = nil
        if last != nil { center.clear() }
        last = nil
    }

    func update(_ player: NativePlaybackController, advancing: Bool) {
        guard owner === player, player.isActive, !player.preparing, !player.switchingEpisode,
              advancing || last != nil else { return }
        let current = Snapshot(player, advancing: advancing)
        if last == nil {
            center.install { [weak self, weak player] action in
                guard let player, self?.owner === player, player.isActive, !player.preparing,
                      !player.switchingEpisode else { return .noActionableNowPlayingItem }
                switch action {
                case .play: player.setPlaybackRequested(true, fromMediaCommand: true)
                case .pause: player.setPlaybackRequested(false, fromMediaCommand: true)
                case .toggle: player.togglePause(fromMediaCommand: true)
                case .previous, .next:
                    let steps = player.episodeNavigation
                    guard player.canSelectEpisode, player.onSelectEpisode != nil,
                          let episode = action == .previous ? steps.previous : steps.next else {
                        return .noSuchContent
                    }
                    player.selectEpisode(id: episode.id, fromMediaCommand: true)
                }
                return .success
            }
        }
        if last?.previous != current.previous || last?.next != current.next {
            center.setNavigation(previous: current.previous, next: current.next)
        }
        // macOS extrapolates from elapsed time and rate. Rewriting on every
        // frame would keep reasserting our session over other media apps.
        if let last, current.follows(last) { return }
        last = current
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: player.item.name,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: current.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: current.rate
        ]
        if current.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = current.duration }
        center.publish(info, state: current.paused ? .paused : .playing)
    }

    private struct Snapshot {
        let paused: Bool
        let previous: Bool
        let next: Bool
        let duration: Double
        let elapsed: Double
        let rate: Double
        let time = ProcessInfo.processInfo.systemUptime

        @MainActor init(_ player: NativePlaybackController, advancing: Bool) {
            paused = player.isPaused
            let selectable = player.canSelectEpisode && player.onSelectEpisode != nil
            previous = selectable && player.episodeNavigation.previous != nil
            next = selectable && player.episodeNavigation.next != nil
            duration = player.durationSeconds.isFinite ? player.durationSeconds : 0
            elapsed = player.elapsedSeconds.isFinite ? max(0, player.elapsedSeconds) : 0
            rate = advancing ? (player.localEngine == nil ? Double(player.player.rate) : player.playbackRate) : 0
        }

        func follows(_ prior: Self) -> Bool {
            let predicted = prior.elapsed + (time - prior.time) * prior.rate
            return paused == prior.paused && duration == prior.duration && rate == prior.rate
                && previous == prior.previous && next == prior.next && abs(predicted - elapsed) < 1
        }
    }
}
