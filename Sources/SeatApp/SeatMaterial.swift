import AppKit
import SwiftUI

/// Floating navigation and playback controls share the same readability policy.
struct SeatMaterialPolicy: Equatable {
    enum Surface: Equatable { case liquidGlass, material, opaque }

    let surface: Surface
    let allowsAnimation: Bool
    let emphasizesBoundary: Bool
    var allowsInteractiveGlass: Bool { surface == .liquidGlass && allowsAnimation }

    init(supportsLiquidGlass: Bool, reduceTransparency: Bool, increasedContrast: Bool, reduceMotion: Bool) {
        surface = reduceTransparency || increasedContrast ? .opaque : (supportsLiquidGlass ? .liquidGlass : .material)
        allowsAnimation = !reduceMotion
        emphasizesBoundary = increasedContrast
    }
}

extension EnvironmentValues {
    var seatMaterialPolicy: SeatMaterialPolicy {
        let supported: Bool
        if #available(macOS 26, *) { supported = true } else { supported = false }
        return SeatMaterialPolicy(supportsLiquidGlass: supported, reduceTransparency: accessibilityReduceTransparency,
                                  increasedContrast: colorSchemeContrast == .increased, reduceMotion: accessibilityReduceMotion)
    }
}

private struct PlaybackControlGlass: ViewModifier {
    @Environment(\.seatMaterialPolicy) private var systemPolicy
    let cornerRadius: CGFloat
    let policyOverride: SeatMaterialPolicy?

    private var policy: SeatMaterialPolicy { policyOverride ?? systemPolicy }

    func body(content: Content) -> some View {
        surface(content)
            .transaction { transaction in
                if !policy.allowsAnimation {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
    }

    @ViewBuilder private func surface(_ content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if policy.surface == .opaque {
            content.background(SeatChrome.raised, in: shape)
                .overlay {
                    if policy.emphasizesBoundary {
                        shape.strokeBorder(Color.primary.opacity(0.65), lineWidth: 1)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        } else if #available(macOS 26, *), policy.surface == .liquidGlass {
            // Keep the dimming beneath the glass so its highlights stay intact.
            content.glassEffect(.clear, in: shape)
                .background(.black.opacity(0.64), in: shape)
        } else {
            content.background(.black.opacity(0.25), in: shape)
                .background(.regularMaterial, in: shape)
        }
    }
}

extension View {
    func playbackControlGlass(cornerRadius: CGFloat, policyOverride: SeatMaterialPolicy? = nil) -> some View {
        modifier(PlaybackControlGlass(cornerRadius: cornerRadius, policyOverride: policyOverride))
    }

    func seatSurface(role: SeatSurfaceRole, cornerRadius: CGFloat = 12,
                        policyOverride: SeatSurfacePolicy? = nil) -> some View {
        modifier(SeatSurface(role: role, cornerRadius: cornerRadius, policyOverride: policyOverride))
    }
}

/// Large navigation surfaces use the root's low-frequency artwork rather than
/// another live blur. Compact controls add a public material under a bounded
/// tint, keeping labels readable even on a completely white hero.
private struct SeatSurface: ViewModifier {
    let role: SeatSurfaceRole
    let cornerRadius: CGFloat
    let policyOverride: SeatSurfacePolicy?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.controlActiveState) private var activeState

    private var policy: SeatSurfacePolicy {
        policyOverride ?? SeatSurfacePolicy(reduceTransparency: reduceTransparency,
                                               increasedContrast: contrast == .increased,
                                               reduceMotion: reduceMotion, isActive: activeState != .inactive)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                ZStack {
                    if role == .navigation, !policy.isOpaque {
                        // The shared image is brightest near the titlebar. Back
                        // the sidebar's white rows locally and follow the image's fade.
                        LinearGradient(stops: [
                            .init(color: .black.opacity(0.70), location: 0),
                            .init(color: .black.opacity(0.55), location: 0.36),
                            .init(color: .clear, location: 0.82)
                        ], startPoint: .top, endPoint: .bottom)
                    }
                    if role != .navigation, !policy.isOpaque {
                        shape.fill(.ultraThinMaterial)
                    }
                    shape.fill((role == .navigation ? SeatChrome.navigation : SeatChrome.raised)
                        .opacity(policy.tintOpacity(for: role)))
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
            .overlay(alignment: .trailing) {
                if role == .navigation {
                    Rectangle().fill(Color.white.opacity(policy.edgeOpacity(for: role))).frame(width: 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                } else {
                    shape.strokeBorder(Color.white.opacity(policy.edgeOpacity(for: role)), lineWidth: 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .transaction { transaction in
                if !policy.allowsAnimation {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
    }
}
