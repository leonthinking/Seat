import Accelerate
import AppKit
import CryptoKit
import SwiftUI
import SeatCore

/// Artwork may only tint the home that supplied it. The revision also invalidates
/// a previously accepted image when credentials or certificate trust are revoked.
struct HomeArtworkScope: Hashable {
    let connectionID: UUID
    let serverID: String
    let userID: String
    let baseURL: String
    let libraryID: String
    let posterRevision: UUID

    @MainActor init?(model: ApplicationModel, requiresLibrary: Bool = true) {
        let libraryID = requiresLibrary ? model.homeDisplayLibraryID : model.selectedLibraryID
        guard let connection = model.connection, !requiresLibrary || !libraryID.isEmpty else { return nil }
        self.init(connectionID: connection.id, serverID: connection.serverID, userID: connection.userID,
                  baseURL: connection.baseURL.absoluteString, libraryID: libraryID,
                  posterRevision: model.posterRevision)
    }

    // A detail can be opened from a provisional banner before Views returns.
    // Keep its pixels in the banner's scope without granting library search.
    @MainActor static func presentation(model: ApplicationModel) -> Self? {
        Self(model: model) ?? Self(model: model, requiresLibrary: false)
    }

    init(connectionID: UUID, serverID: String, userID: String, baseURL: String,
         libraryID: String, posterRevision: UUID) {
        self.connectionID = connectionID; self.serverID = serverID; self.userID = userID
        self.baseURL = baseURL; self.libraryID = libraryID; self.posterRevision = posterRevision
    }

    func sharesArtworkAccess(with other: Self?) -> Bool {
        guard let other else { return false }
        return connectionID == other.connectionID && serverID == other.serverID &&
            userID == other.userID && baseURL == other.baseURL && posterRevision == other.posterRevision
    }
}

/// The visible hero and its prepared background share one downloaded image.
struct HomeArtworkSnapshot: Equatable {
    struct ImageID: Equatable {
        let scope: HomeArtworkScope
        let itemID: String
        let size: CGSize
        let pixels: SHA256.Digest
    }

    let imageID: ImageID
    let accessRevision: UUID
    let requestKey: String
    let image: NSImage
    let blurredBackground: NSImage
    private(set) var homeAppearance: DetailArtworkAppearance
    private(set) var headingColor: SeatChromeRGB
    let sidebarField: HomeSidebarField?
    var selectionID: UUID?
    // The mounted slide owns the full image. A remembered palette must
    // never keep that bitmap alive past the slide and the bounded cache.
    weak var original: PosterCache.Entry?
    var scope: HomeArtworkScope { imageID.scope }
    var itemID: String { imageID.itemID }

    static func make(scope: HomeArtworkScope?, itemID: String, requestKey: String,
                     loadedKey: String?, image: NSImage?, accessRevision: UUID) -> Self? {
        guard let scope, !itemID.isEmpty, !requestKey.isEmpty, loadedKey == requestKey,
              let image, let backdrop = HomeAtmosphereArtwork.thumbnail(from: image),
              let bitmap = backdrop.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let pixels = bitmap.dataProvider?.data,
              let blurredBackground = HomeAtmosphereArtwork.blurredBackground(from: backdrop) else { return nil }
        // The request also lists fallback images which may never have been
        // displayed. Identify the picture by the bounded thumbnail we sampled.
        let imageID = ImageID(scope: scope, itemID: itemID, size: backdrop.size, pixels: SHA256.hash(data: pixels as Data))
        let appearance = DetailArtworkAppearance.heroField(from: blurredBackground)
        let sidebar = HomeSidebarField.make(from: appearance, heroRequestKey: requestKey)
        return Self(imageID: imageID, accessRevision: accessRevision, requestKey: requestKey,
                    image: backdrop, blurredBackground: blurredBackground,
                    homeAppearance: appearance, headingColor: sidebar?.samples?.headingColor ?? HomeShelfArtwork.neutralColor,
                    sidebarField: sidebar)
    }

    @MainActor func reading(ink: PosterCache.LogoInk?) -> Self {
        var result = self
        result.homeAppearance = homeAppearance.reading(ink: ink)
        result.headingColor = result.homeAppearance.heroHeading ?? headingColor
        return result
    }

    func matches(scope current: HomeArtworkScope?) -> Bool { scope == current }
    func isCurrent(requestKey currentKey: String, scope currentScope: HomeArtworkScope?) -> Bool {
        requestKey == currentKey && matches(scope: currentScope)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scope == rhs.scope && lhs.accessRevision == rhs.accessRevision && lhs.itemID == rhs.itemID &&
            lhs.requestKey == rhs.requestKey && lhs.image === rhs.image && lhs.selectionID == rhs.selectionID &&
            lhs.homeAppearance.colorField === rhs.homeAppearance.colorField
    }
}

/// Match the sharp picture's horizontal crop. Extend its colours below
/// the fold, keeping the same vertical origin on Home and Detail.
struct FilmHeroField: View {
    static let reach: CGFloat = 390
    let field: NSImage
    let size: CGSize
    let canvasHeight: CGFloat
    var palette: FilmHeroPalette?
    var supportingField: NSImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func picture(_ field: NSImage) -> some View {
        let width = max(size.width, canvasHeight * field.size.width / field.size.height)
        let height = max(canvasHeight, size.width * field.size.height / field.size.width)
        return Image(nsImage: field).resizable().interpolation(.high)
            .frame(width: width, height: max(size.height, height + Self.reach))
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipped()
            .contentTransition(.opacity)
    }

    var body: some View {
        ZStack {
            picture(field)
            // Only the leading side needs the stronger contrast of the
            // wordmark. Ease back to the picture's colour across the rest
            // of the page, without a horizontal edge under the synopsis.
            if let supportingField {
                let inset: CGFloat = size.width < 760 ? 24 : 40
                let edge = min(1, (inset + FilmHeroTitle.logoWidth(for: size.width)) / max(1, size.width))
                picture(supportingField)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .clear, location: edge),
                            .init(color: .white, location: edge + (1 - edge) * 0.85)
                        ], startPoint: .leading, endPoint: .trailing)
                    }
            }
        }
        // A late logo can change the tone of this picture. The carousel
        // and detail upgrade already own transitions between pictures.
        .animation(reduceMotion || palette == nil ? nil : .timingCurve(SeatMotion.posterCurve, duration: 0.22),
                   value: ObjectIdentifier(field))
        .id(palette.map(ObjectIdentifier.init))
        .transition(.identity)
    }
}

/// The hero and the shelves use the same coordinate system. Preserve the
/// horizontal crop of the sharp image and spread its lower colours down
/// through the first row, then ease into a matching light or dark canvas.
struct HomeArtworkWash: View {
    let appearance: DetailArtworkAppearance
    let heroSize: CGSize
    let canvasHeight: CGFloat

    var body: some View {
        let canvas = appearance.isLight ? Color(white: 0.94) : Color(red: 0.10, green: 0.11, blue: 0.14)
        (appearance.hasArtwork ? canvas : SeatStyle.background).overlay(alignment: .top) {
            if let field = appearance.colorField {
                let extent = heroSize.height + FilmHeroField.reach
                FilmHeroField(field: field, size: CGSize(width: heroSize.width, height: extent),
                              canvasHeight: canvasHeight, palette: appearance.heroPalette, supportingField: appearance.supportingField)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .white, location: (heroSize.height + 96) / extent),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
            }
        }
        .clipped().allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// The two visible slides supply their own prepared fields, independently
/// of the settled selection published to the window. Either can be missing.
struct HomeShelfArtwork {
    static let neutralColor = SeatChromeRGB(red: 0.065, green: 0.075, blue: 0.09)
    var outgoing: HomeArtworkSnapshot?
    var incoming: HomeArtworkSnapshot?
    var progress: Double = 1
    var sidebarVisible = false
    var sidebarSelection: UUID?
    var movesSidebar = false
    var sidebarTravel: SeatMotion.Travel = .automatic
    var returning = false
    var contentBounds: Anchor<CGRect>?

    /// Opposite themes need a discrete ink change. Compare black and white
    /// against the local blend, since a half-blue, half-white field still
    /// calls for dark ink, whereas half-black, half-beige can need white.
    var dominant: HomeArtworkSnapshot? { dominant(at: progress) }

    func dominant(at progress: Double) -> HomeArtworkSnapshot? {
        if progress <= 0 { return outgoing }
        if progress >= 1 { return incoming }
        let targetIsLight = incoming?.homeAppearance.isLight == true
        guard (outgoing?.homeAppearance.isLight == true) != targetIsLight else {
            return progress < 0.5 ? outgoing : incoming
        }
        let a = outgoing?.headingColor ?? Self.neutralColor
        let b = incoming?.headingColor ?? Self.neutralColor
        let darkInk = a.prefersDarkInk(blendingTo: b, progress: progress)
        return darkInk == targetIsLight ? incoming : outgoing
    }
}

private extension SeatChromeRGB {
    func prefersDarkInk(blendingTo target: Self, progress: Double) -> Bool {
        func blend(_ x: Double, _ y: Double) -> Double { x + (y - x) * progress }
        let color = Self(red: blend(red, target.red), green: blend(green, target.green), blue: blend(blue, target.blue))
        return color.relativeLuminance >= sqrt(0.05 * 1.05) - 0.05
    }
}

/// The divider reveals a slice of a window-sized backdrop. Dragging it
/// changes the clip, never the scale or the horizontal origin of the picture.
struct HomeSidebarViewport {
    let windowSize: CGSize
    let width: CGFloat

    func scaledSize(for image: CGSize) -> CGSize {
        let scale = max(windowSize.width / image.width, windowSize.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}

struct HomeSidebarField: Equatable {
    let image: NSImage
    let tone: DetailArtworkTone
    let samples: ArtworkColorSamples?
    private let heroRequestKey: String?

    // The shelves and browse pages reuse the original field and its ink.
    // Prepare only the sidebar's tiny copy once, before it starts moving.
    // Light art already meets the dark-ink contrast floor.
    private let frosted: NSImage?
    var sidebarImage: NSImage { frosted ?? image }
    var sidebarTone: DetailArtworkTone { frosted == nil ? tone : .light }

    init(image: NSImage, tone: DetailArtworkTone, samples: ArtworkColorSamples?, heroRequestKey: String? = nil) {
        self.image = image
        self.tone = tone
        self.samples = samples
        self.heroRequestKey = heroRequestKey
        frosted = tone == .dark
            ? ArtworkColorSamples(image: image, maximumDimension: 64)?.image(mapping: Self.frost)
            : nil
    }

    private static func frost(_ color: SeatChromeRGB) -> SeatChromeRGB {
        // Keep 40% of the original colour through a cool, pale glass tint.
        SeatChromeRGB(red: 0.58 + 0.40 * color.red,
                      green: 0.59 + 0.40 * color.green,
                      blue: 0.60 + 0.40 * color.blue)
    }

    static func make(from appearance: DetailArtworkAppearance, heroRequestKey: String? = nil) -> Self? {
        guard let image = appearance.colorField else { return nil }
        return Self(image: image, tone: appearance.tone,
                    samples: ArtworkColorSamples(image: image, maximumDimension: 12), heroRequestKey: heroRequestKey)
    }

    /// Only departure matching can use the request identity. A preview and
    /// its sharper replacement still require distinct rendering updates.
    func represents(_ other: HomeSidebarField?) -> Bool {
        guard let other else { return false }
        if image === other.image { return true }
        guard let heroRequestKey, !heroRequestKey.isEmpty else { return false }
        return heroRequestKey == other.heroRequestKey
    }

    func sample(in viewport: HomeSidebarViewport) -> SeatChromeRGB {
        let size = viewport.scaledSize(for: image.size)
        guard let samples, size.width > 0, size.height > 0 else { return HomeShelfArtwork.neutralColor }
        let color = samples.leadingColor(widthFraction: viewport.width / size.width,
                                        heightFraction: viewport.windowSize.height / size.height)
        return frosted == nil ? color : Self.frost(color)
    }
}

/// The visible slide may lead the committed palette by a layout pass. A
/// stationary banner (e.g. returning from detail) must not take ownership
/// unless it was already fading in or the window accepted its artwork.
struct HomeSidebarRequest: Equatable {
    let retained: HomeSidebarField?
    let incoming: HomeSidebarField?
    let moving: Bool
    var selectionID: UUID?
    var detailBackground: NSImage?
    var travel: SeatMotion.Travel = .automatic
    var departing: HomeSidebarField?
}

/// Redirect only within the visible pair of fields. Artwork
/// arriving late gets its own full dissolve, even if the slide already ended.
struct HomeSidebarDissolve {
    private(set) var origin: HomeSidebarField?
    private(set) var destination: HomeSidebarField?
    private(set) var detailColor: SeatChromeRGB?
    private(set) var detailBackground: NSImage?
    private var requested: HomeSidebarField?
    private var pendingSelection: UUID?
    private var requestedTravel: SeatMotion.Travel = .automatic
    private var animation = SeatMotion.Drive()
    var travel: SeatMotion.Travel { animation.travel }
    var progress: Double { animation.progress }
    var needsLayout: Bool { animation.needsLayout }
    private var arriving: HomeSidebarField? { animation.returning ? origin : destination }
    private var departing: HomeSidebarField? { animation.returning ? destination : origin }
    private(set) var generation = 0

    init(retained: HomeSidebarField?) {
        origin = retained
        destination = retained
        requested = retained
    }

    var isTransitioning: Bool { origin?.image !== destination?.image }

    mutating func resetToDetail() {
        let nextGeneration = generation &+ 1
        self = HomeSidebarDissolve(retained: nil)
        generation = nextGeneration
    }

    mutating func request(_ request: HomeSidebarRequest, detailBackground: NSImage? = nil) {
        // A slide can finish before its picture arrives. Only the same
        // selection may continue previewing through the palette hand-off.
        if request.moving { pendingSelection = request.selectionID }
        if pendingSelection != request.selectionID ||
            (request.incoming != nil && request.incoming?.image === request.retained?.image) {
            pendingSelection = nil
        }
        requestedTravel = request.moving ? request.travel : .automatic
        if request.moving {
            // The carousel can go directly from A → B to B → C without
            // committing B. Keep B while C loads during the second slide.
            // A missing original poster may be showing a neutral or retained
            // detail background. The cancelled poster can still identify the
            // visible pair, even though the new destination has no image.
            if isTransitioning, request.travel == .redirect || (animation.returning && progress == 0),
               (request.incoming != nil && request.incoming?.image === departing?.image) ||
               request.departing?.represents(arriving) == true {
                animation.reverse()
                generation &+= 1
            }
            requested = request.incoming ?? arriving
        } else {
            // Only a settled, missing poster falls back to the last palette.
            requested = pendingSelection != nil ? request.incoming ?? request.retained : request.retained
        }
        // Non-hero details use the window gradient under the navigation tint.
        // Freeze its small field while the window changes underneath the fade.
        if !isTransitioning, origin == nil, requested != nil, let detailBackground {
            self.detailBackground = detailBackground
            detailColor = ArtworkColorSamples(image: detailBackground, maximumDimension: 12)?.navigationColor
        }
        if !isTransitioning { advance() }
    }

    mutating func finish(_ generation: Int) {
        guard generation == self.generation else { return }
        if animation.returning { destination = origin } else { origin = destination }
        animation = .init()
        if origin != nil { detailColor = nil; detailBackground = nil }
        advance()
    }

    func canDrive(_ token: Int) -> Bool {
        token == generation && isTransitioning && animation.canStart(token)
    }

    mutating func drive(_ token: Int) {
        guard token == generation, isTransitioning else { return }
        animation.start(token)
    }

    mutating func completeDrive(_ token: Int) {
        guard animation.completed(token) else { return }
        finish(generation)
    }

    private mutating func advance() {
        guard requested?.image !== destination?.image else { return }
        animation = .init(requestedTravel == .redirect ? .manual : requestedTravel)
        destination = requested
        generation &+= 1
    }
}

struct HomeSidebarWash: View {
    let request: HomeSidebarRequest
    let viewport: HomeSidebarViewport
    let inkChanged: (DetailArtworkTone?) -> Void
    @State private var dissolve: HomeSidebarDissolve

    init(request: HomeSidebarRequest, viewport: HomeSidebarViewport,
         inkChanged: @escaping (DetailArtworkTone?) -> Void) {
        self.request = request
        self.viewport = viewport
        self.inkChanged = inkChanged
        _dissolve = State(initialValue: HomeSidebarDissolve(retained: request.retained))
    }

    var body: some View {
        HomeSidebarBlend(dissolve: dissolve, viewport: viewport, progress: dissolve.progress, inkChanged: inkChanged)
            .onChange(of: request, initial: true) { old, request in
                withTransaction(Transaction(animation: nil)) {
                    if old.retained != nil && request.retained == nil {
                        dissolve.resetToDetail()
                    }
                    dissolve.request(request, detailBackground: request.detailBackground ?? old.detailBackground)
                }
            }
            .task(id: dissolve.generation) { [generation = dissolve.generation] in
                guard dissolve.canDrive(generation) else { return }
                if dissolve.needsLayout { await Task.yield() }
                guard !Task.isCancelled, dissolve.canDrive(generation) else { return }
                withAnimation(dissolve.travel.animation, completionCriteria: .removed) {
                    dissolve.drive(generation)
                } completion: {
                    withTransaction(Transaction(animation: nil)) {
                        dissolve.completeDrive(generation)
                    }
                }
            }
            .onDisappear { inkChanged(nil) }
    }
}

/// SwiftUI interpolates the image opacities directly. Keep only the discrete
/// text-colour decision on the frame clock, outside the picture hierarchy.
private struct HomeInkObserver<Ink: Equatable>: View, Animatable {
    var animatableData: Double
    let ink: (Double) -> Ink
    let inkChanged: (Ink) -> Void

    var body: some View {
        Color.clear
            .onChange(of: ink(animatableData), initial: true) { _, value in
                withTransaction(Transaction(animation: nil)) { inkChanged(value) }
            }
    }
}

/// Poster-to-poster transitions animate only this narrow surface. A
/// crossover is needed solely when entering or leaving a neutral background.
struct HomeSidebarBlend: View {
    let dissolve: HomeSidebarDissolve
    let viewport: HomeSidebarViewport
    var progress: Double
    let inkChanged: (DetailArtworkTone?) -> Void
    private let inkSamples: (start: SeatChromeRGB, end: SeatChromeRGB)?

    init(dissolve: HomeSidebarDissolve, viewport: HomeSidebarViewport, progress: Double,
         inkChanged: @escaping (DetailArtworkTone?) -> Void) {
        self.dissolve = dissolve
        self.viewport = viewport
        self.progress = progress
        self.inkChanged = inkChanged
        if dissolve.origin?.sidebarTone != dissolve.destination?.sidebarTone {
            inkSamples = (dissolve.origin?.sample(in: viewport) ?? dissolve.detailColor ?? HomeShelfArtwork.neutralColor,
                          dissolve.destination?.sample(in: viewport) ?? HomeShelfArtwork.neutralColor)
        } else {
            inkSamples = nil
        }
    }

    var tone: DetailArtworkTone? { tone(at: progress) }

    private func tone(at progress: Double) -> DetailArtworkTone? {
        guard dissolve.isTransitioning else { return dissolve.origin?.sidebarTone }
        guard let inkSamples, progress > 0 else { return dissolve.origin?.sidebarTone ?? .dark }
        if progress >= 1 { return dissolve.destination?.sidebarTone ?? .dark }
        return inkSamples.start.prefersDarkInk(blendingTo: inkSamples.end, progress: progress) ? .light : .dark
    }

    private func slice(of field: HomeSidebarField) -> some View {
        let size = viewport.scaledSize(for: field.image.size)
        return Image(nsImage: field.sidebarImage).resizable().interpolation(.high)
            .frame(width: size.width, height: size.height)
            .frame(width: viewport.width, height: viewport.windowSize.height, alignment: .leading)
            .clipped()
    }

    var body: some View {
        ZStack {
            // A retained detail uses the ordinary navigation surface over
            // the window field. Keep that tint under the first arriving poster.
            if dissolve.isTransitioning && (dissolve.origin == nil || dissolve.destination == nil) {
                if let background = dissolve.detailBackground {
                    HomeAtmosphereBackground(blurredBackground: background)
                        .frame(width: viewport.windowSize.width, height: viewport.windowSize.height)
                        .frame(width: viewport.width, alignment: .leading)
                        .clipped()
                }
                Color.clear.seatSurface(role: .navigation, cornerRadius: 0)
            }
            if let origin = dissolve.origin {
                slice(of: origin).opacity(dissolve.destination == nil ? 1 - progress : 1)
            }
            if dissolve.isTransitioning, let destination = dissolve.destination {
                slice(of: destination).opacity(progress)
            }
        }
        .frame(width: viewport.width, height: viewport.windowSize.height)
        .background {
            // Ordinary poster pairs share the same sidebar ink, so the
            // observer has no animated value to update during those fades.
            HomeInkObserver(animatableData: inkSamples == nil ? 0 : progress,
                            ink: tone(at:), inkChanged: inkChanged)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct HomeShelfArtworkKey: PreferenceKey {
    static let defaultValue = HomeShelfArtwork()

    static func reduce(value: inout HomeShelfArtwork, nextValue: () -> HomeShelfArtwork) {
        let next = nextValue()
        value.outgoing = next.outgoing ?? value.outgoing
        value.incoming = next.incoming ?? value.incoming
        value.progress = min(value.progress, next.progress)
        value.sidebarVisible = value.sidebarVisible || next.sidebarVisible
        value.sidebarSelection = next.sidebarSelection ?? value.sidebarSelection
        value.movesSidebar = value.movesSidebar || next.movesSidebar
        if next.movesSidebar {
            value.sidebarTravel = next.sidebarTravel
            value.returning = next.returning
        }
        value.contentBounds = next.contentBounds ?? value.contentBounds
    }
}

/// Shelf controls stay mounted and receive the incoming artwork at the
/// crossover, including the midpoint handoff between like-coloured posters.
struct HomeShelfWash: View {
    let heroSize: CGSize
    let canvasHeight: CGFloat
    let artwork: HomeShelfArtwork
    let inkChanged: (HomeArtworkSnapshot?) -> Void

    var body: some View {
        HomeArtworkWash(appearance: artwork.outgoing?.homeAppearance ?? .neutral, heroSize: heroSize, canvasHeight: canvasHeight)
            .overlay {
                HomeArtworkWash(appearance: artwork.incoming?.homeAppearance ?? .neutral, heroSize: heroSize, canvasHeight: canvasHeight)
                    // Fade the prepared surface once, including its canvas.
                    .compositingGroup()
                    .opacity(artwork.progress)
            }
            .background {
                HomeInkObserver(animatableData: artwork.progress, ink: artwork.dominant(at:),
                                inkChanged: inkChanged)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
    }
}

struct HomeArtworkPreferenceKey: PreferenceKey {
    static var defaultValue: HomeArtworkSnapshot? = nil
    static func reduce(value: inout HomeArtworkSnapshot?, nextValue: () -> HomeArtworkSnapshot?) {
        // Only the current hero opts in; unrelated posters contribute nil.
        if let next = nextValue() { value = next }
    }
}

enum HomeAtmosphereArtwork {
    static let maximumDimension = 160

    private static func bitmap(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    static func thumbnail(from image: NSImage) -> NSImage? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              source.width > 0, source.height > 0 else { return nil }
        let scale = min(1, Double(maximumDimension) / Double(max(source.width, source.height)))
        let width = max(1, Int((Double(source.width) * scale).rounded()))
        let height = max(1, Int((Double(source.height) * scale).rounded()))
        guard let context = bitmap(width: width, height: height) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let thumbnail = context.makeImage() else { return nil }
        return NSImage(cgImage: thumbnail, size: NSSize(width: width, height: height))
    }

    private static func gaussianKernel(pixels: Int, displayedPoints: CGFloat) -> [Float] {
        let sigma = 80 * Double(pixels) / displayedPoints
        let radius = Int(ceil(3 * sigma))
        let weights = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * sigma * sigma))) }
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }

    /// Each axis stretches independently to the window. Blur once at the
    /// default window scale, extending edge colours to avoid dark borders.
    static func blurredBackground(from thumbnail: NSImage) -> NSImage? {
        guard let source = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil),
              source.width > 0, source.height > 0, max(source.width, source.height) <= maximumDimension else { return nil }
        let width = source.width, height = source.height
        let size = CGSize(width: width, height: height)
        guard let input = bitmap(width: width, height: height), let inputData = input.data,
              let output = bitmap(width: width, height: height), let outputData = output.data else { return nil }
        input.draw(source, in: CGRect(origin: .zero, size: size))
        let horizontal = gaussianKernel(pixels: width, displayedPoints: MainWindowGeometry.preferredSize.width)
        let vertical = gaussianKernel(pixels: height, displayedPoints: MainWindowGeometry.preferredSize.height)
        var src = vImage_Buffer(data: inputData, height: UInt(height), width: UInt(width), rowBytes: input.bytesPerRow)
        var dst = vImage_Buffer(data: outputData, height: UInt(height), width: UInt(width), rowBytes: output.bytesPerRow)
        let status = vImageSepConvolve_ARGB8888(&src, &dst, nil, 0, 0, horizontal, UInt32(horizontal.count),
                                               vertical, UInt32(vertical.count), 0, nil, vImage_Flags(kvImageEdgeExtend))
        // Both bitmaps are packed premultiplied RGBA. A transparent result
        // must leave the last successful background in place.
        let bytes = outputData.assumingMemoryBound(to: UInt8.self)
        guard status == kvImageNoError, stride(from: 3, to: width * height * 4, by: 4).contains(where: { bytes[$0] > 0 }),
              let result = output.makeImage() else { return nil }
        return NSImage(cgImage: result, size: size)
    }
}

/// Low-resolution sRGB samples retain broad bands of colour without depicting faces or text.
struct ArtworkColorSamples: Equatable {
    private let width: Int
    private let height: Int
    let pixels: [SeatChromeRGB]
    let hasVisiblePixels: Bool

    // Approximate the leading heading on the field stretched through the
    // first row. Sample once per loaded image, never during interpolation.
    var headingColor: SeatChromeRGB { pixels[(height * 2 / 3) * width + width / 10] }

    /// The sharp picture and the readable field can have opposite tones.
    /// Keep a small map of the top edge, computed once per decoded picture.
    func titleBand(darkInk: Bool) -> ToolbarTitleBand? {
        let rows = max(1, (height + 9) / 10)
        let columns = (0..<width).map { x in
            (0..<rows).contains { y in
                let background = pixels[y * width + x].relativeLuminance + 0.05
                return (darkInk ? background / 0.05 : 1.05 / background) < 4.5
            }
        }
        guard columns.contains(true) else { return nil }
        return ToolbarTitleBand(aspect: CGFloat(width) / CGFloat(height), columns: columns)
    }

    // The window gradients and navigation tint leave roughly 14% of the
    // detail colour at the upper rows (white renders at ~52/255 over 16/255).
    var navigationColor: SeatChromeRGB {
        let source = pixels[(height / 5) * width + width / 10]
        let base = HomeShelfArtwork.neutralColor
        return SeatChromeRGB(red: base.red + 0.14 * source.red, green: base.green + 0.14 * source.green,
                             blue: base.blue + 0.14 * source.blue)
    }

    // The sidebar is left-aligned and vertically centred. Weight partial
    // cells in the thumbnail so the ink threshold tracks the visible slice.
    func leadingColor(widthFraction: CGFloat, heightFraction: CGFloat) -> SeatChromeRGB {
        let w = CGFloat(width) * widthFraction, h = CGFloat(height) * heightFraction
        let crop = CGRect(x: 0, y: (CGFloat(height) - h) / 2, width: w, height: h)
        var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
        for (index, pixel) in pixels.enumerated() {
            let part = CGRect(x: index % width, y: index / width, width: 1, height: 1).intersection(crop)
            guard !part.isEmpty else { continue }
            let weight = Double(part.width * part.height)
            red += pixel.red * weight
            green += pixel.green * weight
            blue += pixel.blue * weight
            count += weight
        }
        guard count > 0 else { return HomeShelfArtwork.neutralColor }
        return SeatChromeRGB(red: red / count, green: green / count, blue: blue / count)
    }
    private static let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    init?(image: NSImage, maximumDimension: Int) {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              source.width > 0, source.height > 0, maximumDimension > 0 else { return nil }
        let scale = min(1, Double(maximumDimension) / Double(max(source.width, source.height)))
        width = max(1, Int((Double(source.width) * scale).rounded()))
        height = max(1, Int((Double(source.height) * scale).rounded()))
        guard let context = Self.context(width: width, height: height), let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var visible = false
        var samples: [SeatChromeRGB] = []
        for index in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = Double(bytes[index + 3]) / 255
            visible = visible || alpha > 0
            // Quartz supplies premultiplied RGBA. Composite transparency on neutral grey.
            let neutral = 0.5 * (1 - alpha)
            samples.append(SeatChromeRGB(red: Double(bytes[index]) / 255 + neutral,
                                            green: Double(bytes[index + 1]) / 255 + neutral,
                                            blue: Double(bytes[index + 2]) / 255 + neutral))
        }
        hasVisiblePixels = visible
        pixels = samples
    }

    func image(mapping: (SeatChromeRGB) -> SeatChromeRGB) -> NSImage? {
        guard let context = Self.context(width: width, height: height), let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for (offset, pixel) in pixels.enumerated() {
            let color = mapping(pixel)
            let index = offset * 4
            bytes[index] = UInt8(color.red * 255)
            bytes[index + 1] = UInt8(color.green * 255)
            bytes[index + 2] = UInt8(color.blue * 255)
            bytes[index + 3] = 255
        }
        guard let field = context.makeImage() else { return nil }
        return NSImage(cgImage: field, size: NSSize(width: width, height: height))
    }

    private static func context(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                         bytesPerRow: width * 4, space: space, bitmapInfo: format)
    }
}

struct HomeAtmospherePolicy: Equatable {
    let showsArtwork: Bool
    let allowsAnimation: Bool
    init(reduceTransparency: Bool, increasedContrast: Bool, reduceMotion: Bool) {
        showsArtwork = !reduceTransparency && !increasedContrast
        allowsAnimation = !reduceMotion && showsArtwork
    }
}

struct HomeAtmosphereBackground: View {
    let blurredBackground: NSImage?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private var policy: HomeAtmospherePolicy {
        HomeAtmospherePolicy(reduceTransparency: reduceTransparency,
                             increasedContrast: contrast == .increased, reduceMotion: reduceMotion)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                SeatStyle.background
                if policy.showsArtwork, let blurredBackground {
                    Image(nsImage: blurredBackground).resizable().interpolation(.high)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .overlay {
                            LinearGradient(colors: [.black.opacity(0.25), .clear], startPoint: .top, endPoint: .bottom)
                        }
                        .overlay {
                            LinearGradient(stops: [
                                .init(color: SeatStyle.background.opacity(0), location: 0),
                                .init(color: SeatStyle.background.opacity(0.52), location: 0.4),
                                .init(color: SeatStyle.background, location: 0.82)
                            ], startPoint: .top, endPoint: .bottom)
                        }
                        .id(ObjectIdentifier(blurredBackground))
                        .transition(.opacity)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        // A missing/invalidated scope clears immediately. Only a newly accepted
        // image fades in; old-account images never linger in an exit transition.
        .animation(blurredBackground != nil && policy.allowsAnimation ? .easeInOut(duration: 0.3) : nil,
                   value: blurredBackground.map(ObjectIdentifier.init))
        .transaction { transaction in
            if blurredBackground == nil || !policy.allowsAnimation {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
