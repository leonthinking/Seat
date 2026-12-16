import SwiftUI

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

    private var playingVersion: String? {
        let sources = controller.item.mediaSources
        guard let id = controller.playingMediaSourceID,
              let index = MediaDetailInformation.versionIndex(id: id, sources: sources) else { return nil }
        let title = MediaDetailInformation.versionTitle(sources[index])
        return sources.count > 1 ? "版本 \(index + 1) · \(title)" : title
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
