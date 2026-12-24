import SwiftUI
import SeatCore

enum SeatSidebarMetrics {
    static let width: CGFloat = 192
    static let rowHeight: CGFloat = 36
    static let rowSpacing: CGFloat = 4
    static let horizontalInset: CGFloat = 8
    static let iconWidth: CGFloat = 18
    static let titlebarHeight: CGFloat = 52
}

/// Library navigation follows the server's actual names and identities. Two
/// movie libraries remain two destinations rather than a fabricated category.
struct SeatSidebarLibraryDestination: Identifiable, Equatable {
    let id: String
    let title: String
    let icon: String

    init(_ library: MediaLibrary, title: String) {
        id = library.id
        self.title = title
        switch library.collectionType?.lowercased() {
        case "tvshows": icon = "tv"
        case "movies": icon = "film"
        default: icon = "folder"
        }
    }

    func isSelected(page: String, libraryID: String) -> Bool {
        BrowseDestination(rawValue: page)?.isLibraryList == true && libraryID == id
    }
}

/// Geometry is reported from the actual controls so layout checks do not depend
/// on offscreen accessibility exposure or assume the old floating-card gutters.
struct SeatSidebarFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

struct SeatSidebarGeometry: View {
    let id: String
    var body: some View {
        GeometryReader { geometry in
            Color.clear.preference(key: SeatSidebarFrameKey.self, value: [id: geometry.frame(in: .global)])
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct SeatSidebarAppearancePolicy: Equatable {
    let isOpaque: Bool
    let emphasizesBoundary: Bool
    let allowsAnimation: Bool
    let tone: DetailArtworkTone

    init(reduceTransparency: Bool, increasedContrast: Bool, reduceMotion: Bool, tone: DetailArtworkTone = .neutral) {
        isOpaque = reduceTransparency || increasedContrast
        emphasizesBoundary = increasedContrast
        allowsAnimation = !reduceMotion
        self.tone = isOpaque ? .neutral : tone
    }

    static let darkInk = Color(red: 0.02, green: 0.045, blue: 0.05)
    var ink: Color { tone == .light ? Self.darkInk : .white }
    var secondaryInk: Color { tone == .neutral ? SeatChrome.secondaryText : ink.opacity(0.93) }
    var accent: Color {
        tone == .light ? Color(red: 0.035, green: 0.16, blue: 0.14) : SeatChrome.accent
    }
}

/// Destination selection and the current server communicate different things:
/// the former is where the user is, the latter is the context being browsed.
enum SeatSidebarRowRole: Equatable {
    case destination, connection, action
}

struct SeatSidebarRowPresentation: Equatable {
    let policy: SeatSidebarAppearancePolicy
    let fillOpacity: Double
    let boundaryOpacity: Double
    let focusOpacity: Double
    let textOpacity: Double
    let accentOpacity: Double
    let allowsAnimation: Bool

    init(role: SeatSidebarRowRole, selected: Bool, hovered: Bool, pressed: Bool,
         focused: Bool, isActive: Bool, policy: SeatSidebarAppearancePolicy) {
        self.policy = policy
        let base: Double = selected ? (role == .destination ? 0.14 : 0.044) : 0
        // Leave room for actual antialiased glyphs, not just ideal white text,
        // when a selected row is pressed over the brightest allowed field.
        let interaction: Double = pressed ? 0.07 : (hovered ? 0.045 : 0)
        fillOpacity = (base + interaction) * (isActive ? 1 : 0.72) * (policy.tone == .neutral ? 1 : 0.45)
        boundaryOpacity = policy.emphasizesBoundary && (selected || hovered || pressed) ? 0.58 : 0
        // Focus is an outline, independent of hover/press/selection fill. It
        // remains visible on an already selected destination.
        focusOpacity = focused ? (isActive ? 0.90 : 0.70) : 0
        textOpacity = isActive ? (selected && role == .destination ? 0.98 : 0.92) : 0.88
        accentOpacity = isActive ? 1 : 0.74
        allowsAnimation = policy.allowsAnimation
    }
}

/// Row states sit above the sidebar's own contrast backing.
struct SeatSidebarRowBackground: View {
    let presentation: SeatSidebarRowPresentation

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(presentation.policy.ink.opacity(presentation.fillOpacity))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(presentation.boundaryOpacity), lineWidth: 1)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(presentation.policy.accent.opacity(presentation.focusOpacity), lineWidth: 2)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct SeatSidebarRowStyle: ButtonStyle {
    var role: SeatSidebarRowRole = .action
    let selected: Bool
    let focused: Bool
    let isActive: Bool
    let policy: SeatSidebarAppearancePolicy

    func makeBody(configuration: Configuration) -> some View {
        SeatSidebarRowSurface(label: configuration.label, role: role, selected: selected,
                                 pressed: configuration.isPressed, focused: focused,
                                 isActive: isActive, policy: policy)
    }
}

private struct SeatSidebarRowSurface<Label: View>: View {
    let label: Label
    let role: SeatSidebarRowRole
    let selected: Bool
    let pressed: Bool
    let focused: Bool
    let isActive: Bool
    let policy: SeatSidebarAppearancePolicy
    @State private var hovered = false

    private var presentation: SeatSidebarRowPresentation {
        .init(role: role, selected: selected, hovered: hovered, pressed: pressed,
              focused: focused, isActive: isActive, policy: policy)
    }

    var body: some View {
        label
            .background(SeatSidebarRowBackground(presentation: presentation))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .animation(presentation.allowsAnimation ? .easeOut(duration: 0.12) : nil, value: hovered)
            .animation(presentation.allowsAnimation ? .easeOut(duration: 0.08) : nil, value: pressed)
            .animation(presentation.allowsAnimation ? .easeOut(duration: 0.12) : nil, value: focused)
    }
}

/// Both the visible sidebar and the collapsed Go menu use these same routes.
struct SeatNavigationEntry: Identifiable {
    let destination: BrowseDestination
    let icon: String
    var id: String { destination.rawValue }

    static let common: [Self] = [
        .init(destination: .home, icon: "house"),
        .init(destination: .continuing, icon: "clock.arrow.circlepath"),
        .init(destination: .favorites, icon: "heart"),
        .init(destination: .recent, icon: "plus.square.on.square")
    ]
    static func common(for connection: ServerConnection?) -> [Self] {
        common.filter { $0.destination.isAvailable(on: connection) }
    }

    static let types: [Self] = [
        .init(destination: .movies, icon: "film"),
        .init(destination: .series, icon: "tv"),
        .init(destination: .other, icon: "ellipsis.circle")
    ]
}

enum SidebarSection {
    case common, types, libraries
}

@Observable
final class SidebarDisclosure {
    private var collapsed: Set<SidebarSection> = []

    func isExpanded(_ section: SidebarSection) -> Bool { !collapsed.contains(section) }

    func toggle(_ section: SidebarSection) {
        if collapsed.remove(section) == nil { collapsed.insert(section) }
    }
}

struct SeatSidebar: View {
    @ObservedObject var model: ApplicationModel
    private let appearanceOverride: SeatSidebarAppearancePolicy?
    private let width: CGFloat
    @State private var disclosure: SidebarDisclosure
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.controlActiveState) private var controlActiveState
    @FocusState private var focusedRow: String?

    init(model: ApplicationModel, appearanceOverride: SeatSidebarAppearancePolicy? = nil,
         width: CGFloat = SeatSidebarMetrics.width, disclosure: SidebarDisclosure = SidebarDisclosure()) {
        _disclosure = State(initialValue: disclosure)
        self.model = model
        self.appearanceOverride = appearanceOverride
        self.width = width.isFinite ? max(0, width) : SeatSidebarMetrics.width
    }

    private var appearancePolicy: SeatSidebarAppearancePolicy {
        appearanceOverride ?? .init(reduceTransparency: reduceTransparency,
                                    increasedContrast: contrast == .increased, reduceMotion: reduceMotion)
    }

    private var surfacePolicy: SeatSurfacePolicy {
        .init(reduceTransparency: appearancePolicy.isOpaque,
              increasedContrast: appearancePolicy.emphasizesBoundary,
              reduceMotion: !appearancePolicy.allowsAnimation, isActive: isActive)
    }

    private var isActive: Bool { controlActiveState != .inactive }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            navigationAndSources
                .padding(.top, SeatSidebarMetrics.titlebarHeight)

            VStack(spacing: SeatSidebarMetrics.rowSpacing) {
                navigation("管理服务器", icon: "externaldrive.connected.to.line.below", destination: "servers")
                SettingsLink {
                    rowLabel("设置", icon: "gearshape")
                }
                .buttonStyle(rowStyle(focusID: "settings"))
                .focused($focusedRow, equals: "settings")
                .focusEffectDisabled()
                .accessibilityIdentifier("navigation-settings")
                .help("打开 Seat 设置（⌘,）")
                .background(SeatSidebarGeometry(id: "navigation-settings"))
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .background(SeatSidebarGeometry(id: "footer"))
        }
        .padding(.horizontal, SeatSidebarMetrics.horizontalInset)
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .top)
        .foregroundStyle(appearancePolicy.ink.opacity(0.96))
        .background {
            Group {
                if appearancePolicy.tone == .neutral {
                    Color.clear.seatSurface(role: .navigation, cornerRadius: 0, policyOverride: surfacePolicy)
                } else {
                    // The shared recommendation field paints behind the split.
                    Color.clear.overlay(alignment: .trailing) {
                        Rectangle().fill(appearancePolicy.ink.opacity(0.14)).frame(width: 1)
                    }
                }
            }
            .background(SeatSidebarGeometry(id: "sidebar-surface"))
            .ignoresSafeArea(.container, edges: [.top, .bottom])
        }
        .background(SeatSidebarGeometry(id: "sidebar"))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sidebar")
    }

    var libraryDestinations: [SeatSidebarLibraryDestination] {
        let titles = model.libraryTitles
        return model.libraryDisplayLibraries.map { SeatSidebarLibraryDestination($0, title: titles[$0.id] ?? $0.name) }
    }

    private var navigationAndSources: some View {
        let pendingLibraryCount = model.libraryDisplayLibraries.isEmpty && model.libraryListPending
            ? Set(model.connection?.libraryIDs ?? []).count : 0
        return VStack(spacing: SeatSidebarMetrics.rowSpacing) {
            if let current = model.connection {
                serverMenu(current)
            } else {
                Button {
                    model.reauthenticate = nil
                    model.showLogin = true
                } label: {
                    rowLabel("添加服务器", icon: "plus")
                }
                .buttonStyle(rowStyle(focusID: "add-server"))
                .focused($focusedRow, equals: "add-server")
                .focusEffectDisabled()
                .accessibilityIdentifier("sidebar-add-server")
                .background(SeatSidebarGeometry(id: "add-server"))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: SeatSidebarMetrics.rowSpacing) {
                    groupHeading("常用", icon: "play.rectangle", id: "media-header", section: .common)
                    if disclosure.isExpanded(.common) {
                        ForEach(SeatNavigationEntry.common(for: model.connection)) { entry in
                            if entry.destination == .home || model.connection != nil {
                                navigation(entry.destination.title, icon: entry.icon, destination: entry.id)
                            }
                        }
                    }

                    if model.connection != nil {
                        groupHeading("按类型浏览", icon: "square.grid.2x2", id: "types-header", section: .types)
                        if disclosure.isExpanded(.types) {
                            ForEach(SeatNavigationEntry.types) { entry in
                                navigation(entry.destination.title, icon: entry.icon, destination: entry.id)
                            }
                        }
                        groupHeading("我的片库", icon: "folder", id: "libraries-header", section: .libraries)
                        if disclosure.isExpanded(.libraries) {
                            ForEach(libraryDestinations) { library($0) }
                            if model.libraryDisplayLibraries.isEmpty && pendingLibraryCount == 0 {
                                Button {
                                    model.reauthenticate = model.connection
                                    model.showLogin = true
                                } label: {
                                    rowLabel("选择片库", icon: "folder.badge.plus")
                                }
                                .buttonStyle(rowStyle(focusID: "choose-libraries"))
                                .focused($focusedRow, equals: "choose-libraries")
                                .focusEffectDisabled()
                                .help("重新登录以选择片库")
                                .accessibilityIdentifier("sidebar-choose-libraries")
                                .background(SeatSidebarGeometry(id: "choose-libraries"))
                            }
                            ForEach(0..<pendingLibraryCount, id: \.self) { _ in
                                HStack(spacing: 10) {
                                    RoundedRectangle(cornerRadius: 3).frame(width: SeatSidebarMetrics.iconWidth, height: 14)
                                    Capsule().frame(width: 62, height: 8)
                                }
                                .foregroundStyle(appearancePolicy.secondaryInk.opacity(0.24))
                                .padding(.horizontal, 11)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(height: SeatSidebarMetrics.rowHeight)
                                .accessibilityHidden(true).allowsHitTesting(false)
                            }
                        }
                    }

                }
                .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("sidebar-navigation")
            .background(SeatSidebarGeometry(id: "server-scroll"))
        }
    }

    private func groupHeading(_ title: String, icon: String, id: String, section: SidebarSection) -> some View {
        let expanded = disclosure.isExpanded(section)
        return Button {
            withAnimation(appearancePolicy.allowsAnimation ? .easeInOut(duration: 0.18) : nil) {
                disclosure.toggle(section)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .frame(width: SeatSidebarMetrics.iconWidth)
                Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(appearancePolicy.tone == .neutral ? SeatChrome.tertiaryText : appearancePolicy.secondaryInk)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: SeatSidebarMetrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(rowStyle(focusID: id))
        .focused($focusedRow, equals: id)
        .focusEffectDisabled()
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? "已展开" : "已收起")
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(id)
        .background(SeatSidebarGeometry(id: id))
    }

    private func navigation(_ title: String, icon: String, destination: String) -> some View {
        let selected = model.page == destination
        return Button {
            model.navigate(to: destination)
        } label: {
            rowLabel(title, icon: icon, selected: selected,
                     selectionID: "navigation-selection-\(destination)")
        }
        .buttonStyle(rowStyle(role: .destination, selected: selected, focusID: "navigation-\(destination)"))
        .focused($focusedRow, equals: "navigation-\(destination)")
        .focusEffectDisabled()
        .accessibilityIdentifier("navigation-\(destination)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .background(SeatSidebarGeometry(id: "navigation-\(destination)"))
    }

    private func library(_ destination: SeatSidebarLibraryDestination) -> some View {
        let selected = destination.isSelected(page: model.page, libraryID: model.libraryDisplayID)
        return Button {
            model.navigate(to: "library", libraryID: destination.id)
        } label: {
            rowLabel(destination.title, icon: destination.icon, selected: selected,
                     selectionID: "library-selection-\(destination.id)")
        }
        .buttonStyle(rowStyle(role: .destination, selected: selected, focusID: "library-\(destination.id)"))
        .focused($focusedRow, equals: "library-\(destination.id)")
        .focusEffectDisabled()
        .accessibilityIdentifier("sidebar-library-\(destination.id)")
        .accessibilityLabel(destination.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("浏览 \(destination.title)")
        .background(SeatSidebarGeometry(id: "library-\(destination.id)"))
    }

    private func serverMenu(_ connection: ServerConnection) -> some View {
        let titles = model.serverTitles
        let current = titles[connection.id] ?? connection.name
        return Menu {
            Picker("服务器", selection: Binding(get: { model.connection?.id ?? connection.id }, set: model.switchConnection)) {
                ForEach(model.saved.connections) { item in
                    Text(titles[item.id] ?? item.name).tag(item.id)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button("添加服务器", systemImage: "plus") {
                model.reauthenticate = nil
                model.showLogin = true
            }
        } label: {
            rowLabel(current, icon: "externaldrive", selected: true, role: .connection,
                     selectionID: "selected-indicator-\(connection.id.uuidString)")
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(rowStyle(role: .connection, selected: true, focusID: "source-header"))
        .focused($focusedRow, equals: "source-header")
        .focusEffectDisabled()
        .accessibilityIdentifier("sidebar-source")
        .accessibilityLabel("切换服务器")
        .accessibilityValue(current)
        .help("切换服务器 · \(current)")
        .background(SeatSidebarGeometry(id: "source-header"))
        .background(SeatSidebarGeometry(id: "server-\(connection.id.uuidString)"))
    }

    private func rowStyle(role: SeatSidebarRowRole = .action, selected: Bool = false,
                          focusID: String) -> SeatSidebarRowStyle {
        .init(role: role, selected: selected, focused: focusedRow == focusID,
              isActive: isActive, policy: appearancePolicy)
    }

    private func rowLabel(_ title: String, icon: String, selected: Bool = false,
                          role: SeatSidebarRowRole = .destination, selectionID: String? = nil) -> some View {
        let presentation = SeatSidebarRowPresentation(role: role, selected: selected, hovered: false,
            pressed: false, focused: false, isActive: isActive, policy: appearancePolicy)
        return HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .regular))
                .frame(width: SeatSidebarMetrics.iconWidth)
                .foregroundStyle(selected && role == .destination
                                 ? appearancePolicy.accent.opacity(presentation.accentOpacity)
                                 : appearancePolicy.secondaryInk)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13, weight: selected && role == .destination ? .medium : .regular))
                .foregroundStyle(appearancePolicy.ink.opacity(presentation.textOpacity))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if role == .connection {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(appearancePolicy.secondaryInk)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: SeatSidebarMetrics.rowHeight)
        .overlay(alignment: .leading) {
            if selected, let selectionID {
                Capsule().fill(appearancePolicy.accent.opacity(presentation.accentOpacity))
                    .frame(width: role == .connection ? 3 : 2, height: role == .connection ? 16 : 14)
                    .background(SeatSidebarGeometry(id: selectionID))
                    .padding(.leading, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }
}
