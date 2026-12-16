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
    @State private var showingEpisodes = false
    @State private var showingSkipSettings = false
    @State private var selectedSeasonID = ""
    private let selectionOwner = "episode-selection"
    private let recoveryOwner = "episode-recovery"
    private let skipSettingsOwner = "episode-skip-settings"

    var body: some View {
        let hasEpisodes = controller.episodeSequence?.orderedEpisodes.isEmpty == false
        let steps = controller.episodeNavigation
        VStack(alignment: .leading, spacing: 10) {
            if hasEpisodes || controller.supportsSeriesSkip {
                HStack(spacing: 10) {
                    if hasEpisodes {
                        if showsTransport, let previous = steps.previous {
                            episodeButton(previous, title: "上一集", symbol: "backward.end.fill")
                        }
                        Button { showingEpisodes.toggle() } label: {
                            episodeLabel("选集", symbol: "list.bullet")
                        }
                        .disabled(!controller.canSelectEpisode)
                        .accessibilityLabel("播放器内选集")
                        .help("选集，当前为\(steps.number(controller.item))")
                        .popover(isPresented: $showingEpisodes, arrowEdge: .bottom) {
                            if let sequence = controller.episodeSequence { episodePicker(sequence) }
                        }
                        if showsTransport, let next = steps.next {
                            episodeButton(next, title: "下一集", symbol: "forward.end.fill")
                        }
                    }
                    if controller.supportsSeriesSkip {
                        if hasEpisodes { Divider().frame(height: 16).opacity(0.35) }
                        Button { showingSkipSettings.toggle() } label: {
                            episodeLabel("本剧片头片尾", symbol: "forward.frame")
                        }
                        .disabled(!controller.canConfigureSeriesSkip)
                        .help("此 Mac 记住本剧设置。片头下次播放生效，片尾保存后生效。")
                        .accessibilityLabel("本剧片头片尾设置")
                        .popover(isPresented: $showingSkipSettings, arrowEdge: .bottom) {
                            PlaybackEpisodeSkipSettings(controller: controller)
                        }
                    }
                    if let next = steps.next {
                        Divider().frame(height: 16).opacity(0.35)
                        HStack(spacing: 6) {
                            // A switch rendered over video can omit its implicit caption.
                            // Keep the visible title and the native switch's accessible name explicit.
                            Text("本次自动连播")
                                .foregroundStyle(.white)
                                .background(SeatSidebarGeometry(id: "player-autoplay-caption"))
                                .accessibilityHidden(true)
                            Toggle("本次自动连播", isOn: $controller.autoPlayNextEpisode)
                                .labelsHidden().toggleStyle(.switch)
                                .accessibilityLabel("本次自动连播")
                                .disabled(controller.switchingEpisode)
                        }
                        .help("本集结束后自动播放\(steps.number(next))。仅本次播放和连续选集生效。")
                    }
                }
                .font(.system(size: 13, weight: .medium))
                .controlSize(.small).buttonStyle(.plain)
            }

            if controller.switchingEpisode {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(controller.episodeRecoveryChoice == nil ? "正在切换单集…" : "请选择续播位置")
                        .font(.caption).foregroundStyle(.secondary)
                }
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
            chooseCurrentSeason()
            interaction.setPopoverOpen(showingEpisodes, owner: selectionOwner)
            interaction.setPopoverOpen(controller.episodeRecoveryChoice != nil, owner: recoveryOwner)
            interaction.setPopoverOpen(showingSkipSettings, owner: skipSettingsOwner)
        }
        .onChange(of: controller.item.id) { chooseCurrentSeason() }
        .onChange(of: showingEpisodes) { interaction.setPopoverOpen(showingEpisodes, owner: selectionOwner) }
        .onChange(of: showingSkipSettings) { interaction.setPopoverOpen(showingSkipSettings, owner: skipSettingsOwner) }
        .onChange(of: controller.episodeRecoveryChoice != nil) {
            interaction.setPopoverOpen(controller.episodeRecoveryChoice != nil, owner: recoveryOwner)
        }
        .onDisappear {
            interaction.setPopoverOpen(false, owner: selectionOwner)
            interaction.setPopoverOpen(false, owner: recoveryOwner)
            interaction.setPopoverOpen(false, owner: skipSettingsOwner)
        }
    }

    private func episodeLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .foregroundStyle(.white)
            .frame(minHeight: 28).contentShape(Rectangle())
    }

    private func episodeButton(_ episode: MediaItem, title: String, symbol: String) -> some View {
        Button { select(episode) } label: {
            episodeLabel(title, symbol: symbol)
        }
        .disabled(!controller.canSelectEpisode)
        .help("保存当前集进度，播放\(controller.episodeNavigation.number(episode))")
        .accessibilityLabel(title)
    }

    private func episodePicker(_ sequence: EpisodeSequence) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("选择单集").font(.headline)
                Spacer()
                if !sequence.displaySeasons.isEmpty {
                    Picker("选集季", selection: $selectedSeasonID) {
                        Text("全部季").tag("")
                        ForEach(sequence.displaySeasons) { season in
                            Text(EpisodeDisplay.season(season)).tag(season.id)
                        }
                    }.labelsHidden().frame(width: 150)
                }
            }
            let episodes = EpisodeNavigationPresentation.episodes(in: sequence, selectedSeasonID: selectedSeasonID)
            if episodes.isEmpty {
                Text("这一季还没有可播放的单集。").foregroundStyle(.secondary).padding(.vertical, 20)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 5) {
                            ForEach(episodes) { episode in
                                episodeRow(episode).id(episode.id)
                            }
                        }
                    }
                    .frame(height: min(400, CGFloat(episodes.count) * 68))
                    .onAppear { proxy.scrollTo(controller.item.id, anchor: .center) }
                }
            }
            Divider()
            Text("切换前保存当前集，各集分别续播。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(18).frame(width: 440)
    }

    private func episodeRow(_ episode: MediaItem) -> some View {
        let current = episode.id == controller.item.id
        let number = controller.episodeNavigation.number(episode)
        let title = EpisodeDisplay.distinctTitle(episode, number: number)
        let description = [number, title].compactMap { $0 }.joined(separator: "，")
        return HStack(spacing: 10) {
            Button { select(episode) } label: {
                HStack(spacing: 10) {
                    Image(systemName: current ? "play.circle.fill" : "play.circle")
                        .font(.system(size: 20)).foregroundStyle(current ? Color.accentColor : Color.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title ?? number)
                            .font(.system(size: 13, weight: .medium)).lineLimit(1)
                        if title != nil || current {
                            HStack(spacing: 7) {
                                if title != nil { Text(number) }
                                if current { Text("当前集").foregroundStyle(Color.accentColor) }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled((current && controller.isActive) || !controller.canSelectEpisode)
            .accessibilityLabel("\(description)，\(current ? "当前集" : "播放本集")")

            Button("从头播放") { select(episode, fromBeginning: true) }
                .buttonStyle(.borderless).font(.caption)
                .disabled(!controller.canSelectEpisode)
                .accessibilityLabel("\(description)，从头播放")
        }
        .padding(.horizontal, 10).padding(.vertical, 10)
        .background(current ? Color.accentColor.opacity(0.12) : Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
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

    private func chooseCurrentSeason() {
        guard let sequence = controller.episodeSequence else { selectedSeasonID = ""; return }
        selectedSeasonID = EpisodeNavigationPresentation.seasonID(for: controller.item.id, in: sequence)
    }

    private func select(_ episode: MediaItem, fromBeginning: Bool = false) {
        showingEpisodes = false
        interaction.setPopoverOpen(false, owner: selectionOwner)
        controller.selectEpisode(id: episode.id, fromBeginning: fromBeginning)
    }
}
