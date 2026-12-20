import AppKit
import SeatCore
import SwiftUI

/// Only identical names need an identifier. Keep it independent of the order
/// returned by the server and never expose an account, URL or raw library ID.
private func navigationTitles<Item: Identifiable>(_ items: [Item], name: KeyPath<Item, String>,
                                                    identity: (Item.ID) -> String) -> [Item.ID: String] {
    var titles: [Item.ID: String] = [:]
    let groups = Dictionary(grouping: items, by: { $0[keyPath: name] })
    for (title, matches) in groups {
        if matches.count == 1 {
            titles[matches[0].id] = title
            continue
        }
        var number = 1
        for item in matches.sorted(by: { identity($0.id) < identity($1.id) }) {
            // An actual library can already be named “电影（1）”.
            while groups["\(title)（\(number)）"] != nil { number += 1 }
            titles[item.id] = "\(title)（\(number)）"
            number += 1
        }
    }
    return titles
}

extension ApplicationModel {
    var libraryTitles: [String: String] { navigationTitles(libraries, name: \.name) { $0 } }
    var serverTitles: [UUID: String] { navigationTitles(saved.connections, name: \.name) { $0.uuidString } }

    func libraryTitle(_ library: MediaLibrary) -> String { libraryTitles[library.id] ?? library.name }
    func serverTitle(_ connection: ServerConnection) -> String { serverTitles[connection.id] ?? connection.name }
}

struct ToolbarGoMenu: View {
    @ObservedObject var model: ApplicationModel
    let includesServers: Bool
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Menu {
            if model.connection != nil {
                if includesServers {
                    Section("服务器") {
                        let titles = model.serverTitles
                        ForEach(model.saved.connections) { connection in
                            Button(titles[connection.id] ?? connection.name,
                                   systemImage: connection.id == model.connection?.id ? "checkmark" : "externaldrive") {
                                model.switchConnection(connection.id)
                            }
                        }
                        Button("添加服务器", systemImage: "plus") {
                            model.reauthenticate = nil
                            model.showLogin = true
                        }
                    }
                }
                Section("常用") { routes(SeatNavigationEntry.common(for: model.connection)) }
                Section("按类型浏览") { routes(SeatNavigationEntry.types) }
                Section("我的片库") {
                    let titles = model.libraryTitles
                    ForEach(model.libraries) { library in
                        Button(titles[library.id] ?? library.name, systemImage: "folder") {
                            model.navigate(to: "library", libraryID: library.id)
                        }
                    }
                    if model.libraries.isEmpty {
                        Button(model.libraryListPending ? "正在读取片库…" : "选择片库", systemImage: "folder.badge.plus") {
                            model.reauthenticate = model.connection
                            model.showLogin = true
                        }
                        .disabled(model.libraryListPending)
                    }
                }
            } else {
                Button("首页", systemImage: "house") { model.navigate(to: "home") }
                Button("添加服务器", systemImage: "plus") {
                    model.reauthenticate = nil
                    model.showLogin = true
                }
            }
            Divider()
            Button("管理服务器", systemImage: "externaldrive.connected.to.line.below") { model.navigate(to: "servers") }
            Button("设置", systemImage: "gearshape") { openSettings() }
        } label: {
            HStack(spacing: 6) {
                Text("前往")
                Image(systemName: "chevron.down").font(.caption2.bold()).accessibilityHidden(true)
            }
            .frame(width: 68, height: 36)
            .contentShape(Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("前往")
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .toolbarMenuSurface()
        .accessibilityLabel("前往")
        .accessibilityValue(model.detail?.name ?? BrowseDestination(rawValue: model.page)?.title ?? "")
        .help("前往常用页面、片库、管理服务器或设置")
        .accessibilityIdentifier("toolbar-go")
    }

    private func routes(_ entries: [SeatNavigationEntry]) -> some View {
        ForEach(entries) { entry in
            Button(entry.destination.title, systemImage: entry.icon) { model.navigate(to: entry.id) }
        }
    }
}

/// Independent of the recommendation's detail button and scroll gestures.
struct HomeToolbarLibraryPicker: View {
    @ObservedObject var model: ApplicationModel
    let maxWidth: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if !model.libraries.isEmpty {
                let titles = model.libraryTitles
                let title = titles[model.selectedLibraryID].map { "当前片库 · \($0)" } ?? "选择片库"
                Menu {
                    ForEach(model.libraries) { library in
                        Button {
                            model.changeLibrary(library.id)
                        } label: {
                            let name = titles[library.id] ?? library.name
                            if library.id == model.selectedLibraryID {
                                Label(name, systemImage: "checkmark")
                            } else {
                                Text(name)
                            }
                        }
                    }
                    Divider()
                    Button("打开当前片库", systemImage: "folder") {
                        model.navigate(to: "library", libraryID: model.selectedLibraryID)
                    }
                    .disabled(model.selectedLibrary == nil)
                } label: {
                    HStack(spacing: 6) {
                        Text(title).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).accessibilityHidden(true)
                    }
                    .foregroundStyle(colorScheme == .light ? Color.black.opacity(0.93) : .white)
                    .padding(.horizontal, 12).frame(height: 36)
                    // Use the current title's ideal width, capped for long
                    // library names. Extra window space belongs to the spacer.
                    .frame(maxWidth: maxWidth)
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Capsule())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(title)
                }
                .menuStyle(.button).menuIndicator(.hidden)
                .toolbarMenuSurface()
                .accessibilityLabel("当前片库")
                .accessibilityValue(titles[model.selectedLibraryID] ?? "选择片库")
                .accessibilityHint("切换首页片库，同步更新片库精选和最近添加")
                .help("\(title) · 切换片库精选和最近添加的范围")
            } else {
                Button {
                    model.reauthenticate = model.connection
                    model.showLogin = true
                } label: {
                    Text(model.libraryListPending ? "正在读取片库…" : "选择片库")
                        .padding(.horizontal, 13).frame(height: 36).contentShape(Capsule())
                }
                .disabled(model.libraryListPending)
                .toolbarMenuSurface()
                .help(model.libraryListPending ? "正在读取片库…" : "重新登录以选择片库")
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("toolbar-library")
    }
}

private extension View {
    @ViewBuilder
    func toolbarMenuSurface() -> some View {
        if #available(macOS 26, *) {
            navigationControlGlass()
        } else {
            modifier(ToolbarCapsuleBackground())
        }
    }
}

struct ToolbarSourcePicker: View {
    @ObservedObject var model: ApplicationModel
    let maxWidth: CGFloat

    var body: some View {
        NativeToolbarSourcePicker(model: model, maxWidth: maxWidth)
            .navigationControlGlass()
    }
}

/// The real pop-up owns the menu, the whole capsule's hit area and keyboard focus.
private struct NativeToolbarSourcePicker: NSViewRepresentable {
    @ObservedObject var model: ApplicationModel
    let maxWidth: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    final class Coordinator: NSObject {
        var model: ApplicationModel
        var choices: [UUID: String] = [:]
        init(_ model: ApplicationModel) { self.model = model }

        @MainActor @objc func selectServer(_ button: NSPopUpButton) {
            if let id = button.selectedItem?.representedObject as? UUID {
                model.switchConnection(id)
            } else if button.selectedItem?.identifier?.rawValue == "add-server" {
                model.reauthenticate = nil
                model.showLogin = true
            }
            // The add action and a failed switch both leave the selection intact.
            let index = model.connection.map { button.indexOfItem(withRepresentedObject: $0.id) } ?? -1
            if button.indexOfSelectedItem != index { button.selectItem(at: index) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .large
        if #available(macOS 26, *) {
            // The toolbar supplies one continuous glass surface behind the label and arrows.
            button.isBordered = false
            button.borderShape = .capsule
            button.alignment = .center
        } else {
            button.bezelStyle = .rounded
        }
        button.lineBreakMode = .byTruncatingMiddle
        button.autoenablesItems = false
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectServer(_:))
        button.setAccessibilityIdentifier("toolbar-source")
        button.setAccessibilityLabel("切换服务器")
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.model = model
        let servers = model.saved.connections
        if button.numberOfItems != servers.count + 2 || !zip(button.itemArray, servers).allSatisfy({
            $0.representedObject as? UUID == $1.id && context.coordinator.choices[$1.id] == $1.name
        }) {
            let titles = model.serverTitles
            let menu = NSMenu()
            context.coordinator.choices.removeAll(keepingCapacity: true)
            for server in servers {
                context.coordinator.choices[server.id] = server.name
                let item = menu.addItem(withTitle: titles[server.id] ?? server.name, action: nil, keyEquivalent: "")
                item.representedObject = server.id
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "添加服务器", action: nil, keyEquivalent: "").identifier = .init("add-server")
            button.menu = menu
        }
        let index = servers.firstIndex { $0.id == model.connection?.id } ?? -1
        if button.indexOfSelectedItem != index { button.selectItem(at: index) }
        button.toolTip = "切换服务器 · \(button.titleOfSelectedItem ?? "")"
        button.isEnabled = isEnabled
        // AppKit applies system contrast to Aqua. The high-contrast names are for matching only.
        let appearance: NSAppearance.Name = colorScheme == .light ? .aqua : .darkAqua
        if button.appearance?.name != appearance { button.appearance = NSAppearance(named: appearance) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        let font = nsView.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .large))
        let titleWidth = ((nsView.titleOfSelectedItem ?? "") as NSString).size(withAttributes: [.font: font]).width
        // Other servers in the menu shouldn't stretch the current label.
        return CGSize(width: min(maxWidth, max(64, ceil(titleWidth) + 42)), height: 36)
    }
}
