import AppKit
import SwiftUI
import SeatCore

struct DetailArtworkAppearance: Equatable {
    let colorField: NSImage?
    let isLight: Bool
    var blurredBackground: NSImage? = nil
    var titleBand: ToolbarTitleBand?
    var heroPalette: FilmHeroPalette?
    var heroHeading: SeatChromeRGB?
    var supportingField: NSImage?
    // The pinned title initially sits over the sharp, ungraded picture.
    var toolbarAppearance: Self { heroPalette?.original ?? self }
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
        readableField(from: blur, maximumDimension: 64, cinematic: true)
    }

    static func readableField(from image: NSImage, maximumDimension: Int, cinematic: Bool = false) -> Self {
        guard let samples = ArtworkColorSamples(image: image, maximumDimension: maximumDimension),
              samples.hasVisiblePixels else { return .neutral }
        let luminance = samples.pixels.reduce(0) { $0 + $1.relativeLuminance } / Double(samples.pixels.count)
        let isLight = luminance >= 0.19
        let contrast = FilmHeroContrast(isLight: isLight)
        let field = samples.image { sample in
            if cinematic || isLight { return contrast.color(sample) }
            return sample.limitingLuminance(to: maximumDarkLuminance)
        }
        guard let field else { return .neutral }
        var result = Self(colorField: field, isLight: isLight,
                          titleBand: cinematic ? samples.titleBand(darkInk: isLight) : nil)
        if cinematic { result.heroPalette = FilmHeroPalette(samples: samples, original: result) }
        return result
    }

    @MainActor func reading(ink: PosterCache.LogoInk?) -> Self {
        guard let heroPalette else { return self }
        let contrast = FilmHeroContrast(isLight: heroPalette.original.isLight, ink: ink)
        return heroPalette.reading(self, contrast: contrast)
    }

    func applying(_ policy: HomeAtmospherePolicy) -> Self {
        policy.showsArtwork ? self : .neutral
    }

    static let minimumLightBrightness = 0.63

    static let maximumDarkLuminance = 0.095
}

/// Keep the validated preview opaque underneath both incoming layers.
struct DetailArtworkUpgrade {
    let image: NSImage
    let previous: DetailArtworkAppearance
    let progress: Double
}

struct DetailArtwork {
    let poster: NSImage?
    let posterPending: Bool
    let landscape: NSImage?
    var appearance: DetailArtworkAppearance
    var titleArt: PosterCache.Entry?
    var logo: NSImage? { titleArt?.image }
    var upgrade: DetailArtworkUpgrade?
    var landscapePending = false

    var changesCopyTone: Bool {
        guard let previous = upgrade?.previous else { return false }
        return previous.isLight != appearance.isLight
    }

    func toolbarStyle(itemID: String, overPicture: Bool) -> ArtworkToolbarStyle {
        // A logo can require the same field for two opposite pictures.
        // The title bar still sees the original pictures during the dissolve.
        let current = overPicture ? appearance.toolbarAppearance : appearance
        let previous = overPicture ? upgrade?.previous.toolbarAppearance : upgrade?.previous
        return ArtworkToolbarStyle(itemID: itemID, appearance: current,
                                   changingTone: previous.map { $0.isLight != current.isLight } ?? false)
    }

    /// Keep the unmodified picture for the sidebar and window palette.
    /// Only the reading area follows the actual text or logo colour.
    @MainActor func reading(on retained: DetailArtworkAppearance) -> Self {
        var reading = self
        if landscape != nil {
            reading.appearance = appearance.reading(ink: titleArt?.logoInk)
        } else if !appearance.hasArtwork, retained.hasArtwork {
            reading.appearance = retained
        }
        return reading
    }

    @MainActor var background: some View {
        SeatStyle.background.overlay {
            if let field = appearance.colorField {
                if landscape != nil {
                    GeometryReader { viewport in
                        let height = FilmHeroLayout(viewport: viewport.size).canvasHeight
                        if let previous = upgrade?.previous.colorField {
                            FilmHeroField(field: previous, size: viewport.size, canvasHeight: height,
                                          supportingField: upgrade?.previous.supportingField)
                        }
                        FilmHeroField(field: field, size: viewport.size, canvasHeight: height,
                                      palette: appearance.heroPalette, supportingField: appearance.supportingField)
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

    // Only the first preview can inherit both fields, unchanged, from the
    // active slide. A request key alone cannot identify a sharper replacement.
    func inheritsRecommendationPixels(from previous: Self?) -> Bool {
        guard source == .detail, isPreview, var previous, previous.source == .recommendation,
              !previous.isPreview, sidebarSource != nil, field === previous.field,
              let sidebarField, sidebarField.image === previous.sidebarField?.image else { return false }
        previous.source = .detail
        previous.isPreview = true
        return self == previous
    }

    @MainActor func belongsToOpenDetail(in model: ApplicationModel) -> Bool {
        model.page != "servers" && model.detail?.id == itemID && accessRevision == model.windowArtworkRevision &&
            scope == HomeArtworkScope.presentation(model: model)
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
    private let fromHero: Bool
    @ViewBuilder var content: (DetailArtwork) -> Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var poster: LoadedArtwork?
    @State private var landscape: LoadedArtwork?
    @State private var fadingFrom: LoadedArtwork?
    @State private var upgradeProgress = 1.0
    @State private var backdropRetry = 0
    @State private var withdrawnPortrait: (key: String, grant: UUID)?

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
        self.presentationScope = HomeArtworkScope.presentation(model: model)
        self.accessRevision = model.windowArtworkRevision
        // A departing detail outlives the model's navigation flags during Back.
        self.fromHero = model.detailFromHero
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
            presentationScope == HomeArtworkScope.presentation(model: model)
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

    private func upgrade(for backdrop: LoadedArtwork?, ink: PosterCache.LogoInk?) -> DetailArtworkUpgrade? {
        guard policy.allowsAnimation, let previous = fadingFrom, let backdrop,
              previous.scope == backdrop.scope, previous.itemID == backdrop.itemID,
              previous.accessRevision == backdrop.accessRevision,
              let entry = previous.entry,
              item.artworkSources(for: .detailBackdrop).contains(entry.source) else { return nil }
        let from = previous.appearance.reading(ink: ink)
        guard from.hasArtwork else { return nil }
        return DetailArtworkUpgrade(image: entry.image, previous: from, progress: upgradeProgress)
    }

    private var detailWithArtwork: some View {
        let posterKey = MediaPoster.requestKey(model: model, item: item, role: .poster, requestWidth: 600)
        let landscapeWidth = MediaArtworkRole.detailBackdrop.maximumWidth
        let landscapeKey = policy.showsArtwork
            ? MediaPoster.requestKey(model: model, item: item, role: .detailBackdrop, requestWidth: landscapeWidth) : nil
        // A wide Primary can also be the compact poster. A smaller cached
        // rendition of a withdrawn image cannot serve as its own fallback.
        let withdrawn = withdrawnPortrait?.key == posterKey && withdrawnPortrait?.grant == accessRevision
        let portrait = !withdrawn && poster?.key == posterKey ? poster : nil
        let backdrop = currentBackdrop(for: landscapeKey)
        let hasBackdrop = backdrop?.appearance.hasArtwork == true
        // The cinematic header never displays a portrait. Include availability
        // in the task identity so losing the backdrop starts even an unchanged
        // fallback key. Ordinary details still race the two requests.
        let portraitTask = withdrawn || (fromHero && hasBackdrop) ? nil : posterKey
        let appearance = ((hasBackdrop ? backdrop?.appearance : portrait?.appearance) ?? .neutral).applying(policy)
        let target = fadingFrom == nil ? nil : backdrop?.entry.map(ObjectIdentifier.init)
        return FilmLogoHost(model: model, item: item, hasBackdrop: hasBackdrop && !model.seriesPresentation.showsAll) { logo in
            content(DetailArtwork(poster: portrait?.image,
                                  posterPending: !withdrawn && portrait == nil && !item.artworkSources(for: .poster).isEmpty,
                                  landscape: hasBackdrop ? backdrop?.image : nil,
                                  appearance: appearance, titleArt: logo, upgrade: upgrade(for: backdrop, ink: logo?.logoInk),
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
            .task(id: portraitTask) {
                guard let portraitTask, !fromHero || model.detail?.id == item.id else { return }
                await load(.poster, width: 600, key: portraitTask)
            }
            .onChange(of: model.manualArtworkRefresh) { _, revision in
                guard model.detail?.id == item.id, backdrop?.entry == nil || backdrop?.entry?.isPreview == true else { return }
                backdropRetry = revision
            }
            .task(id: landscapeKey.map { [$0, accessRevision.uuidString, String(backdropRetry)] }) {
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
        let displayed = role == .detailBackdrop ? currentBackdrop(for: key)?.entry : nil
        let visible = displayed?.source
        var entry: PosterCache.Entry?
        var denied = false
        if !sources.isEmpty, let connection = model.connection, let client = try? model.client(for: connection) {
            do {
                entry = try await PosterCache.shared.requestEntry(key: key, sources: sources, client: client,
                                                                  role: role, requestWidth: width, through: visible)
                // Exhausting all sources (404, 410 or invalid pixels) is a
                // failed verification, not a transient transport outage.
                denied = displayed?.isPreview == true && entry == nil
            } catch MediaServerError.httpStatus(let status) where status == 401 || status == 403 {
                denied = true
            } catch {
                // A disk preview can cross the navigation boundary before its
                // own verification finishes. Preserve it only on transient errors.
                denied = displayed?.isPreview == true && !ServerBrowseFeed.canRetainSnapshot(after: error)
            }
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
            if denied, let previewKey = displayed?.previewKey {
                model.continuingCache?.removeArtwork(previewKey)
            }
            if denied, let visible, model.detail?.artworkSources(for: role) == sources {
                if item.artworkSources(for: .poster).first == visible {
                    let key = MediaPoster.requestKey(model: model, item: item, role: .poster, requestWidth: 600)
                    withdrawnPortrait = (key, accessRevision)
                }
                model.withdrawBackdropPalette(itemID: item.id, source: visible)
            } else if let entry, withdrawnPortrait != nil, item.artworkSources(for: .poster).first == entry.source {
                withdrawnPortrait = nil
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
