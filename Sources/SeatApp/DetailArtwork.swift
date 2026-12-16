import AppKit
import SwiftUI
import SeatCore

struct DetailArtworkAppearance: Equatable {
    let colorField: NSImage?
    let isLight: Bool
    var blurredBackground: NSImage? = nil
    var toolbarTint: Color? = nil
    var hasArtwork: Bool { colorField != nil }
    static let neutral = Self(colorField: nil, isLight: false)

    static func make(from image: NSImage?, cinematic: Bool = false) -> Self {
        guard let image, let thumbnail = HomeAtmosphereArtwork.thumbnail(from: image) else { return .neutral }
        let blur = HomeAtmosphereArtwork.blurredBackground(from: thumbnail)
        var appearance: Self
        if cinematic, let blur {
            appearance = heroField(from: blur)
        } else {
            appearance = readableField(from: thumbnail, maximumDimension: 8)
        }
        if appearance.hasArtwork { appearance.blurredBackground = blur }
        return appearance
    }

    /// A film's sharp and blurred layers use the same text polarity across pages.
    static func heroField(from blur: NSImage) -> Self {
        readableField(from: blur, maximumDimension: 64, liftShadows: true)
    }

    static func readableField(from image: NSImage, maximumDimension: Int, liftShadows: Bool = false) -> Self {
        guard let samples = ArtworkColorSamples(image: image, maximumDimension: maximumDimension),
              samples.hasVisiblePixels else { return .neutral }
        let luminance = samples.pixels.reduce(0) { $0 + $1.relativeLuminance } / Double(samples.pixels.count)
        let isLight = luminance >= 0.19
        func readable(_ sample: SeatChromeRGB) -> SeatChromeRGB {
            if isLight { return lightBackground(sample) }
            let dark = darkBackground(sample)
            guard liftShadows else { return dark }
            // Gently open near-black areas without washing out saturated tones.
            let floor = 0.095 * max(0, 1 - max(dark.red, dark.green, dark.blue) / 0.32)
            return SeatChromeRGB(red: dark.red + floor, green: dark.green + floor, blue: dark.blue + floor)
        }
        guard let field = samples.image(mapping: readable) else { return .neutral }
        // Small native toolbar labels need more contrast than the heading,
        // especially where the picture under the glass is locally white.
        let top = readable(samples.toolbarSample)
        let tint = isLight ? top : top.limitingLuminance(to: 0.032)
        return Self(colorField: field, isLight: isLight,
                    toolbarTint: Color(.sRGB, red: tint.red, green: tint.green, blue: tint.blue))
    }

    func applying(_ policy: HomeAtmospherePolicy) -> Self {
        policy.showsArtwork ? self : .neutral
    }

    private static func lightBackground(_ sample: SeatChromeRGB) -> SeatChromeRGB {
        // A minimum weighted sRGB brightness is preserved by interpolation. It
        // therefore protects dark labels even between two very different hues.
        let luma = 0.2126 * sample.red + 0.7152 * sample.green + 0.0722 * sample.blue
        guard luma < 0.63 else { return sample }
        let white = (0.63 - luma) / (1 - luma)
        return SeatChromeRGB(red: sample.red + (1 - sample.red) * white,
                                green: sample.green + (1 - sample.green) * white,
                                blue: sample.blue + (1 - sample.blue) * white)
    }

    static let maximumDarkLuminance = 0.095

    private static func darkBackground(_ sample: SeatChromeRGB) -> SeatChromeRGB {
        // Scaling linear light preserves hue and sets an explicit luminance
        // ceiling for light text across the entire field, including bright patches.
        sample.limitingLuminance(to: maximumDarkLuminance)
    }
}

/// Keep the validated preview opaque underneath both incoming layers.
struct DetailArtworkUpgrade {
    let image: NSImage
    let field: NSImage
    let changesTone: Bool
    let progress: Double
}

struct DetailArtwork {
    let poster: NSImage?
    let posterPending: Bool
    let landscape: NSImage?
    let appearance: DetailArtworkAppearance
    var titleArt: PosterCache.Entry?
    var logo: NSImage? { titleArt?.image }
    var upgrade: DetailArtworkUpgrade?
    var landscapePending = false

    // During a change of polarity the incoming copy can initially match the
    // previous field. Fade its local backing out as the matching field arrives.
    var copyOutline: Color {
        guard let upgrade, upgrade.changesTone else { return .clear }
        return (appearance.isLight ? Color.white : .black).opacity(1 - upgrade.progress)
    }

    @MainActor var background: some View {
        SeatStyle.background.overlay {
            if let field = appearance.colorField {
                if landscape != nil {
                    GeometryReader { viewport in
                        let height = FilmHeroLayout(viewport: viewport.size).canvasHeight
                        if let previous = upgrade?.field {
                            FilmHeroField(field: previous, size: viewport.size, canvasHeight: height)
                        }
                        FilmHeroField(field: field, size: viewport.size, canvasHeight: height)
                            .opacity(upgrade?.progress ?? 1)
                    }
                } else {
                    Image(nsImage: field).resizable().interpolation(.high)
                }
            }
        }
        .clipped().accessibilityHidden(true).allowsHitTesting(false)
    }
}

/// The prepared thumbnail follows navigation. Keep its source to distinguish
/// a new recommendation from a detail that superseded the previous banner.
struct WindowArtworkPalette: Equatable {
    enum Source { case recommendation, detail }
    let scope: HomeArtworkScope
    let accessRevision: UUID
    let itemID: String
    let field: NSImage
    var source: Source = .detail
    // A recommendation and the detail opened from it share the full-height
    // field. Other details keep the window gradient and neutral footer.
    var sidebarField: HomeSidebarField?
    var sidebarSource: MediaArtworkSource?
    var isPreview = false

    @MainActor func belongsToOpenDetail(in model: ApplicationModel) -> Bool {
        model.page != "servers" && model.detail?.id == itemID && accessRevision == model.windowArtworkRevision &&
            scope == HomeArtworkScope(model: model, requiresLibrary: false)
    }
}

struct DetailWindowPaletteKey: PreferenceKey {
    static var defaultValue: WindowArtworkPalette? { nil }

    static func reduce(value: inout WindowArtworkPalette?, nextValue: () -> WindowArtworkPalette?) {
        if let next = nextValue() { value = next }
    }
}

/// The header and the full detail viewport share the artwork requested
/// here. Keeping the owner outside the header also preserves the artwork when
/// the series switches to its all-episodes presentation.
struct DetailArtworkHost<Content: View>: View {
    @ObservedObject var model: ApplicationModel
    let item: MediaItem
    let policyOverride: HomeAtmospherePolicy?
    private let presentationScope: HomeArtworkScope?
    private let accessRevision: UUID
    @ViewBuilder var content: (DetailArtwork) -> Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var poster: LoadedArtwork?
    @State private var landscape: LoadedArtwork?
    @State private var fadingFrom: LoadedArtwork?
    @State private var upgradeProgress = 1.0

    private struct LoadedArtwork {
        let key: String
        let entry: PosterCache.Entry?
        let appearance: DetailArtworkAppearance
        let scope: HomeArtworkScope?
        let accessRevision: UUID
        let itemID: String
        let sidebarField: HomeSidebarField?
        var image: NSImage? { entry?.image }
    }

    init(model: ApplicationModel, item: MediaItem, preview: HomeArtworkSnapshot? = nil,
         policyOverride: HomeAtmospherePolicy? = nil,
         @ViewBuilder content: @escaping (DetailArtwork) -> Content) {
        self.model = model
        self.item = item
        self.policyOverride = policyOverride
        self.presentationScope = HomeArtworkScope(model: model, requiresLibrary: false)
        self.accessRevision = model.windowArtworkRevision
        self.content = content
        // Seed only when this detail is mounted, before its first body pass.
        // A late image from the hidden carousel must never change the detail.
        if let preview, let original = preview.original, preview.homeAppearance.hasArtwork {
            var appearance = preview.homeAppearance
            appearance.blurredBackground = preview.blurredBackground
            _landscape = State(initialValue: LoadedArtwork(key: preview.requestKey, entry: original,
                appearance: appearance, scope: preview.scope,
                accessRevision: preview.accessRevision, itemID: preview.itemID, sidebarField: preview.sidebarField))
        }
    }

    // The full metadata response can add or reorder fallback candidates.
    // Keep a visible image only while its actual owner/type/index/tag survives.
    private func currentBackdrop(for key: String?) -> LoadedArtwork? {
        guard let key, let landscape, landscape.scope == presentationScope,
              landscape.accessRevision == accessRevision, landscape.itemID == item.id else { return nil }
        if landscape.key == key { return landscape }
        guard let source = landscape.entry?.source, item.artworkSources(for: .detailBackdrop).contains(source) else { return nil }
        return landscape
    }

    private var ownsPresentation: Bool {
        accessRevision == model.windowArtworkRevision && presentationScope != nil &&
            presentationScope == HomeArtworkScope(model: model, requiresLibrary: false)
    }

    var body: some View {
        Group {
            if ownsPresentation {
                detailWithArtwork
            } else {
                // SwiftUI can retain a departing view for its removal animation.
                Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .transaction { transaction in
            if !ownsPresentation {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }

    private var policy: HomeAtmospherePolicy {
        policyOverride ?? HomeAtmospherePolicy(reduceTransparency: reduceTransparency,
                                               increasedContrast: contrast == .increased, reduceMotion: reduceMotion)
    }

    private func upgrade(for backdrop: LoadedArtwork?) -> DetailArtworkUpgrade? {
        guard policy.allowsAnimation, let previous = fadingFrom, let backdrop,
              previous.scope == backdrop.scope, previous.itemID == backdrop.itemID,
              previous.accessRevision == backdrop.accessRevision,
              let entry = previous.entry, let field = previous.appearance.colorField,
              item.artworkSources(for: .detailBackdrop).contains(entry.source) else { return nil }
        return DetailArtworkUpgrade(image: entry.image, field: field,
                                    changesTone: previous.appearance.isLight != backdrop.appearance.isLight,
                                    progress: upgradeProgress)
    }

    private var detailWithArtwork: some View {
        let posterKey = MediaPoster.requestKey(model: model, item: item, role: .poster, requestWidth: 600)
        let landscapeWidth = MediaArtworkRole.detailBackdrop.maximumWidth
        let landscapeKey = policy.showsArtwork
            ? MediaPoster.requestKey(model: model, item: item, role: .detailBackdrop, requestWidth: landscapeWidth) : nil
        let portrait = poster?.key == posterKey ? poster : nil
        let backdrop = currentBackdrop(for: landscapeKey)
        let hasBackdrop = backdrop?.appearance.hasArtwork == true
        let appearance = ((hasBackdrop ? backdrop?.appearance : portrait?.appearance) ?? .neutral).applying(policy)
        let blend = upgrade(for: backdrop)
        let target = blend == nil ? nil : backdrop?.entry.map(ObjectIdentifier.init)
        return FilmLogoHost(model: model, item: item, hasBackdrop: hasBackdrop && !model.seriesPresentation.showsAll) { logo in
            content(DetailArtwork(poster: portrait?.image,
                                  posterPending: portrait == nil && !item.artworkSources(for: .poster).isEmpty,
                                  landscape: hasBackdrop ? backdrop?.image : nil,
                                  appearance: appearance, titleArt: logo, upgrade: blend,
                                  landscapePending: policy.showsArtwork && backdrop == nil
                                     && !item.artworkSources(for: .detailBackdrop).isEmpty))
        }
            .background {
                if let field = appearance.blurredBackground, let presentationScope, model.detail?.id == item.id {
                    Color.clear.preference(key: DetailWindowPaletteKey.self,
                        value: .init(scope: presentationScope, accessRevision: accessRevision, itemID: item.id, field: field,
                                     sidebarField: backdrop?.sidebarField,
                                     sidebarSource: backdrop?.sidebarField == nil ? nil : backdrop?.entry?.source,
                                     isPreview: backdrop?.sidebarField != nil && backdrop?.key != landscapeKey))
                }
            }
            .task(id: posterKey) { await load(.poster, width: 600, key: posterKey) }
            .task(id: landscapeKey.map { [$0, accessRevision.uuidString] }) {
                if let landscapeKey { await load(.detailBackdrop, width: landscapeWidth, key: landscapeKey) }
            }
            .task(id: target) {
                guard !Task.isCancelled else { return }
                guard let target else { fadingFrom = nil; return }
                await Task.yield()
                guard !Task.isCancelled, landscape?.entry.map(ObjectIdentifier.init) == target else { return }
                withAnimation(.timingCurve(SeatMotion.posterCurve, duration: 0.22), completionCriteria: .removed) {
                    upgradeProgress = 1
                } completion: {
                    if landscape?.entry.map(ObjectIdentifier.init) == target { fadingFrom = nil }
                }
            }
    }

    @MainActor private func load(_ role: MediaArtworkRole, width: Int, key: String) async {
        guard !Task.isCancelled, ownsPresentation else { return }
        let sources = item.artworkSources(for: role)
        // Metadata can remove the displayed source while a replacement is
        // still pending. A nil preference alone means "keep the last colour".
        if role == .detailBackdrop, let previous = landscape?.entry?.source,
           !sources.contains(previous), model.detail?.artworkSources(for: role) == sources {
            model.withdrawBackdropPalette(itemID: item.id, source: previous)
        }
        // Never trade a visible Backdrop for a lower-priority Thumb just
        // because the larger rendition is unavailable.
        let visible = role == .detailBackdrop ? currentBackdrop(for: key)?.entry?.source : nil
        var entry: PosterCache.Entry?
        var denied = false
        if !sources.isEmpty, let connection = model.connection, let client = try? model.client(for: connection) {
            do {
                entry = try await PosterCache.shared.requestEntry(key: key, sources: sources, client: client,
                                                                  role: role, requestWidth: width, through: visible)
            } catch MediaServerError.httpStatus(let status) where status == 401 || status == 403 {
                denied = true
            } catch { entry = nil }
        }
        guard !Task.isCancelled, ownsPresentation,
              MediaPoster.requestKey(model: model, item: item, role: role, requestWidth: width) == key else { return }
        let appearance = DetailArtworkAppearance.make(from: entry?.image, cinematic: role == .detailBackdrop)
        // Sample only when a new backdrop is decoded, never on layout or scroll.
        let sidebar = role == .detailBackdrop && model.detailFromHero ? HomeSidebarField.make(from: appearance) : nil
        let loaded = LoadedArtwork(key: key, entry: entry, appearance: appearance, scope: presentationScope,
                                   accessRevision: accessRevision, itemID: item.id, sidebarField: sidebar)
        switch role {
        case .poster: poster = loaded
        case .detailBackdrop, .landscape:
            if denied, let visible, model.detail?.artworkSources(for: role) == sources {
                model.withdrawBackdropPalette(itemID: item.id, source: visible)
            }
            // A failed upgrade must not discard an already usable image.
            if denied || appearance.hasArtwork || currentBackdrop(for: key)?.appearance.hasArtwork != true {
                let previous = currentBackdrop(for: key)
                fadingFrom = model.detailFromHero && policy.allowsAnimation && appearance.hasArtwork
                    && previous?.appearance.hasArtwork == true && previous?.entry !== entry ? previous : nil
                upgradeProgress = fadingFrom == nil ? 1 : 0
                landscape = loaded
            }
        case .logo: break // FilmLogoHost owns the shared title request.
        }
    }
}
