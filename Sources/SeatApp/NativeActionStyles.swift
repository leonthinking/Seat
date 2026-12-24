import SwiftUI

/// Feedback belongs to each label, so hovering one control in a shared
/// capsule never highlights its neighbours or changes their hit areas.
struct SeatInsetButtonStyle: ButtonStyle {
    let policy: SeatMaterialPolicy
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .modifier(InsetFeedback(policy: policy, pressed: configuration.isPressed, enabled: isEnabled))
            .opacity(isEnabled ? 1 : 0.45)
    }

    private struct InsetFeedback: ViewModifier {
        let policy: SeatMaterialPolicy
        let pressed: Bool
        let enabled: Bool
        @State private var hovered = false

        func body(content: Content) -> some View {
            let active = enabled && (pressed || hovered)
            return content
                .background {
                    Capsule().inset(by: 2)
                        .fill(.primary.opacity(pressed ? 0.15 : 0.09))
                        .overlay {
                            Capsule().inset(by: 2).stroke(.primary.opacity(policy.emphasizesBoundary ? 1 : (pressed ? 0.28 : 0)), lineWidth: 1)
                        }
                        .scaleEffect(pressed && policy.allowsAnimation ? 0.93 : 1)
                        .opacity(active ? 1 : 0)
                        .animation(policy.allowsAnimation ? .easeOut(duration: 0.10) : nil, value: pressed)
                        .animation(policy.allowsAnimation ? .easeOut(duration: 0.12) : nil, value: active)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                .onHover { hovered = $0 }
        }
    }
}

/// The play action is the only independent lens in the video dock. Keep the
/// label's explicit size instead of adding a system bezel's layout insets.
struct SeatPlayButtonStyle: ButtonStyle {
    let policy: SeatMaterialPolicy
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        let button = configuration.label
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : 0.45)
        if #available(macOS 26, *), policy.allowsInteractiveGlass {
            button.glassEffect(.regular.tint(.white).interactive(isEnabled), in: Circle())
        } else {
            button.background(configuration.isPressed ? SeatChrome.accent : Color.white, in: Circle())
        }
    }
}

extension View {
    @ViewBuilder
    func navigationControlSize() -> some View {
        if #available(macOS 26, *) { controlSize(.extraLarge) }
        else { controlSize(.large) }
    }

    @ViewBuilder
    func seatGlassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }

    /// Let the native button own its label, press state, focus and glass.
    @ViewBuilder
    func navigationButton() -> some View {
        if #available(macOS 26, *) {
            buttonStyle(.glass).controlSize(.extraLarge)
        } else {
            buttonStyle(.bordered).controlSize(.large)
        }
    }

    // The native circular bezel takes its diameter from its label. Give
    // short symbols such as an ellipsis the same space as the sidebar icon.
    func navigationIconLabel() -> some View {
        foregroundStyle(Color(nsColor: .textColor))
            .frame(width: 16, height: 16)
    }

    func navigationIconButton() -> some View {
        labelStyle(.iconOnly)
            .navigationButton()
            .buttonBorderShape(.circle)
            .frame(width: 36, height: 36)
    }
}

/// Keep the play label and its symbol legible even when window compositing
/// cannot supply the glass material (screen sharing and offscreen rendering).
struct DetailPlayButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @Environment(\.detailArtworkAppearance) private var artwork

    func makeBody(configuration: Configuration) -> some View {
        let large = size == .large
        let dark = Color(red: 0.055, green: 0.095, blue: 0.10)
        return configuration.label
            .font(.system(size: large ? 14 : 13, weight: .semibold))
            .foregroundStyle(artwork.isLight ? Color.white : dark)
            .padding(.horizontal, large ? 18 : 14)
            .frame(minHeight: large ? 36 : 30)
            .background(artwork.isLight ? dark : SeatStyle.accent, in: Capsule())
            .contentShape(Capsule())
            .opacity(!enabled ? 0.55 : configuration.isPressed ? 0.81 : 1)
    }
}

/// The secondary controls sit on the same contrast-protected field as the
/// title. Keep their ink independent of the system window's active state.
struct DetailSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.detailArtworkAppearance) private var artwork
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let ink = artwork.isLight ? Color.black : Color.white
        let opaque = reduceTransparency || contrast == .increased
        let fill = opaque ? (artwork.isLight ? Color.white : SeatChrome.navigation)
                          : Color.white.opacity(artwork.isLight ? 0.38 : 0.11)
        let shape = Capsule(style: .circular)
        return configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(ink)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(ink.opacity(configuration.isPressed ? 0.18 : hovered && enabled ? 0.09 : 0), in: shape)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(ink.opacity(opaque ? 0.65 : 0.14)))
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.55)
            .onHover { hovered = $0 }
    }
}
