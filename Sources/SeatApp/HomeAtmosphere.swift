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
        guard let connection = model.connection, !requiresLibrary || !model.selectedLibraryID.isEmpty else { return nil }
        self.init(connectionID: connection.id, serverID: connection.serverID, userID: connection.userID,
                  baseURL: connection.baseURL.absoluteString, libraryID: model.selectedLibraryID,
                  posterRevision: model.posterRevision)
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
    let homeAppearance: DetailArtworkAppearance
    let headingColor: SeatChromeRGB
    let sidebarField: HomeSidebarField?
    var selectionID: UUID?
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
        let appearance = DetailArtworkAppearance.readableField(from: blurredBackground, maximumDimension: 64, liftShadows: true)
        let samples = appearance.colorField.flatMap { ArtworkColorSamples(image: $0, maximumDimension: 12) }
        let sidebar = appearance.colorField.map {
            HomeSidebarField(image: $0, tone: appearance.tone, samples: samples)
        }
        return Self(imageID: imageID, accessRevision: accessRevision, requestKey: requestKey,
                    image: backdrop, blurredBackground: blurredBackground,
                    homeAppearance: appearance, headingColor: samples?.headingColor ?? HomeShelfArtwork.neutralColor,
                    sidebarField: sidebar)
    }

    func matches(scope current: HomeArtworkScope?) -> Bool { scope == current }
    func isCurrent(requestKey currentKey: String, scope currentScope: HomeArtworkScope?) -> Bool {
        requestKey == currentKey && matches(scope: currentScope)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scope == rhs.scope && lhs.accessRevision == rhs.accessRevision && lhs.itemID == rhs.itemID &&
            lhs.requestKey == rhs.requestKey && lhs.image === rhs.image && lhs.selectionID == rhs.selectionID
    }
}

/// The hero and the shelves use the same coordinate system. Preserve the
/// horizontal crop of the sharp image and spread its lower colours down
/// through the first row, then ease into a matching light or dark canvas.
struct HomeArtworkWash: View {
    let appearance: DetailArtworkAppearance
    let heroSize: CGSize

    var body: some View {
        let canvas = appearance.isLight ? Color(white: 0.94) : Color(red: 0.10, green: 0.11, blue: 0.14)
        (appearance.hasArtwork ? canvas : SeatStyle.background).overlay(alignment: .top) {
            if let field = appearance.colorField {
                let width = max(heroSize.width, heroSize.height * field.size.width / field.size.height)
                let height = max(heroSize.height, heroSize.width * field.size.height / field.size.width)
                let reach: CGFloat = 390
                let extent = heroSize.height + reach
                Image(nsImage: field).resizable().interpolation(.high)
                    .frame(width: width, height: height + reach)
                    .frame(width: heroSize.width, height: extent)
                    .clipped()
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
    var movesSidebar = false
    var contentBounds: Anchor<CGRect>?

    /// Opposite themes need a discrete ink change. Compare black and white
    /// against the local blend, since a half-blue, half-white field still
    /// calls for dark ink, whereas half-black, half-beige can need white.
    var dominant: HomeArtworkSnapshot? {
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

    func sample(in viewport: HomeSidebarViewport) -> SeatChromeRGB {
        let size = viewport.scaledSize(for: image.size)
        guard let samples, size.width > 0, size.height > 0 else { return HomeShelfArtwork.neutralColor }
        return samples.leadingColor(widthFraction: viewport.width / size.width,
                                    heightFraction: viewport.windowSize.height / size.height)
    }
}

/// A missing banner falls back to the last accepted window image in the
/// sidebar, even though it has a neutral background on the shelf itself.
struct HomeSidebarBlend {
    let origin: HomeSidebarField
    let destination: HomeSidebarField?
    let viewport: HomeSidebarViewport
    private let inkSamples: (start: SeatChromeRGB, end: SeatChromeRGB)?
    var progress: Double

    init(retained: HomeSidebarField, artwork: HomeShelfArtwork, viewport: HomeSidebarViewport) {
        let target = artwork.movesSidebar ? artwork.incoming?.sidebarField : nil
        origin = target == nil ? retained : artwork.outgoing?.sidebarField ?? retained
        destination = target
        self.viewport = viewport
        progress = target == nil ? 1 : artwork.progress
        if let target, origin.tone != target.tone {
            inkSamples = (origin.sample(in: viewport), target.sample(in: viewport))
        } else {
            inkSamples = nil
        }
    }

    var tone: DetailArtworkTone {
        guard let destination, let inkSamples, progress > 0 else { return origin.tone }
        if progress >= 1 { return destination.tone }
        return inkSamples.start.prefersDarkInk(blendingTo: inkSamples.end, progress: progress) ? .light : .dark
    }
}

struct HomeSidebarWash: View, Animatable {
    var blend: HomeSidebarBlend
    let inkChanged: (DetailArtworkTone?) -> Void

    var animatableData: Double {
        get { blend.progress }
        set { blend.progress = newValue }
    }

    private func slice(of field: HomeSidebarField) -> some View {
        let size = blend.viewport.scaledSize(for: field.image.size)
        return Image(nsImage: field.image).resizable().interpolation(.high)
            .frame(width: size.width, height: size.height)
            .frame(width: blend.viewport.width, height: blend.viewport.windowSize.height, alignment: .leading)
            .clipped()
    }

    var body: some View {
        slice(of: blend.origin)
            .overlay {
                if let destination = blend.destination {
                    slice(of: destination).opacity(blend.progress)
                }
            }
            .onChange(of: blend.destination == nil ? nil : blend.tone, initial: true) { _, tone in
                withTransaction(Transaction(animation: nil)) { inkChanged(tone) }
            }
            .onDisappear { inkChanged(nil) }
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
        value.movesSidebar = value.movesSidebar || next.movesSidebar
        value.contentBounds = next.contentBounds ?? value.contentBounds
    }
}

/// Only this background interpolates per frame. Shelf controls stay mounted
/// and switch ink once, when the incoming picture becomes dominant.
struct HomeShelfWash: View, Animatable {
    let heroSize: CGSize
    var artwork: HomeShelfArtwork
    let inkChanged: (HomeArtworkSnapshot?) -> Void

    var animatableData: Double {
        get { artwork.progress }
        set { artwork.progress = newValue }
    }

    var body: some View {
        HomeArtworkWash(appearance: artwork.outgoing?.homeAppearance ?? .neutral, heroSize: heroSize)
            .overlay {
                HomeArtworkWash(appearance: artwork.incoming?.homeAppearance ?? .neutral, heroSize: heroSize)
                    // Fade the prepared surface once, including its canvas.
                    .compositingGroup()
                    .opacity(artwork.progress)
            }
            .onChange(of: artwork.dominant, initial: true) { _, image in
                withTransaction(Transaction(animation: nil)) { inkChanged(image) }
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
