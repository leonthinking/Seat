import SwiftUI

/// A visible toolbar needs an item for AppKit to use its unified height.
/// The spacer leaves all actions in the overlay that tracks the split view.
struct WindowToolbarAlignment: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content
                .toolbar { ToolbarSpacer(.flexible) }
                .toolbarVisibility(.visible, for: .windowToolbar)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}

/// The material never receives events. Each button or text field keeps
/// its own native focus, hit testing, keyboard handling and accessibility.
struct ToolbarCapsuleBackground: ViewModifier {
    func body(content: Content) -> some View {
        content.background {
            Group {
                if #available(macOS 26, *) {
                    Capsule().fill(.clear).glassEffect(.regular, in: Capsule())
                } else {
                    Capsule().fill(.regularMaterial)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Keep adjacent actions on one surface even as a history direction appears
/// or disappears. Only the individual buttons highlight when pressed.
struct ToolbarIconGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .fixedSize()
            .modifier(ToolbarCapsuleBackground())
    }
}
