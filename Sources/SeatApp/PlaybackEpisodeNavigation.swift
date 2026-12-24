import SwiftUI
import SeatCore

struct EpisodeNavigationPresentation {
    let previous: MediaItem?
    let next: MediaItem?
    private let seasonsByID: [String: [MediaItem]]

    init(for item: MediaItem, in sequence: EpisodeSequence?) {
        previous = item.type == "Episode" ? sequence?.previous(before: item.id) : nil
        next = item.type == "Episode" ? sequence?.next(after: item.id) : nil
        seasonsByID = Dictionary(grouping: sequence?.seasons ?? [], by: \.id)
    }

    var hasAdjacentEpisode: Bool { previous != nil || next != nil }

    func number(_ item: MediaItem) -> String {
        let seasons = (item.seasonID ?? item.parentID).flatMap { seasonsByID[$0] } ?? []
        return EpisodeDisplay.number(item, seasons: seasons)
    }

    static func episodes(in sequence: EpisodeSequence, selectedSeasonID: String) -> [MediaItem] {
        guard !selectedSeasonID.isEmpty,
              sequence.displaySeasons.contains(where: { $0.id == selectedSeasonID }) else {
            return sequence.orderedEpisodes
        }
        return sequence.episodes(in: selectedSeasonID)
    }

    static func seasonID(for episodeID: String, in sequence: EpisodeSequence) -> String {
        let candidates = sequence.displaySeasons.filter { season in
            sequence.episodes(in: season.id).contains { $0.id == episodeID }
        }
        return candidates.count == 1 ? candidates[0].id : ""
    }

    static func highlightedID(for playingID: String, in episodes: [MediaItem]) -> String? {
        episodes.contains(where: { $0.id == playingID }) ? playingID : episodes.first?.id
    }

    static func recoveryTime(ticks: Int64) -> String {
        let seconds = max(0, ticks) / 10_000_000
        if seconds >= 3_600 {
            return String(format: "%lld:%02lld:%02lld", seconds / 3_600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
    }
}

/// Shared by both playback engines; actions replace the episode inside the existing window.
struct PlaybackEpisodeNavigation: View {
    @ObservedObject var controller: NativePlaybackController
    @ObservedObject var interaction: PlaybackInteractionController
    var showsTransport = true
    @Environment(\.seatMaterialPolicy) private var material
    @State private var showingSkipSettings = false
    private let recoveryOwner = "episode-recovery"
    private let skipSettingsOwner = "episode-skip-settings"

    var body: some View {
        let hasEpisodes = controller.episodeSequence?.orderedEpisodes.isEmpty == false
        let steps = controller.episodeNavigation
        VStack(alignment: .leading, spacing: 10) {
            if hasEpisodes || controller.supportsSeriesSkip {
                HStack(spacing: 4) {
                    if hasEpisodes {
                        if showsTransport, let previous = steps.previous {
                            episodeButton(previous, title: "上一集", symbol: "backward.end.fill")
                        }
                        Button { interaction.showEpisodePicker.toggle() } label: {
                            episodeLabel("选集", symbol: "list.bullet")
                        }
                        .disabled(!controller.canSelectEpisode)
                        .accessibilityLabel("播放器内选集")
                        .help("选集（⇧⌘E），当前为\(steps.number(controller.item))")
                        if showsTransport, let next = steps.next {
                            episodeButton(next, title: "下一集", symbol: "forward.end.fill")
                        }
                    }
                    if controller.supportsSeriesSkip {
                        Button { showingSkipSettings.toggle() } label: {
                            episodeLabel("片头片尾", symbol: "forward.frame")
                        }
                        .disabled(!controller.canConfigureSeriesSkip)
                        .help("此 Mac 记住本剧设置。片头下次播放生效，片尾保存后生效。")
                        .accessibilityLabel("本剧片头片尾设置")
                        .popover(isPresented: $showingSkipSettings, arrowEdge: .bottom) {
                            PlaybackEpisodeSkipSettings(controller: controller)
                        }
                    }
                    if let next = steps.next {
                        Divider().frame(height: 14).padding(.horizontal, 3)
                        Toggle(isOn: $controller.autoPlayNextEpisode) {
                            Text("本次自动连播")
                                .foregroundStyle(.white)
                                .background(SeatSidebarGeometry(id: "player-autoplay-caption"))
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityLabel("本次自动连播")
                        .disabled(controller.switchingEpisode)
                        .help("本集结束后自动播放\(steps.number(next))。仅本次播放和连续选集生效。")
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .controlSize(.small).buttonStyle(SeatInsetButtonStyle(policy: material))
            }

            if !hasEpisodes {
                Text("暂时没有完整分集列表，请返回剧集详情重新加载。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let recovery = controller.episodeRecoveryChoice {
                recoveryChoices(localTicks: recovery.localTicks, remoteTicks: recovery.remoteTicks)
            }
        }
        .onAppear {
            interaction.setPopoverOpen(controller.episodeRecoveryChoice != nil, owner: recoveryOwner)
            interaction.setPopoverOpen(showingSkipSettings, owner: skipSettingsOwner)
        }
        .onChange(of: showingSkipSettings) { interaction.setPopoverOpen(showingSkipSettings, owner: skipSettingsOwner) }
        .onChange(of: controller.episodeRecoveryChoice != nil) {
            interaction.setPopoverOpen(controller.episodeRecoveryChoice != nil, owner: recoveryOwner)
        }
        .onDisappear {
            interaction.setPopoverOpen(false, owner: recoveryOwner)
            interaction.setPopoverOpen(false, owner: skipSettingsOwner)
        }
    }

    private func episodeLabel(_ title: String, symbol: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(title)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6).frame(minHeight: 24).contentShape(Rectangle())
    }

    private func episodeButton(_ episode: MediaItem, title: String, symbol: String) -> some View {
        Button { controller.selectEpisode(id: episode.id) } label: {
            Image(systemName: symbol).foregroundStyle(.white)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .disabled(!controller.canSelectEpisode)
        .help("保存当前集进度，播放\(controller.episodeNavigation.number(episode))")
        .accessibilityLabel(title)
    }

    private func recoveryChoices(localTicks: Int64, remoteTicks: Int64) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("这集有两个续播位置").font(.system(size: 13, weight: .semibold))
            Text("当前集进度已保存，请选择目标单集的续播位置。")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("本机 \(EpisodeNavigationPresentation.recoveryTime(ticks: localTicks))") {
                    controller.chooseEpisodeRecovery(local: true)
                }
                Button("服务器 \(EpisodeNavigationPresentation.recoveryTime(ticks: remoteTicks))") {
                    controller.chooseEpisodeRecovery(local: false)
                }
                Button("取消切换") { controller.cancelEpisodeRecovery() }
            }.controlSize(.small)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The header presents this popover in both regular and compact windows.
/// Native list selection is independent of actual playback.
struct PlaybackEpisodePicker: View {
    @ObservedObject var controller: NativePlaybackController
    @ObservedObject var interaction: PlaybackInteractionController
    @State private var selectedSeasonID = ""
    @State private var selectedID: String?
    @State private var hoveredID: String?
    private enum Focus { case season, episodes }
    @FocusState private var focus: Focus?

    // Native popovers can echo a programmatic dismissal while their parent
    // is being updated. Keep that echo out of the shared playback model.
    static func isPresented(on interaction: PlaybackInteractionController) -> Binding<Bool> {
        Binding(get: { interaction.showEpisodePicker }, set: { open in
            guard interaction.showEpisodePicker != open else { return }
            Task { @MainActor in
                guard interaction.showEpisodePicker != open else { return }
                interaction.showEpisodePicker = open
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let sequence = controller.episodeSequence {
                HStack {
                    Text("选择单集").font(.headline)
                    Spacer()
                    if sequence.hasSingleCompleteSeason, let season = sequence.displaySeasons.first {
                        Text("\(EpisodeDisplay.season(season)) · \(sequence.orderedEpisodes.count) 集")
                            .foregroundStyle(.secondary)
                    } else if !sequence.displaySeasons.isEmpty {
                        Picker("选集季", selection: $selectedSeasonID) {
                            Text("全部季").tag("")
                            ForEach(sequence.displaySeasons) { season in
                                Text(EpisodeDisplay.season(season)).tag(season.id)
                            }
                        }
                        .pickerStyle(.menu).labelsHidden().frame(width: 150)
                        .focused($focus, equals: .season)
                    }
                }
                let episodes = EpisodeNavigationPresentation.episodes(in: sequence, selectedSeasonID: selectedSeasonID)
                if episodes.isEmpty {
                    Text("这一季还没有可播放的单集。").foregroundStyle(.secondary).padding(.vertical, 20)
                } else {
                    episodeList(episodes)
                }
                Divider()
                if let next = controller.episodeNavigation.next, controller.autoPlayNextEpisode {
                    preloadStatus(for: next)
                }
                if !episodes.isEmpty {
                    Text("↑ ↓ 选择，回车播放。切换前保存当前集进度。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14).frame(width: 400)
        .onExitCommand { interaction.showEpisodePicker = false }
        .onAppear {
            if let sequence = controller.episodeSequence {
                selectedSeasonID = EpisodeNavigationPresentation.seasonID(for: controller.item.id, in: sequence)
            }
        }
        .onChange(of: controller.canSelectEpisode) { _, allowed in
            if !allowed { interaction.showEpisodePicker = false }
        }
    }

    private func episodeList(_ episodes: [MediaItem]) -> some View {
        ScrollViewReader { proxy in
            List(episodes, selection: $selectedID) { episode in
                episodeRow(episode)
                    .tag(episode.id)
                    .listRowSeparator(.hidden)
            }
            .listStyle(.inset)
            .environment(\.defaultMinListRowHeight, 32)
            .frame(height: min(352, CGFloat(episodes.count) * 36 + 8))
            .accessibilityLabel("单集列表")
            .focused($focus, equals: .episodes)
            .onChange(of: selectedSeasonID, initial: true) { _, _ in
                hoveredID = nil
                let id = EpisodeNavigationPresentation.highlightedID(for: controller.item.id, in: episodes)
                selectedID = id
                if let id { proxy.scrollTo(id, anchor: .center) }
                focus = .episodes
            }
            .onKeyPress(.return, phases: .down) { key in
                guard focus == .episodes, key.modifiers.isEmpty,
                      let episode = episodes.first(where: { $0.id == selectedID }) else { return .ignored }
                // SwiftUI delivers Return while updating the table's focus.
                Task { @MainActor in select(episode) }
                return .handled
            }
        }
    }

    @ViewBuilder
    private func preloadStatus(for next: MediaItem) -> some View {
        let name = controller.episodeNavigation.number(next)
        Group {
            switch controller.nextEpisodePreload {
            case .idle:
                EmptyView()
            case .loading:
                ProgressView().controlSize(.small).accessibilityLabel("正在预加载\(name)")
            case .ready:
                Label("已预读\(name)的开头", systemImage: "checkmark.circle")
            case .unavailable:
                Label("\(name)将在切换时载入", systemImage: "info.circle")
            }
        }.font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("episode-preload-status")
    }

    private func episodeRow(_ episode: MediaItem) -> some View {
        let current = episode.id == controller.item.id
        let number = controller.episodeNavigation.number(episode)
        let title = EpisodeDisplay.distinctTitle(episode, number: number)
        let description = [number, title].compactMap { $0 }.joined(separator: "，")
        let label = HStack(spacing: 6) {
            Image(systemName: current ? "play.fill" : "play")
                .font(.system(size: 10, weight: .semibold))
                .opacity(current || hoveredID == episode.id ? 1 : 0)
                .frame(width: 13)
            if let title {
                Text(number).font(.caption)
                    .foregroundStyle(current ? HierarchicalShapeStyle.primary : .secondary)
                    .layoutPriority(1)
                Text(title)
            } else {
                Text(number)
            }
            Spacer(minLength: 0)
            if current { Text("当前集").font(.caption.weight(.medium)).fixedSize() }
        }
        .frame(minHeight: 24)
        .contentShape(Rectangle())
        .help(description)
        return HStack(spacing: 8) {
            if current && controller.isActive {
                // An active episode is status, not an unavailable button. Let
                // the system select a legible foreground on both row colors.
                label.foregroundStyle(.primary)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(description)，当前集")
                    .accessibilityAddTraits(.isStaticText)
            } else {
                Button { select(episode) } label: { label }
                    .buttonStyle(.plain)
                    .disabled(!controller.canSelectEpisode)
                    .accessibilityLabel("\(description)，\(current ? "重新播放当前集" : "播放本集")")
            }

            Button("从头播放") { select(episode, fromBeginning: true) }
                .buttonStyle(.borderless).font(.caption).fixedSize()
                .disabled(!controller.canSelectEpisode)
                .accessibilityLabel("\(description)，从头播放")
        }
        .lineLimit(1)
        .onHover { inside in
            if inside { hoveredID = episode.id }
            else if hoveredID == episode.id { hoveredID = nil }
        }
    }

    private func select(_ episode: MediaItem, fromBeginning: Bool = false) {
        guard interaction.showEpisodePicker, controller.canSelectEpisode,
              fromBeginning || episode.id != controller.item.id || !controller.isActive else { return }
        interaction.showEpisodePicker = false
        controller.selectEpisode(id: episode.id, fromBeginning: fromBeginning)
    }
}
