import SwiftUI

/// Feather the title's backing toward the neighbouring glass controls and
/// the top of the poster, preserving the picture outside the text itself.
struct ToolbarTitleBacking: View {
    let tint: Color

    var body: some View {
        GeometryReader { geometry in
            let inset = min(0.5, 10 / max(1, geometry.size.width))
            let fill = tint.opacity(0.96)
            LinearGradient(stops: [
                .init(color: fill.opacity(0), location: 0.06),
                .init(color: fill, location: 0.25),
                .init(color: fill, location: 0.75),
                .init(color: fill.opacity(0), location: 0.94)
            ], startPoint: .top, endPoint: .bottom)
            .mask {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .white, location: inset),
                    .init(color: .white, location: 1 - inset),
                    .init(color: .clear, location: 1)
                ], startPoint: .leading, endPoint: .trailing)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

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
