import SwiftUI

/// Leave native buttons and pop-up menus neutral. The app accent is used
/// by macOS for selected controls, while links need contrast on white.
struct SettingsAppearance: ViewModifier {
    // Match the native toolbar, including a user's macOS accent override.
    // SwiftPM previews and tests run without the main app's asset catalog.
    static let accent = Color(nsColor: NSColor(name: nil) { _ in
        let source: NSColor = Bundle.main.object(forInfoDictionaryKey: "NSAccentColorName") == nil
            ? NSColor(srgbRed: 200 / 255, green: 16 / 255, blue: 46 / 255, alpha: 1)
            : .controlAccentColor
        return readableAccent(source)
    })

    nonisolated static func readableAccent(_ color: NSColor) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return .black }
        // On white, 0.18 leaves a little rounding room above 4.5:1 contrast.
        let ink = SeatChromeRGB(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent)
            .limitingLuminance(to: 0.18)
        return NSColor(srgbRed: ink.red, green: ink.green, blue: ink.blue, alpha: 1)
    }

    static let warning = Color(red: 0.56, green: 0.32, blue: 0.03)
    static let error = Color(red: 0.72, green: 0.13, blue: 0.16)

    func body(content: Content) -> some View {
        content
            .background(.white)
            .preferredColorScheme(.light)
    }
}

/// Keep the footer outside the scroller so errors and page actions remain
/// reachable when there is less room than the selected page needs.
struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
        }
        .scrollBounceBehavior(.basedOnSize)
        .toggleStyle(.checkbox)
    }
}

/// A common control column keeps the position of menus stable across tabs.
struct SettingsRow<Content: View>: View {
    private let title: String
    private let labelID: String?
    private let content: Content

    init(_ title: String, labelID: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.labelID = labelID
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                if let labelID {
                    Text(title).accessibilityIdentifier(labelID)
                } else {
                    Text(title)
                }
            }
            .frame(width: 238, alignment: .trailing)
            VStack(alignment: .leading, spacing: 7) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SettingsNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.primary.opacity(0.66))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsDivider: View {
    var body: some View { Divider().padding(.vertical, 5) }
}

extension View {
    /// Hide the redundant visual label, retaining the picker's spoken name.
    @ViewBuilder func settingsPicker(width: CGFloat = 158) -> some View {
        let picker = pickerStyle(.menu).labelsHidden().frame(width: width, alignment: .leading)
        if #available(macOS 26, *) {
            picker.buttonSizing(.flexible)
        } else {
            picker
        }
    }
}

struct SettingsFooter: View {
    @ObservedObject var model: ApplicationModel
    let page: SettingsPage
    @State private var confirmingReset = false

    var body: some View {
        // Resizing or collapsing the sidebar publishes a narrower observation
        // than normal settings writes and can be the only change on General.
        let current = page == .general ? model.sidebarPreferences : model.applicationPreferences
        Divider().padding(.horizontal, 20)
        if let error = model.preferencesError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(SettingsAppearance.error)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.top, 10)
                .accessibilityIdentifier("settings-save-error")
        }
        HStack(spacing: 12) {
            SettingsNote("设置仅保存在此 Mac")
            Spacer()
            Button("恢复此页默认…") { confirmingReset = true }
                .disabled(page.restoringDefaults(in: current) == current)
                .accessibilityHint("恢复“\(page.title)”的默认值，不影响其他页面")
                .accessibilityIdentifier("settings-reset-\(page.rawValue)")
                .help("仅恢复本页设置，保留服务器、观看进度、本剧跳过设置和各版本的字幕与音轨选择")
                .confirmationDialog("恢复“\(page.title)”的默认设置？", isPresented: $confirmingReset,
                                    titleVisibility: .visible) {
                    Button("恢复默认", role: .destructive) {
                        // Other settings can change while the dialog is open.
                        model.updateApplicationPreferences(page.restoringDefaults(in: model.applicationPreferences))
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text(page.resetExplanation)
                }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}
