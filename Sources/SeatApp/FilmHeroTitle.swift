import SwiftUI
import SeatCore

/// Keep layout, hit targets and accessibility inside their original views.
/// Each shared field travels once between its measured endpoints.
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

    struct Label {
        let itemID: String
        let text: String
        let expanded: Bool
        let bounds: Anchor<CGRect>
    }

    struct Value {
        var home: Title?
        var detail: Title?
        var homeFields: [FilmHeroCopyField: Label] = [:]
        var detailFields: [FilmHeroCopyField: Label] = [:]
    }

    static var defaultValue: Value { Value() }
    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.home = next.home ?? value.home
        value.detail = next.detail ?? value.detail
        value.homeFields.merge(next.homeFields) { _, latest in latest }
        value.detailFields.merge(next.detailFields) { _, latest in latest }
    }
}

enum FilmHeroCopyField: String, CaseIterable {
    case rating, year, kind, duration, overview
}

/// The media kind is common to both pages. Genres and age ratings are
/// detail-only, and must never be matched to the kind by position.
struct FilmHeroMetadata: View {
    let item: MediaItem
    let isLight: Bool
    let detail: Bool
    var current = true

    var body: some View {
        HStack(spacing: 12) {
            if let rating = item.communityRating {
                label(.rating, rating.formatted(.number.precision(.fractionLength(1))))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("评分 \(rating.formatted())")
            }
            if let year = MediaDetailInformation.year(item) { label(.year, year) }
            label(.kind, item.type == "Series" ? "剧集" : item.type == "Episode" ? "单集" : "影片")
            if let duration = MediaDetailInformation.duration(item) { label(.duration, duration) }
        }
    }

    private func label(_ field: FilmHeroCopyField, _ text: String) -> some View {
        FilmHeroText(field: field, text: text, isLight: isLight)
            .movingField(field, text: text, for: item.id, detail: detail, current: current)
    }
}

// When a new rendition reverses contrast, a uniform gray midpoint would
// disappear against the dissolving backdrop. Move a narrow blend across
// the existing glyphs so most of the ink retains its original contrast.
private func heroInk(_ home: Color, _ detail: Color, progress: CGFloat) -> AnyShapeStyle {
    if home == detail || progress <= 0.3 { return AnyShapeStyle(home) }
    if progress >= 0.7 { return AnyShapeStyle(detail) }
    let edge = (progress - 0.3) / 0.4 * 1.08
    return AnyShapeStyle(LinearGradient(stops: [
        .init(color: detail, location: max(0, edge - 0.08)),
        .init(color: home, location: min(1, edge))
    ], startPoint: .leading, endPoint: .trailing))
}

struct FilmHeroText: View {
    let field: FilmHeroCopyField
    let text: String
    let isLight: Bool
    var progress: CGFloat = 0
    var expanded = false
    var detailLight: Bool?
    var changingValue = false

    private func ink(light: Color, dark: Color) -> AnyShapeStyle {
        heroInk(isLight ? light : dark, (detailLight ?? isLight) ? light : dark, progress: progress)
    }

    // Only replace the differing digits at minimum opacity. Never show
    // intermediate runtimes or superimpose two different numbers.
    private var valueOpacity: Double { changingValue ? min(1, abs(progress - 0.5) * 5) : 1 }

    var body: some View {
        if field == .overview {
            Text(text)
                .font(.system(size: 14 - progress)).lineSpacing(4 + 2 * progress)
                .lineLimit(expanded ? nil : 3)
                .fixedSize(horizontal: false, vertical: expanded)
                .foregroundStyle(ink(light: .black.opacity(0.93 - progress * 0.08),
                                     dark: .white.opacity(1 - progress * 0.07)))
                .opacity(valueOpacity)
        } else {
            HStack(spacing: 5) {
                if field == .rating {
                    Image(systemName: "star.fill")
                        .foregroundStyle(ink(light: Color(red: 0.58, green: 0.32, blue: 0), dark: .yellow))
                    Text(text).bold().opacity(valueOpacity)
                } else if field == .duration, changingValue, text.hasSuffix(" 分钟") {
                    HStack(spacing: 0) {
                        Text(String(text.dropLast(" 分钟".count))).opacity(valueOpacity)
                        Text(" 分钟").fixedSize()
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    Text(text).opacity(valueOpacity)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(ink(light: .black.opacity(0.93), dark: .white))
        }
    }
}

extension View {
    func movingField(_ field: FilmHeroCopyField, text: String, for itemID: String, detail: Bool,
                     current: Bool, expanded: Bool = false) -> some View {
        modifier(FilmHeroMarker(itemID: itemID, current: current) { bounds in
            let slot = FilmHeroBounds.Label(itemID: itemID, text: text, expanded: expanded, bounds: bounds)
            return detail ? .init(detailFields: [field: slot]) : .init(homeFields: [field: slot])
        })
    }
}

extension FilmHeroTitle {
    func movingTitle(for itemID: String, current: Bool = true) -> some View {
        modifier(FilmHeroMarker(itemID: itemID, current: current) { bounds in
            let slot = FilmHeroBounds.Title(itemID: itemID, title: self, bounds: bounds)
            return isDetail ? .init(detail: slot) : .init(home: slot)
        })
    }
}

private struct FilmHeroMarker: ViewModifier {
    @Environment(\.filmHeroLink) private var link
    let itemID: String
    let current: Bool
    let measure: (Anchor<CGRect>) -> FilmHeroBounds.Value

    func body(content: Content) -> some View {
        content
            .transaction { $0.animation = nil } body: {
                $0.opacity(current && link?.itemID == itemID ? 0 : 1)
            }
            .anchorPreference(key: FilmHeroBounds.self, value: .bounds) { bounds in
                current ? measure(bounds) : .init()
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
    private struct Label: Equatable {
        let text: String
        let expanded: Bool
        let rect: CGRect
    }

    private struct Endpoint: Equatable {
        let name: String
        let width: CGFloat
        let isLight: Bool
        let rect: CGRect
        weak var logo: PosterCache.Entry?
        let fields: [FilmHeroCopyField: Label]
        let row: CGRect

        init(_ slot: FilmHeroBounds.Title, fields: [FilmHeroCopyField: FilmHeroBounds.Label], in proxy: GeometryProxy) {
            name = slot.title.name
            width = slot.title.width
            isLight = slot.title.isLight
            rect = proxy[slot.bounds]
            logo = slot.title.logo
            self.fields = fields.compactMapValues {
                guard $0.itemID == slot.itemID else { return nil }
                return Label(text: $0.text, expanded: $0.expanded, rect: proxy[$0.bounds])
            }
            row = self.fields.filter { $0.key != .overview }.values.reduce(.null) { $0.union($1.rect) }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.name == rhs.name && lhs.width == rhs.width && lhs.isLight == rhs.isLight
                && lhs.rect == rhs.rect && lhs.logo === rhs.logo && lhs.fields == rhs.fields
        }
    }

    // Recording geometry must not issue another transaction during travel.
    private final class LayoutMemory {
        var lastDetail: Endpoint?
    }
    @State private var memory = LayoutMemory()

    var body: some View {
        GeometryReader { proxy in
            let source = bounds.home.map { Endpoint($0, fields: bounds.homeFields, in: proxy) }
            let live = bounds.detail.flatMap { $0.itemID == bounds.home?.itemID
                ? Endpoint($0, fields: bounds.detailFields, in: proxy) : nil }
            // A revoked backdrop can replace the cinematic heading with a
            // compact one during entry. Never reuse a cached endpoint then.
            let active = link != nil && link?.itemID == bounds.home?.itemID
            let returning = active && link?.displayingDetail == false
            let destination = live ?? (returning ? memory.lastDetail : nil)
            StagedCopy(home: source, detail: active ? destination : nil,
                       animatableData: live == nil ? 0 : 1)
                .onChange(of: destination, initial: true) { _, value in memory.lastDetail = value }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct StagedCopy: View, Animatable {
        let home: Endpoint?
        let detail: Endpoint?
        var animatableData: Double

        private var progress: CGFloat { min(1, max(0, animatableData)) }

        private func interpolate(_ a: CGRect, _ b: CGRect) -> CGRect {
            // Clear the action column before the supporting row rises beside the title.
            let x = 1 - (1 - progress) * (1 - progress)
            return CGRect(x: a.minX + (b.minX - a.minX) * x, y: a.minY + (b.minY - a.minY) * progress,
                          width: a.width + (b.width - a.width) * x, height: a.height + (b.height - a.height) * progress)
        }

        var body: some View {
            if let home, let detail {
                let title = interpolate(home.rect, detail.rect)
                heading(home, detail)
                    .foregroundStyle(heroInk(home.isLight ? .black.opacity(0.93) : .white,
                                             detail.isLight ? .black.opacity(0.93) : .white, progress: progress))
                    .frame(width: title.width, height: title.height, alignment: .bottomLeading)
                    .clipped()
                    .background(SeatSidebarGeometry(id: "moving-hero-title"))
                    .geometryGroup()
                    .position(x: title.midX, y: title.midY)
                    .transition(.identity)
                if !home.row.isNull, !detail.row.isNull {
                    let row = interpolate(home.row, detail.row)
                    // In a stacked layout the row is always below the title.
                    // In two columns, let it rise once it clears the title.
                    let clearance = min(1, max(0, (row.minX - title.maxX) / 24))
                    let offset = max(0, title.maxY + 6 - row.minY) * (1 - clearance)
                    ForEach(FilmHeroCopyField.allCases, id: \.self) { field in
                        label(field, home: home, detail: detail, row: row, offset: offset)
                    }
                }
            }
        }

        private func title(_ value: Endpoint) -> FilmHeroTitle {
            FilmHeroTitle(name: value.name, width: value.width, logo: value.logo,
                          isLight: value.isLight, isDetail: true, reportsFrame: false)
        }

        @ViewBuilder private func heading(_ home: Endpoint, _ detail: Endpoint) -> some View {
            if home.logo?.source != detail.logo?.source || (home.logo == nil && home.name != detail.name) {
                // Premultiplied colors must add to one, including transparent
                // margins. Normal source-over would dim shared opaque pixels.
                let mix = min(1, max(0, (progress - 0.2) / 0.6))
                ZStack(alignment: .bottomLeading) {
                    title(home).opacity(1 - mix)
                    title(detail).opacity(mix).blendMode(.plusLighter)
                }
                .drawingGroup(colorMode: .linear)
            } else {
                title(progress < 0.5 ? home : detail)
            }
        }

        @ViewBuilder private func label(_ field: FilmHeroCopyField, home: Endpoint, detail: Endpoint,
                                        row: CGRect, offset: CGFloat) -> some View {
            let a = home.fields[field]
            let b = detail.fields[field]
            if let value = (progress < 0.5 ? a : b) ?? a ?? b {
                let rect: CGRect = {
                    if let a, let b {
                        var frame = interpolate(a.rect, b.rect)
                        if field != .overview {
                            // A late rating or year changes the positions of the
                            // following labels. Open/close that gap only while
                            // the unmatched labels are fully transparent.
                            let spacing = min(1, max(0, 3 * progress - 1))
                            let start = a.rect.minX - home.row.minX
                            let end = b.rect.minX - detail.row.minX
                            frame.origin.x = row.minX + start + (end - start) * spacing
                            frame.size.width = a.rect.width + (b.rect.width - a.rect.width) * spacing
                        }
                        return frame
                    }
                    // Keep an unpaired label with its own row while it fades.
                    let origin = a == nil ? detail.row : home.row
                    return value.rect.offsetBy(dx: row.minX - origin.minX, dy: row.minY - origin.minY)
                }()
                let opacity = a == nil ? max(0, 3 * progress - 2) : b == nil ? max(0, 1 - 3 * progress) : 1
                // Keep the full paragraph laid out throughout an expanded
                // visit. The measured rectangle alone reveals or clips lines.
                FilmHeroText(field: field, text: value.text, isLight: home.isLight, progress: progress,
                             expanded: a?.expanded == true || b?.expanded == true,
                             detailLight: detail.isLight, changingValue: a != nil && b != nil && a?.text != b?.text)
                    .frame(width: rect.width, height: rect.height, alignment: .topLeading)
                    .clipped()
                    .background(SeatSidebarGeometry(id: "moving-hero-" + field.rawValue))
                    .geometryGroup()
                    .position(x: rect.midX, y: rect.midY + offset)
                    .opacity(opacity)
                    .transition(.identity)
            }
        }
    }
}

/// Only controls and detail-only copy fade. Leave the measured text boxes
/// in place so their anchors remain stable during the dissolve.
struct FilmHeroSupportingCopy: ViewModifier {
    @Environment(\.filmHeroLink) private var link
    @Environment(\.heroAtHome) private var atHome
    let detail: Bool
    var shieldsBanner = false
    var slide: CGFloat = 18

    private struct Fade: ViewModifier, Animatable {
        var animatableData: Double
        let shieldsBanner: Bool
        let slide: CGFloat

        func body(content: Content) -> some View {
            let visibility = min(1, max(0, animatableData * 3 - 2))
            content
                .geometryGroup()
                .offset(x: slide * (1 - visibility))
                .opacity(visibility)
                // Hidden playback controls must not respond to a second
                // click. On return, the indicator still shields the banner.
                .allowsHitTesting(shieldsBanner || visibility > 0.1)
        }
    }

    func body(content: Content) -> some View {
        let visible = link == nil || (detail ? !atHome : link?.displayingDetail != true)
        content.modifier(Fade(animatableData: visible ? 1 : 0, shieldsBanner: shieldsBanner, slide: slide))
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
                .fixedSize(horizontal: false, vertical: reportsFrame)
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
