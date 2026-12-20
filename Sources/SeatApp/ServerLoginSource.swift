import SeatCore
import SwiftUI

/// Names shown in the Add Server menu. The legacy generic subset remains
/// selectable without relabeling previously saved connections as a NAS brand.
enum ServerLoginSource: String, CaseIterable, Identifiable {
    case emby, jellyfin, plex, fnos, zspace, ugreen, kinoflow, compatible
    var id: Self { self }

    var kind: ServerKind {
        switch self {
        case .emby, .compatible: return .emby
        case .jellyfin: return .jellyfin
        case .plex: return .plex
        case .fnos: return .fnos
        case .zspace: return .zspace
        case .ugreen: return .ugreen
        case .kinoflow: return .kinoflow
        }
    }

    var name: String { self == .compatible ? "Emby 兼容" : kind.name }
    var defaultPath: String { [.ugreen, .zspace, .kinoflow].contains(self) ? "/emby" : "" }
    var usesToken: Bool { self == .plex || self == .kinoflow }
    var usesHostName: Bool { ![.emby, .jellyfin, .plex].contains(self) }
    var hint: String {
        switch self {
        case .emby: return "填写 Emby 服务器地址和本地账号。局域网常用 HTTP 8096。"
        case .jellyfin: return "填写 Jellyfin 服务器地址和账号。局域网常用 HTTP 8096。"
        case .plex: return "通过 Plex 官方网页授权后选择服务器，或使用已有的服务器令牌。"
        case .fnos: return "使用飞牛影视账号和影视服务端口，通常为 8005。仅支持原片直放。"
        case .zspace: return "先在极影视设置媒体库账号。端口以服务器显示为准，仅支持原片直放。"
        case .ugreen: return "在影视中心的「设置 → 媒体服务器」开启媒体库服务，使用媒体库账号登录。"
        case .kinoflow: return "从 KinoFlow 设置复制完整 HTTPS 地址、用户名和 Token。原片将直连支持的网盘。"
        case .compatible: return "请确认服务器已开启 Emby 兼容服务，并核对端口与路径。仅支持原片直放。"
        }
    }

    func applyingDefaults(to form: ServerAddressForm) -> ServerAddressForm {
        var result = form
        result.updateHost(result.host)
        switch self {
        case .ugreen:
            result.useHTTPS = true; result.port = "9443"; result.path = defaultPath
        case .fnos:
            result.useHTTPS = false; result.port = "8005"; result.path = ""
        case .zspace:
            result.useHTTPS = false; result.port = "8021"; result.path = defaultPath
        case .kinoflow:
            result.useHTTPS = true; result.port = ""; result.path = defaultPath
        case .plex:
            result.useHTTPS = true; result.port = "32400"; result.path = ""
        case .emby, .jellyfin, .compatible:
            if result.host.isEmpty { return ServerAddressForm() }
        }
        return result
    }

    var passwordLabel: String {
        switch self {
        case .plex: return "Plex 服务器令牌"
        case .kinoflow: return "Token"
        default: return "密码"
        }
    }
}

extension ServerKind {
    var symbol: String {
        switch self {
        case .emby: return "play.fill"
        case .jellyfin: return "triangle.fill"
        case .plex: return "chevron.right"
        case .fnos: return "externaldrive.fill"
        case .zspace: return "cube.fill"
        case .ugreen: return "externaldrive.connected.to.line.below"
        case .kinoflow: return "cloud.fill"
        }
    }

    var tint: Color {
        switch self {
        case .emby, .ugreen: return .green
        case .jellyfin: return .purple
        case .plex: return .orange
        case .fnos: return .blue
        case .zspace: return .indigo
        case .kinoflow: return .cyan
        }
    }
}

struct PlexLoginServices {
    var requestPin: (String) async throws -> PlexPin
    var open: @MainActor (URL) -> Bool
    var waitForServers: (PlexPin, String) async throws -> [PlexServerResource]

    static let live = PlexLoginServices(
        requestPin: { try await PlexAccountClient(deviceID: $0).requestPin() },
        open: { NSWorkspace.shared.open($0) },
        waitForServers: { pin, deviceID in try await PlexAccountClient(deviceID: deviceID).waitForServers(pin: pin) }
    )
}

/// Keep all choices in one native keyboard-navigable pop-up, including at the
/// minimum sheet width. Menu item identity never depends on translated labels.
struct ServerSourcePicker: NSViewRepresentable {
    @Binding var selection: ServerLoginSource
    @Environment(\.isEnabled) private var isEnabled

    final class Coordinator: NSObject {
        var selection: Binding<ServerLoginSource>
        init(_ selection: Binding<ServerLoginSource>) { self.selection = selection }

        @MainActor @objc func select(_ button: NSPopUpButton) {
            guard let source = button.selectedItem?.representedObject as? ServerLoginSource else { return }
            selection.wrappedValue = source
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selection) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .large
        button.autoenablesItems = false
        button.target = context.coordinator
        button.action = #selector(Coordinator.select(_:))
        button.setAccessibilityIdentifier("server-source")
        button.setAccessibilityLabel("服务器类型")
        for source in ServerLoginSource.allCases {
            button.addItem(withTitle: source.name)
            button.lastItem?.representedObject = source
            let symbol = source == .compatible ? "server.rack" : source.kind.symbol
            button.lastItem?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        button.isEnabled = isEnabled
        button.selectItem(at: button.indexOfItem(withRepresentedObject: selection))
    }
}
