import SwiftUI

struct PlaybackControlLayoutSettings: View {
    @Binding var selection: PlaybackControlLayout
    @State private var editing = false

    var body: some View {
        SettingsRow("按钮布局") {
            Button("自定义控制栏…") { editing = true }
                .accessibilityIdentifier("settings-control-layout")
                .popover(isPresented: $editing) {
                    PlaybackControlLayoutEditor(selection: selection) { updated in
                        selection = updated
                        return selection == updated
                    }
                }
        }
    }
}

private extension PlaybackControlLayout.Item {
    var title: String {
        switch self {
        case .volume: return "音量"
        case .rate: return "播放速度"
        case .subtitles: return "字幕"
        case .audio: return "音轨"
        case .fullScreen: return "全屏"
        case .pictureInPicture: return "画中画"
        }
    }

    var symbol: String {
        switch self {
        case .volume: return "speaker.wave.2.fill"
        case .rate: return "speedometer"
        case .subtitles: return "captions.bubble"
        case .audio: return "waveform"
        case .fullScreen: return "arrow.up.left.and.arrow.down.right"
        case .pictureInPicture: return "pip.enter"
        }
    }
}

/// Both entry points read the last successfully saved layout. A failed edit
/// leaves the checkboxes, list order and live player on that same value.
struct PlaybackControlLayoutEditor: View {
    typealias Item = PlaybackControlLayout.Item
    let selection: PlaybackControlLayout
    let save: (PlaybackControlLayout) -> Bool
    @State private var selectedItem: Item?
    @State private var saveFailed = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("自定义控制栏").font(.headline)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("勾选要显示的按钮。拖动或选中后按 ⌥↑ / ⌥↓ 排序。\n隐藏的操作仍在「更多」中。画中画按钮仅在宽窗口显示。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(selection: $selectedItem) {
                ForEach(selection.order) { item in
                    row(item).tag(item)
                }
                .onMove { offsets, destination in
                    update { $0.move(fromOffsets: offsets, toOffset: destination) }
                }
            }
            .listStyle(.inset)
            .environment(\.defaultMinListRowHeight, 28)
            .frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel("控制栏按钮顺序")
            transportToggle("后退与前进", symbol: "gobackward", \.showSeeking)
            transportToggle("上一集与下一集", symbol: "backward.end.fill", \.showEpisodeNavigation)
            Divider()
            HStack {
                Button("恢复默认") { update { $0 = PlaybackControlLayout() } }
                    .disabled(selection == PlaybackControlLayout())
                    .accessibilityIdentifier("control-layout-reset")
                Spacer()
                Text("播放、进度条和「更多」始终可用。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if saveFailed {
                Label("未能保存控制栏，已保留上次设置。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(colorScheme == .light ? SettingsAppearance.error : .red)
                    .accessibilityIdentifier("control-layout-save-error")
            }
        }
        .font(.system(size: 13)).foregroundStyle(.primary)
        .buttonStyle(.bordered).toggleStyle(.checkbox).controlSize(.small)
        .padding(16).frame(width: 364)
        .onExitCommand { dismiss() }
    }

    private func row(_ item: Item) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).accessibilityHidden(true)
            Image(systemName: item.symbol).frame(width: 18).accessibilityHidden(true)
            Text(item.title)
            Spacer()
            moveButton(item, up: true)
            moveButton(item, up: false)
            Toggle("显示\(item.title)", isOn: Binding(get: { !selection.hidden.contains(item) }, set: { visible in
                update { layout in
                    if visible { layout.hidden.remove(item) }
                    else { layout.hidden.insert(item) }
                }
            }))
            .labelsHidden()
            .accessibilityIdentifier("control-layout-\(item.rawValue)")
        }
        .contentShape(Rectangle())
    }

    private func moveButton(_ item: Item, up: Bool) -> some View {
        let title = (up ? "上移" : "下移") + item.title
        let shortcut = KeyboardShortcut(up ? .upArrow : .downArrow, modifiers: .option)
        let atEdge = item == (up ? selection.order.first : selection.order.last)
        return Button {
            guard let index = selection.order.firstIndex(of: item) else { return }
            selectedItem = item
            update { $0.move(fromOffsets: [index], toOffset: up ? index - 1 : index + 2) }
        } label: {
            Image(systemName: up ? "chevron.up" : "chevron.down")
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).help(title).accessibilityLabel(title)
        .keyboardShortcut(selectedItem == item ? shortcut : nil)
        .disabled(atEdge).opacity(atEdge ? 0.3 : 1)
    }

    private func transportToggle(_ title: String, symbol: String,
                                 _ keyPath: WritableKeyPath<PlaybackControlLayout, Bool>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 18).accessibilityHidden(true)
            Text(title).accessibilityHidden(true)
            Spacer()
            Toggle("显示\(title)", isOn: Binding(get: { selection[keyPath: keyPath] }, set: { value in
                update { $0[keyPath: keyPath] = value }
            }))
            .labelsHidden()
        }
        .padding(.horizontal, 16)
    }

    private func update(_ edit: (inout PlaybackControlLayout) -> Void) {
        var value = selection
        edit(&value)
        guard value != selection else { return }
        saveFailed = !save(value)
    }
}
