import AppKit
import SwiftUI
import SeatCore

struct DetailFocusContext {
    var request: DetailReturnFocusRequest?
    var consume: (String) -> Bool = { _ in false }
    var cancel: () -> Void = {}
}

struct ContentOverflowMenu<Actions: View>: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    let side: CGFloat
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        Menu(content: actions) {
            if let image = menuImage { Image(nsImage: image).accessibilityLabel(name) }
            else { Text("更多").accessibilityLabel(name) }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(width: side, height: side)
        .help(name)
    }

    // The native borderless menu uses its image size for the actual button;
    // SwiftUI padding alone leaves only the small glyph responsive.
    private var menuImage: NSImage? {
        guard let symbol = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil) else { return nil }
        let ink = scheme == .light ? NSColor.black : NSColor.white
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            let glyph = NSRect(origin: NSPoint(x: bounds.midX - symbol.size.width / 2,
                                               y: bounds.midY - symbol.size.height / 2), size: symbol.size)
            symbol.draw(in: glyph)
            // A borderless AppKit menu can inherit the window's appearance
            // even when the current piece of artwork needs the opposite ink.
            ink.setFill()
            bounds.fill(using: .sourceIn)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = name
        return image
    }
}

private struct DetailFocusContextKey: EnvironmentKey {
    static let defaultValue = DetailFocusContext()
}

extension EnvironmentValues {
    var detailFocusContext: DetailFocusContext {
        get { self[DetailFocusContextKey.self] }
        set { self[DetailFocusContextKey.self] = newValue }
    }
}

/// The same control owns its provenance and keyboard focus. Stable IDs survive
/// catalog insertions; a network response never chooses or scrolls to a card.
struct DetailEntryButton<Label: View>: View {
    enum Appearance { case card, action }

    // Only the fallback activation path uses the model. The caller supplies
    // the current item and label, including same-ID metadata changes.
    let model: ApplicationModel
    let item: MediaItem
    let kind: String
    var showsSeries = false
    var beforeOpen: (() -> Void)? = nil
    var focusChanged: ((Bool) -> Void)? = nil
    var accessibilityName: String? = nil
    var accessibilityID: String? = nil
    var keyboardFocusRequest: LibraryKeyboardFocusRequest? = nil
    var consumeKeyboardFocus: ((UUID) -> Bool)? = nil
    var keyboardMove: ((MoveCommandDirection) -> Void)? = nil
    var activationAllowed = true
    var appearance: Appearance = .card
    @ViewBuilder var label: Label
    @Environment(\.detailInteractionActions) private var actions
    @FocusState private var focused: Bool

    private var sourceID: String { DetailSourceKey(kind: kind, itemID: item.id).id }

    var body: some View {
        let sourceID = self.sourceID
        let request = keyboardFocusRequest?.itemID == item.id ? keyboardFocusRequest?.id : nil
        styledButton
            .accessibilityLabel(accessibilityName ?? "查看 \(BrowsePresentation.detailName(item)) 详情")
            .accessibilityValue(accessibilityName == nil ? BrowsePresentation.accessibilityStatus(item) : "")
            .accessibilityIdentifier(accessibilityID ?? "detail-entry-\(sourceID)")
            .focusable()
            .focused($focused)
            .detailSource(id: sourceID)
            .modifier(DetailEntryKeyboard(sourceID: sourceID, library: kind == "library",
                focused: $focused, focusChanged: focusChanged, request: request,
                consume: consumeKeyboardFocus, keyboardMove: keyboardMove,
                activationAllowed: activationAllowed, activate: activate))
    }

    @ViewBuilder private var styledButton: some View {
        let button = Button(action: activate) { label }
        switch appearance {
        case .card:
            button.buttonStyle(SeatPressButtonStyle())
        case .action:
            button.buttonStyle(DetailSecondaryButtonStyle()).fixedSize()
        }
    }

    private func activate() {
        guard activationAllowed else { return }
        beforeOpen?()
        if showsSeries {
            if let action = actions.showSeries { action(item, sourceID, focused) }
            else { model.showSeries(for: item) }
        } else {
            if let action = actions.open { action(item, sourceID, focused) }
            else { model.showDetail(item) }
        }
    }
}

/// Covering a page suspends keyboard input. Limit that environment read to
/// the handlers, keeping the card, accessibility label and source anchor intact.
private struct DetailEntryKeyboard: ViewModifier {
    let sourceID: String
    let library: Bool
    let focused: FocusState<Bool>.Binding
    let focusChanged: ((Bool) -> Void)?
    let request: UUID?
    let consume: ((UUID) -> Bool)?
    let keyboardMove: ((MoveCommandDirection) -> Void)?
    let activationAllowed: Bool
    let activate: () -> Void
    @Environment(\.detailFocusContext) private var focusContext
    @Environment(\.isEnabled) private var isEnabled
    @State private var pendingKeySource: String?

    func body(content: Content) -> some View {
        let returnID = focusContext.request?.sourceID == sourceID ? focusContext.request?.id : nil
        let control = content
            .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                guard focused.wrappedValue, isEnabled, activationAllowed else { return .ignored }
                // AppKit can deliver Return while SwiftUI is updating its focus
                // graph. Publish navigation only after that update has settled.
                pendingKeySource = sourceID
                return .handled
            }
            .onChange(of: pendingKeySource) { _, target in
                guard let target else { return }
                pendingKeySource = nil
                guard focused.wrappedValue, isEnabled, target == sourceID else { return }
                activate()
            }
            .onChange(of: focused.wrappedValue) { _, value in
                focusChanged?(value)
                if value { focusContext.cancel() }
            }
            .task(id: returnID) {
                guard returnID != nil, isEnabled else { return }
                let responder = NSApp.keyWindow?.firstResponder
                // A user who focused another control during restoration takes precedence.
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, isEnabled, NSApp.keyWindow?.firstResponder === responder else { return }
                if focusContext.consume(sourceID) { focused.wrappedValue = true }
            }
        // Choose by permanent source, not by whether a handler is temporarily
        // suspended. Replacing this branch would also replace the poster.
        if library {
            control.onMoveCommand(perform: moveCommand)
                .task(id: request) {
                    guard let request, !Task.isCancelled, isEnabled else { return }
                    if consume?(request) == true { focused.wrappedValue = true }
                }
        } else {
            control
        }
    }

    private var moveCommand: ((MoveCommandDirection) -> Void)? {
        guard let keyboardMove else { return nil }
        return { direction in
            guard focused.wrappedValue, isEnabled else { return }
            keyboardMove(direction)
        }
    }
}

/// No delayed action: pressing only changes presentation, while Button owns
/// activation, disabled semantics, keyboard operation and cancellation.
struct SeatPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

struct SeatSidebarToggle: View {
    let collapsed: Bool
    let toggle: () -> Void

    private var title: String { collapsed ? "显示侧边栏" : "隐藏侧边栏" }

    var body: some View {
        Button(action: toggle) {
            Label(title, systemImage: "sidebar.leading").navigationIconLabel()
        }
        .navigationIconButton()
        .accessibilityLabel(title)
        .accessibilityIdentifier("sidebar-toggle")
        .help(title + "（⌃⌘S）")
        .background(SeatSidebarGeometry(id: "sidebar-toggle"))
        .frame(width: 36, height: 36)
    }
}

struct NavigationLayoutKey: PreferenceKey {
    static var defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        guard [next.minX, next.minY, next.width, next.height].allSatisfy(\.isFinite),
              next.width > 0, next.height > 0 else { return }
        // Backgrounds and overlays that do not report layout contribute the
        // default value; they must not erase the real window viewport.
        value = next
    }
}
