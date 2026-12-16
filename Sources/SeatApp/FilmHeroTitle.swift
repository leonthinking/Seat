import SwiftUI
import SeatCore

/// Both surfaces request the same rendition within the same access grant.
/// A mounted slide can retain its title while moving out, but cannot start
/// a download on behalf of a hidden or preloaded recommendation.
struct FilmLogoHost<Content: View>: View {
    @ObservedObject var model: ApplicationModel
    let item: MediaItem
    let hasBackdrop: Bool
    var active = true
    @ViewBuilder let content: (PosterCache.Entry?) -> Content
    @State private var loaded: (key: String, entry: PosterCache.Entry)?
    @State private var requesting: String?

    private var key: String? {
        guard hasBackdrop, model.canBrowseCurrentMedia, !item.artworkSources(for: .logo).isEmpty else { return nil }
        if item.type == "Episode", EpisodeDisplay.distinctTitle(item, number: EpisodeDisplay.number(item)) == nil {
            return nil
        }
        return MediaPoster.requestKey(model: model, item: item, role: .logo,
            requestWidth: MediaArtworkRole.logo.maximumWidth,
            libraryID: String(reflecting: [model.selectedLibraryID, model.windowArtworkRevision.uuidString]))
    }

    var body: some View {
        let identity = key
        // Resolve a warm title before the first frame, before .task executes.
        let visible = identity.flatMap { id -> PosterCache.Entry? in
            if loaded?.key == id { return loaded?.entry }
            guard active, let connection = model.connection else { return nil }
            return PosterCache.shared.cachedLogo(key: id, connection: connection, sources: item.artworkSources(for: .logo))
        }
        // Keep the existing request subscribed across the navigation frame
        // before the matching detail joins. Never start one for a hidden slide.
        let handingOff = requesting != nil && requesting == identity && model.detailFromHero
            && model.detail?.id == item.id && model.detail?.artworkSources(for: .logo) == item.artworkSources(for: .logo)
        content(visible)
            .task(id: active || handingOff ? identity : nil) {
                guard active, let identity, !Task.isCancelled, identity == key, let connection = model.connection else { return }
                let entry: PosterCache.Entry
                if let visible { entry = visible }
                else {
                    guard let client = try? model.client(for: connection) else { return }
                    requesting = identity
                    defer { if requesting == identity { requesting = nil } }
                    guard let result = await PosterCache.shared.loadLogo(key: identity, sources: item.artworkSources(for: .logo),
                                                                       client: client),
                          !Task.isCancelled, identity == key else { return }
                    entry = result
                }
                PosterCache.shared.rememberVisibleLogo(entry, key: identity, connection: connection)
                loaded = (identity, entry)
            }
    }
}

struct FilmHeroTitle: View {
    let name: String
    let width: CGFloat
    let logo: PosterCache.Entry?
    let isLight: Bool
    let isDetail: Bool
    var reportsFrame = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Keep the real title's wrapping and the logo slot even before the
        // full item metadata arrives. Only the ink changes when a logo loads.
        ZStack(alignment: .bottomLeading) {
            Text(name)
                .font(.system(size: width < 800 ? 36 : 48, weight: .bold))
                .lineLimit(isDetail ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .opacity(logo == nil ? 1 : 0)
                .allowsHitTesting(isDetail && logo == nil)
            if let logo {
                let ink = logo.logoInk
                let edge: Color = ink?.isLight == true ? .black : .white
                let outline: Color = ink?.requiresOutline == true || ink?.isLight == isLight ? edge : .clear
                // Middle tones need a solid edge before the soft halo.
                let stroke: Color = ink?.requiresOutline == true ? edge : .clear
                Image(nsImage: logo.image).resizable().interpolation(.high).scaledToFit()
                    .shadow(color: stroke, radius: 0.2, x: 1.5)
                    .shadow(color: stroke, radius: 0.2, x: -1.5)
                    .shadow(color: stroke, radius: 0.2, y: 1.5)
                    .shadow(color: stroke, radius: 0.2, y: -1.5)
                    .shadow(color: outline, radius: 1)
                    .shadow(color: outline, radius: 2)
                    .shadow(color: outline.opacity(0.65), radius: 3)
                    .frame(width: min(width * 0.52, 280), height: 62, alignment: .bottomLeading)
                    .background {
                        if reportsFrame { SeatSidebarGeometry(id: isDetail ? "detail-hero-logo" : "home-hero-logo") }
                    }
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .frame(minHeight: 62, alignment: .bottomLeading)
        .animation(!reduceMotion && logo != nil ? .timingCurve(SeatMotion.posterCurve, duration: 0.22) : nil,
                   value: logo != nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(.isHeader)
    }
}
