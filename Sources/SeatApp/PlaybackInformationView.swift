import SwiftUI
import SeatPlayback

struct PlaybackInfoButton: View {
    @ObservedObject var controller: NativePlaybackController
    @ObservedObject var interaction: PlaybackInteractionController
    @State private var showingInfo = false
    // The window accessory and the full-screen overlay may briefly coexist during a transition.
    @State private var owner = UUID().uuidString

    var body: some View {
        Button { showingInfo.toggle() } label: {
            Image(systemName: "info")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 18, height: 18)
        }
        .seatGlassButton()
        .buttonBorderShape(.circle)
        .controlSize(.regular)
        .frame(width: 32, height: 28)
        .accessibilityLabel("播放信息")
        .help("播放信息")
        .popover(isPresented: $showingInfo, arrowEdge: .top) {
            PlaybackInformationView(controller: controller, interaction: interaction)
        }
        .onChange(of: showingInfo) { _, open in interaction.setPopoverOpen(open, owner: owner) }
        .onChange(of: interaction.isFullScreen) { showingInfo = false }
        .onHover { interaction.setControlsHovered($0, owner: owner) }
        .onDisappear {
            interaction.setPopoverOpen(false, owner: owner)
            interaction.setControlsHovered(false, owner: owner)
        }
    }
}

struct PlaybackInformationView: View {
    @ObservedObject var controller: NativePlaybackController
    @ObservedObject var interaction: PlaybackInteractionController

    private var playingIndex: Int? {
        guard let id = controller.playingMediaSourceID else { return nil }
        return MediaDetailInformation.versionIndex(id: id, sources: controller.item.mediaSources)
    }

    private var playingVersion: String? {
        let sources = controller.item.mediaSources
        guard let index = playingIndex else { return nil }
        let title = MediaDetailInformation.versionTitle(sources[index])
        return sources.count > 1 ? "版本 \(index + 1) · \(title)" : title
    }

    private var bitDepth: Int? {
        let item = controller.item
        guard let index = playingIndex, let depth = item.playbackVideoStream(for: item.mediaSources[index])?.bitDepth,
              (1...32).contains(depth) else { return nil }
        return depth
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("播放信息").font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 8) {
                informationRow("来源", value: controller.connection.name, marker: "player-source")
                informationRow("播放方式", value: controller.playbackLabel)
                if controller.item.type == "Episode" {
                    informationRow("当前集", value: controller.episodeNavigation.number(controller.item))
                }
                if let playingVersion {
                    informationRow("当前版本", value: playingVersion)
                }
                informationRow("进度同步", value: controller.syncMessage,
                               accessibilityLabel: "播放进度同步状态", marker: "player-sync")
            }
            if let state = controller.localEngine?.snapshot, state.loaded, state.failure == nil {
                Divider()
                PlaybackStatisticsView(state: state, bitDepth: bitDepth, mode: controller.interfacePreferences.playbackCache.mode)
                    .equatable()
            }
            if !interaction.isFullScreen {
                Divider()
                HStack {
                    Text("当前窗口").font(.subheadline.weight(.semibold))
                    Spacer()
                    Toggle("窗口置顶", isOn: Binding(get: { controller.isWindowOnTop }, set: { pinned in
                        if pinned != controller.isWindowOnTop { controller.toggleWindowOnTop() }
                    }))
                    .toggleStyle(.switch).controlSize(.small)
                    .accessibilityLabel("窗口置顶")
                    .help("只影响当前窗口。新窗口使用此 Mac 的默认设置。")
                }
            }
        }
        .font(.body)
        .padding(16)
        .frame(width: 330, alignment: .leading)
        .background(SeatChrome.raised)
        .preferredColorScheme(.dark)
    }

    private func informationRow(_ title: String, value: String, accessibilityLabel: String? = nil,
                                marker: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title).foregroundStyle(.secondary).frame(width: 62, alignment: .leading)
            Text(value).foregroundStyle(.primary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                .help(value)
                .background {
                    if let marker { SeatSidebarGeometry(id: marker) }
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityValue(value)
    }
}

/// Keep the measured values stable between samples even while the playhead
/// publishes frame updates. Compatibility playback never displays mpv data.
private struct PlaybackStatisticsView: View, Equatable {
    let stats: PlaybackStatistics?
    let video: String
    let decoder: String
    let mode: PlaybackCacheSettings.Mode
    let buffering: Bool
    let seeking: Bool
    let speed: Double

    init(state: LocalPlaybackSnapshot, bitDepth: Int?, mode: PlaybackCacheSettings.Mode) {
        stats = state.statistics
        self.mode = mode
        buffering = state.buffering
        seeking = state.seeking
        speed = state.playbackRate
        var parts = [String]()
        if let codec = state.videoCodec { parts.append(codec == "h264" ? "H.264" : codec.uppercased()) }
        if let bitDepth { parts.append("\(bitDepth) bit") }
        if state.videoWidth > 0, state.videoHeight > 0 { parts.append("\(state.videoWidth) × \(state.videoHeight)") }
        video = parts.isEmpty ? "—" : parts.joined(separator: " · ")
        switch state.hardwareDecoder {
        case "videotoolbox", "videotoolbox-copy": decoder = "VideoToolbox"
        case "no": decoder = "软件解码"
        case let other?: decoder = other
        case nil: decoder = "—"
        }
    }

    private var status: String {
        if seeking { return "正在定位" }
        if buffering { return "正在缓冲" }
        guard let stats else { return "正在采样" }
        if stats.reachedEnd { return "已读至片尾" }
        if stats.idle { return "预读空闲" }
        return "预读中"
    }

    private var cacheTitle: String {
        if stats?.memoryLimited == true { return "预读缓存 · 内存受限" }
        switch mode {
        case .smart: return stats?.extended == true ? "智能缓存 · 加长预读" : "智能缓存"
        case .economy: return "节省内存"
        case .large: return "大容量缓存"
        case .custom: return "自定义缓存"
        }
    }

    private func number(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        if value > 0 && value < 0.1 { return "<0.1" }
        return String(format: "%.1f", value)
    }

    private var bufferHelp: String {
        let explanation = "当前播放位置之后已预读的影片时长。"
        guard let duration = stats?.bufferedSeconds, speed > 0 else { return explanation }
        return explanation + "按当前倍速约可播放 \(number(duration / speed)) 秒。"
    }

    private func metric(_ title: String, _ value: Double?, unit: String) -> some View {
        let label = number(value)
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(SeatChrome.secondaryText)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(label).font(.system(size: 15, weight: .medium)).monospacedDigit()
                if label != "—" { Text(unit).font(.caption).foregroundStyle(SeatChrome.secondaryText) }
            }
            .lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(title)
        .accessibilityValue(label == "—" ? "暂无数据" : "\(label) \(unit)")
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(SeatChrome.secondaryText)
            Spacer(minLength: 8)
            Text(value).lineLimit(1).minimumScaleFactor(0.8).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("实时播放").font(.subheadline.weight(.semibold))
                Spacer()
                Text(status).font(.callout).foregroundStyle(buffering ? Color.orange : SeatChrome.accent)
            }
            HStack(spacing: 8) {
                metric(stats?.isAverageBitrate == true ? "平均码率" : "媒体码率",
                       stats?.mediaBitsPerSecond.map { $0 / 1_000_000 }, unit: "Mbps")
                    .help("媒体码率按当前音视频包估算。暂时无法测量时，显示文件大小和时长推算的平均码率。")
                metric("读取速度", stats?.inputBytesPerSecond.map { $0 * 8 / 1_000_000 }, unit: "Mbps")
                    .help("网络原画按最近收到的正片数据计算。缓存已满、读取中断或读到片尾时可能降至零。")
                metric("已缓冲", stats?.bufferedSeconds, unit: "秒")
                    .help(bufferHelp)
            }
            let bytes = stats?.forwardBytes
            let limit = stats?.capacityBytes
            VStack(spacing: 5) {
                row(cacheTitle, "\(number(bytes.map { $0 / 1_048_576 })) / \(limit.map { String(format: "%.0f", $0 / 1_048_576) } ?? "—") MiB")
                ProgressView(value: min(1, (bytes ?? 0) / (limit ?? 1)))
                    .progressViewStyle(.linear).tint(SeatChrome.accent)
                    .accessibilityHidden(true)
            }
            .help("前方已预读的数据量和当前上限。调低上限后，原有数据会随播放逐步释放。")
            row("视频", video)
            row("解码器", decoder)
            row("丢帧", "解码 \(stats?.decoderDrops.map(String.init) ?? "—") · 输出 \(stats?.outputDrops.map(String.init) ?? "—")")
        }
        .font(.callout)
    }
}
