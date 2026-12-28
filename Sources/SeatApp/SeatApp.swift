import AppKit
import SwiftUI

@MainActor
final class SeatApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var model: ApplicationModel?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !terminating else { return .terminateLater }
        terminating = true
        Task { @MainActor in
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

#if !SEAT_OFFLINE_DEMO
@main
#endif
struct SeatApp: App {
    @NSApplicationDelegateAdaptor(SeatApplicationDelegate.self) private var delegate
    // Own one reference for the lifetime of the scenes. The main and settings
    // views observe its contents. Observing them again here replaces the
    // window's root view during the very navigation it is already rendering.
    #if SEAT_OFFLINE_DEMO
    @State private var model = OfflineLibrary.makeModel()
    #else
    @State private var model = ApplicationModel()
    #endif

    var body: some Scene {
        Window("Seat", id: "main") {
            SeatRootView(model: model)
                .preferredColorScheme(.dark)
                .tint(SeatStyle.accent)
                .modifier(MainWindowLayout())
                .modifier(WindowToolbarAlignment())
                .onAppear { delegate.model = model; model.refresh(automatic: true) }
        }
        .defaultSize(width: MainWindowGeometry.preferredSize.width, height: MainWindowGeometry.preferredSize.height)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            SeatNavigationCommands()
            PlaybackCommands()
            CommandGroup(after: .newItem) {
                Button("添加媒体服务器…") { model.reauthenticate = nil; model.showLogin = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
        }
        Settings {
            SeatSettingsView(model: model)
                .preferredColorScheme(.dark)
                .tint(SeatStyle.accent)
        }
        .windowResizability(.contentSize)
    }
}
