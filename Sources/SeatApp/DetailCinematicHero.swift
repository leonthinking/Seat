import AppKit
import SwiftUI

/// The two headers reveal different amounts of one top-centred picture.
/// Extra home height extends the colour field without zooming either photo.
@MainActor
struct FilmHeroLayout {
    let homeHeight: CGFloat
    let detailHeight: CGFloat
    let canvasHeight: CGFloat
    var copyBottomInset: CGFloat { min(42, max(30, detailHeight * 0.05)) + 6 }

    init(viewport: CGSize) {
        homeHeight = HomeHeroCarousel.height(for: viewport)
        let landscapeHeight = viewport.width * 9 / 16
        detailHeight = min(landscapeHeight, viewport.height * 0.83)
        canvasHeight = max(440, detailHeight, min(homeHeight, landscapeHeight))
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

/// Measure the real title, action stack and synopsis for the proposed width.
/// A long title can use the full pane without duplicating interactive views
/// or remounting the synopsis when the sidebar changes the available width.
struct DetailHeroColumns: Layout {
    enum Controls: CGFloat, CaseIterable {
        case film = 280
        case episodic = 356  // Season, episode range, resume time and the episode picker.
        case versions = 400  // Two 194 pt version cards and the 8 pt gap.
    }

    let controls: Controls
    let expandedOverview: Bool

    struct Frames {
        let title, actions, summary: CGRect
        var height: CGFloat { max(actions.maxY, summary.maxY) }

        init(width: CGFloat, controls: Controls, expandedOverview: Bool,
             measure: (Int, CGFloat) -> CGFloat) {
            let gap: CGFloat = 30
            let leading = controls.rawValue
            let trailing = width - leading - gap
            let spacing: CGFloat = 10
            let titleHeight = trailing >= 408 ? measure(0, leading) : CGFloat.infinity
            if titleHeight <= 144 {
                let actionHeight = measure(1, leading)
                let copyHeight = measure(2, trailing)
                let stackHeight = titleHeight + spacing + actionHeight
                let offset = expandedOverview ? 0 : max(0, copyHeight - stackHeight)
                title = CGRect(x: 0, y: offset, width: leading, height: titleHeight)
                actions = CGRect(x: 0, y: title.maxY + spacing, width: leading, height: actionHeight)
                summary = CGRect(x: leading + gap, y: expandedOverview ? 0 : max(0, stackHeight - copyHeight),
                                 width: trailing, height: copyHeight)
            } else {
                title = CGRect(x: 0, y: 0, width: width, height: measure(0, width))
                actions = CGRect(x: 0, y: title.maxY + spacing, width: width, height: measure(1, width))
                summary = CGRect(x: 0, y: actions.maxY + spacing, width: width, height: measure(2, width))
            }
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> Frames {
        Frames(width: width, controls: controls, expandedOverview: expandedOverview) { index, column in
            subviews[index].sizeThatFits(ProposedViewSize(width: column, height: nil)).height
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = min(proposal.width ?? 1120, 1120)
        return CGSize(width: width, height: frames(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = frames(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, [result.title, result.actions, result.summary]) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(width: frame.width, height: nil))
        }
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
    var lightFieldDuringToneChange: Bool?
    let viewport: CGSize
    let inset: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        let layout = FilmHeroLayout(viewport: viewport)
        let imageHeight = layout.detailHeight
        VStack(spacing: 0) {
            Spacer(minLength: max(SeatSidebarMetrics.titlebarHeight, imageHeight * 0.62))
            content()
                .anchorPreference(key: HeroCopyBounds.self, value: .bounds) { $0 }
                .padding(.horizontal, inset)
                .padding(.bottom, layout.copyBottomInset)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: imageHeight, alignment: .bottom)
        .frame(maxWidth: .infinity)
        .backgroundPreferenceValue(HeroCopyBounds.self, alignment: .top) { anchor in
            GeometryReader { geometry in
                if let image, let anchor {
                    let size = CGSize(width: geometry.size.width, height: imageHeight)
                    if let upgrade, let lightField = lightFieldDuringToneChange {
                        // Only plain text can change polarity. Protect the incoming
                        // ink over the outgoing field until the new field takes
                        // over. Fade out before the next section, even if the
                        // synopsis has expanded past the image.
                        let copy = geometry[anchor]
                        let height = max(1, geometry.size.height)
                        let top = copy.minY / height
                        let tint = lightField ? Color.white : Color.black
                        LinearGradient(stops: [
                            .init(color: .clear, location: max(0, top - 0.28)),
                            .init(color: tint, location: top),
                            .init(color: tint, location: copy.maxY / height),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                        .opacity((lightField ? 0.63 : 0.78) * (1 - upgrade.progress))
                    }
                    ZStack {
                        if let upgrade {
                            FilmHeroImage(image: upgrade.image, size: size, canvasHeight: layout.canvasHeight)
                        }
                        FilmHeroImage(image: image, size: size, canvasHeight: layout.canvasHeight)
                            .opacity(upgrade?.progress ?? 1)
                    }
                    .mask { focusMask(size: size, headerHeight: geometry.size.height, copy: geometry[anchor]) }
                }
            }
            .accessibilityHidden(true).allowsHitTesting(false)
        }
        .background(SeatSidebarGeometry(id: "detail-cinematic-hero"))
    }

    /// Let the same readable colour field as Home show through behind the
    /// copy. Retain the original light on subjects to the right for longer.
    private func focusMask(size: CGSize, headerHeight: CGFloat, copy: CGRect) -> some View {
        let height = max(1, size.height)
        let top = min(1, max(0, copy.minY / height))
        // A wrapped title can make the header taller than its image. Keep
        // the first third of the full header clear of the reading gradient.
        let subject = max(0.38, headerHeight * 0.35 / height)
        let feather = min(top, min(0.28, max(0.13, top - subject)))
        let right = min(1, max(0, copy.maxX / max(1, size.width)))
        return ZStack {
            LinearGradient(stops: [
                .init(color: .white, location: top - feather),
                .init(color: .white.opacity(0.87), location: top - feather * 0.78),
                .init(color: .white.opacity(0.13), location: top - feather * 0.22),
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
