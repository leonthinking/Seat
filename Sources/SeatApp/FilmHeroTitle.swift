import SwiftUI
import SeatCore

/// Keep layout, hit targets and accessibility inside their original views.
/// A single noninteractive title travels between the two measured baselines.
struct FilmHeroLink {
    let itemID: String
    let displayingDetail: Bool
}

extension EnvironmentValues {
    @Entry var filmHeroLink: FilmHeroLink?
    @Entry var heroAtHome = false
}

struct FilmHeroBounds: PreferenceKey {
    struct Title {
        let itemID: String
        let title: FilmHeroTitle
        let bounds: Anchor<CGRect>
    }

    struct Value {
        var home: Title?
        var detail: Title?
    }

    static var defaultValue: Value { Value() }
    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.home = next.home ?? value.home
        value.detail = next.detail ?? value.detail
    }
}

extension FilmHeroTitle {
    func movingTitle(for itemID: String, current: Bool = true) -> some View {
        modifier(FilmHeroMarker(itemID: itemID, title: self, current: current))
    }
}

private struct FilmHeroMarker: ViewModifier {
    @Environment(\.filmHeroLink) private var link
    let itemID: String
    let title: FilmHeroTitle
    let current: Bool

    func body(content: Content) -> some View {
        content
            .transaction { $0.animation = nil } body: {
                $0.opacity(current && link?.itemID == itemID ? 0 : 1)
            }
            .anchorPreference(key: FilmHeroBounds.self, value: .bounds) { bounds in
                guard current else { return FilmHeroBounds.defaultValue }
                let slot = FilmHeroBounds.Title(itemID: itemID, title: title, bounds: bounds)
                return title.isDetail ? .init(detail: slot) : .init(home: slot)
            }
    }
}

struct FilmHeroOverlay: View {
    let bounds: FilmHeroBounds.Value
    let link: FilmHeroLink?

    init(bounds: FilmHeroBounds.Value, link: FilmHeroLink?) {
        // The carousel moves its title anchor on every frame. Only resolve it
        // when travelling or recording the detail endpoint for a future Back.
        self.bounds = link == nil && bounds.detail == nil ? .init() : bounds
        self.link = link
    }

    // SwiftUI removes an outgoing preference at the start of Back. Remember
    // its layout, not the pixels, for the duration of this visit.
    private struct Heading: Equatable {
        let name: String
        let width: CGFloat
        let isLight: Bool
        let rect: CGRect
        weak var logo: PosterCache.Entry?

        init(_ title: FilmHeroTitle, rect: CGRect) {
            name = title.name
            width = title.width
            isLight = title.isLight
            self.rect = rect
            logo = title.logo
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.name == rhs.name && lhs.width == rhs.width && lhs.isLight == rhs.isLight
                && lhs.rect == rhs.rect && lhs.logo === rhs.logo
        }

        func matches(_ other: Heading) -> Bool {
            if let logo { return logo.source == other.logo?.source }
            // A higher-resolution image can reverse the title's contrast.
            // On Back, start with the ink still visible in Detail.
            return other.logo == nil && isLight == other.isLight && name == other.name && rect.size == other.rect.size
        }

        @MainActor func copy(detail: Bool) -> some View {
            FilmHeroTitle(name: name, width: width, logo: logo,
                          isLight: isLight, isDetail: detail, reportsFrame: false)
                .foregroundStyle(isLight ? Color.black.opacity(0.93) : .white)
                .frame(width: rect.width, height: rect.height, alignment: .bottomLeading)
        }
    }

    // Recording geometry must not issue another transaction in the middle
    // of a matched position animation.
    private final class LayoutMemory {
        var lastDetail: Heading?
    }
    @State private var memory = LayoutMemory()

    var body: some View {
        GeometryReader { proxy in
            let source = bounds.home.map { Heading($0.title, rect: proxy[$0.bounds]) }
            let live = bounds.detail.flatMap { $0.itemID == bounds.home?.itemID
                ? Heading($0.title, rect: proxy[$0.bounds]) : nil }
            // A revoked backdrop can replace the cinematic heading with a
            // compact one during entry. Never reuse a cached heading then.
            let active = link != nil && link?.itemID == bounds.home?.itemID
            let returning = active && link?.displayingDetail == false
            let destination = live ?? (returning ? memory.lastDetail : nil)
            // Keep the zero-position animation endpoint mounted on Home.
            StagedTitles(home: source, detail: active ? destination : nil,
                         animatableData: live == nil ? 0 : 1)
                .onChange(of: destination, initial: true) { _, value in memory.lastDetail = value }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // A wrapped or truncated headline cannot travel unchanged across the
    // metadata column. Slide each endpoint in its own measured text box,
    // finishing the first fade before revealing the other layout.
    private struct StagedTitles: View, Animatable {
        let home: Heading?
        let detail: Heading?
        var animatableData: Double

        var body: some View {
            if let home, let detail {
                if home.matches(detail) {
                    let dx = detail.rect.minX - home.rect.minX
                    let dy = detail.rect.maxY - home.rect.maxY
                    home.copy(detail: false)
                        .background(SeatSidebarGeometry(id: "moving-hero-title"))
                        .geometryGroup()
                        .position(x: home.rect.midX + dx * animatableData,
                                  y: home.rect.midY + dy * animatableData)
                        .transition(.identity)
                } else {
                    title(home, detail: false, progress: animatableData)
                    title(detail, detail: true, progress: 1 - animatableData)
                }
            }
        }

        private func title(_ heading: Heading, detail: Bool, progress: Double) -> some View {
            let fade = min(1, max(0, progress * 2))
            return heading.copy(detail: detail)
                .geometryGroup()
                .position(x: heading.rect.midX + 18 * fade, y: heading.rect.midY)
                .opacity(1 - fade)
                .transition(.identity)
        }
    }
}

/// Fade supporting copy before its layout crosses the other column. The
/// shared title stays in focus for the entire journey.
struct FilmHeroSupportingCopy: ViewModifier {
    @Environment(\.filmHeroLink) private var link
    @Environment(\.heroAtHome) private var atHome
    let detail: Bool
    var shieldsBanner = false

    private struct Fade: ViewModifier, Animatable {
        var animatableData: Double
        let shieldsBanner: Bool
        func body(content: Content) -> some View {
            // Split the trip into thirds. Leave only the title visible
            // while it crosses the old metadata and the new action stack.
            let visibility = min(1, max(0, animatableData * 3 - 2))
            content
                .geometryGroup()
                .offset(x: 18 * (1 - visibility))
                .opacity(visibility)
                // Hidden playback controls must not respond to a second
                // click. On return, the indicator still shields the banner.
                .allowsHitTesting(shieldsBanner || visibility > 0.1)
        }
    }

    func body(content: Content) -> some View {
        let visible = link == nil || (detail ? !atHome : link?.displayingDetail != true)
        content.modifier(Fade(animatableData: visible ? 1 : 0, shieldsBanner: shieldsBanner))
    }
}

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
    private struct LoadID: Equatable {
        let key: String
        let refresh: Int
    }
    @State private var requesting: LoadID?

    private var key: String? {
        guard hasBackdrop, model.canBrowseCurrentMedia, !item.artworkSources(for: .logo).isEmpty else { return nil }
        if item.type == "Episode", EpisodeDisplay.distinctTitle(item, number: EpisodeDisplay.number(item)) == nil {
            return nil
        }
        return MediaPoster.requestKey(model: model, item: item, role: .logo,
            requestWidth: MediaArtworkRole.logo.maximumWidth,
            libraryID: String(reflecting: [model.homeDisplayLibraryID, model.windowArtworkRevision.uuidString]))
    }

    var body: some View {
        let identity = key
        // Resolve a warm title before the first frame, before .task executes.
        let visible = identity.flatMap { id -> PosterCache.Entry? in
            if loaded?.key == id { return loaded?.entry }
            guard active, let connection = model.connection else { return nil }
            let sources = item.artworkSources(for: .logo)
            return PosterCache.shared.cachedLogo(key: id, connection: connection, sources: sources)
                ?? PosterCache.shared.displayedLogoPreview(key: id, connection: connection, sources: sources)
        }
        // Keep the existing request subscribed across the navigation frame
        // before the matching detail joins. Never start one for a hidden slide.
        let request = identity.map { LoadID(key: $0, refresh: model.manualArtworkRefresh) }
        let handingOff = requesting != nil && requesting == request && model.detailFromHero
            && model.detail?.id == item.id && model.detail?.artworkSources(for: .logo) == item.artworkSources(for: .logo)
        content(visible)
            .task(id: active || handingOff ? request : nil) {
                guard active, let request, let identity, !Task.isCancelled, identity == key, let connection = model.connection else { return }
                let entry: PosterCache.Entry
                if let visible, !visible.isPreview { entry = visible }
                else {
                    guard let client = try? model.client(for: connection) else { return }
                    requesting = request
                    defer { if requesting == request { requesting = nil } }
                    let sources = item.artworkSources(for: .logo)
                    let result: PosterCache.Entry?
                    if let store = model.continuingCache {
                        result = await PosterCache.shared.loadBrowseEntry(key: identity, sources: sources,
                            client: client, kind: .logo, requestWidth: MediaArtworkRole.logo.maximumWidth, store: store) { preview in
                                guard !Task.isCancelled, identity == key else { return }
                                PosterCache.shared.rememberVisibleLogo(preview, key: identity, connection: connection)
                                loaded = (identity, preview)
                            }
                    } else {
                        result = await PosterCache.shared.loadLogo(key: identity, sources: sources, client: client)
                    }
                    guard !Task.isCancelled, identity == key else { return }
                    guard let result else {
                        if loaded?.key == identity { loaded = nil }
                        return
                    }
                    entry = result
                }
                PosterCache.shared.rememberVisibleLogo(entry, key: identity, connection: connection)
                loaded = (identity, entry)
            }
    }
}

struct FilmHeroTitle: View {
    static func logoWidth(for width: CGFloat) -> CGFloat { min(width * 0.52, 280) }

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
                .textSelection(.disabled)
                .opacity(logo == nil ? 1 : 0)
            if let logo {
                Image(nsImage: logo.image).renderingMode(.original)
                    .resizable().interpolation(.high).scaledToFit()
                    .frame(width: Self.logoWidth(for: width), height: 62, alignment: .bottomLeading)
                    .background {
                        if reportsFrame { SeatSidebarGeometry(id: isDetail ? "detail-hero-logo" : "home-hero-logo") }
                    }
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .frame(minHeight: 62, alignment: .bottomLeading)
        .animation(!reduceMotion && logo != nil ? .timingCurve(SeatMotion.posterCurve, duration: 0.22) : nil,
                   value: logo != nil)
        // The banner owns the action. Neither the fallback text nor a
        // transparent wordmark is a separate keyboard or pointer target.
        .focusable(false)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(.isHeader)
    }
}
