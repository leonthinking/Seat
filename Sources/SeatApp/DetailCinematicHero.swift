import AppKit
import SwiftUI

/// The two headers reveal different amounts of one top-centred picture.
/// Include the home minimum in the canvas for short or narrow panes.
@MainActor
struct FilmHeroLayout {
    let homeHeight: CGFloat
    let detailHeight: CGFloat
    var canvasHeight: CGFloat { max(homeHeight, detailHeight) }

    init(viewport: CGSize) {
        homeHeight = HomeHeroCarousel.height(for: viewport)
        detailHeight = min(viewport.width * 9 / 16, viewport.height * 0.83)
    }
}

struct FilmHeroImage: View {
    let image: NSImage
    let size: CGSize
    let canvasHeight: CGFloat

    var body: some View {
        Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            .frame(width: size.width, height: canvasHeight, alignment: .top)
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipped()
    }
}

/// Use the actual text bounds, including a wrapped title, action feedback
/// and an expanded synopsis. No layout state needs updating during a resize.
private struct HeroCopyBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct DetailCinematicHero<Content: View>: View {
    let image: NSImage?
    var upgrade: DetailArtworkUpgrade?
    let viewport: CGSize
    let inset: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        let layout = FilmHeroLayout(viewport: viewport)
        let imageHeight = layout.detailHeight
        let bottomFade = min(94, max(46, imageHeight * 0.105))
        VStack(spacing: 0) {
            Spacer(minLength: max(SeatSidebarMetrics.titlebarHeight, imageHeight * 0.62))
            content()
                .frame(maxWidth: 800, alignment: .leading)
                .anchorPreference(key: HeroCopyBounds.self, value: .bounds) { $0 }
                .padding(.horizontal, inset)
                .padding(.bottom, bottomFade + 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: imageHeight, alignment: .bottom)
        .frame(maxWidth: .infinity)
        .backgroundPreferenceValue(HeroCopyBounds.self, alignment: .top) { anchor in
            GeometryReader { geometry in
                if let image, let anchor {
                    let size = CGSize(width: geometry.size.width, height: imageHeight)
                    ZStack {
                        if let upgrade {
                            FilmHeroImage(image: upgrade.image, size: size, canvasHeight: layout.canvasHeight)
                        }
                        FilmHeroImage(image: image, size: size, canvasHeight: layout.canvasHeight)
                            .opacity(upgrade?.progress ?? 1)
                    }
                    .mask { focusMask(size: size, copy: geometry[anchor]) }
                }
            }
            .accessibilityHidden(true).allowsHitTesting(false)
        }
        .background(SeatSidebarGeometry(id: "detail-cinematic-hero"))
    }

    /// Let the same readable colour field as Home show through behind the
    /// copy. Retain the original light on subjects to the right for longer.
    private func focusMask(size: CGSize, copy: CGRect) -> some View {
        let height = max(1, size.height)
        let top = min(1, max(0, copy.minY / height))
        let right = min(1, max(0, copy.maxX / max(1, size.width)))
        return ZStack {
            LinearGradient(stops: [
                .init(color: .white, location: max(0, top - 0.13)),
                .init(color: .clear, location: top)
            ], startPoint: .top, endPoint: .bottom)
            // Avoid revealing a sliver of sharp picture in the trailing inset
            // when the copy occupies the full width of a compact window.
            if copy.maxX + inset < size.width {
                LinearGradient(stops: [
                    .init(color: .clear, location: right),
                    .init(color: .white, location: min(1, right + 0.25))
                ], startPoint: .leading, endPoint: .trailing)
                .opacity(min(1, (size.width - copy.maxX - inset) / (size.width * 0.25)))
            }
        }
        .mask {
            LinearGradient(stops: [
                .init(color: .white, location: 0.52),
                .init(color: .white.opacity(0.84), location: 0.72),
                .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
    }
}
