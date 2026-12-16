import AppKit
import ImageIO
import SwiftUI
import SeatCore

actor PosterRequestGate {
    static let shared = PosterRequestGate()
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var waitingCount: Int { waiters.count }
    init(limit: Int = 4) { self.limit = max(1, limit) }
    func acquire() async {
        if active < limit { active += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { active -= 1 } else { waiters.removeFirst().resume() }
    }
}

@MainActor
final class PosterCache {
    static let shared = PosterCache()
    // The server may have fallen back to a later candidate. Keep the
    // identity of the pixels that actually decoded, including on cache hits.
    final class Entry {
        let image: NSImage
        let source: MediaArtworkSource
        let logoInk: LogoInk?
        init(image: NSImage, source: MediaArtworkSource, logoInk: LogoInk? = nil) {
            self.image = image
            self.source = source
            self.logoInk = logoInk
        }
    }
    struct LogoInk {
        let isLight: Bool
        let requiresOutline: Bool
    }
    private struct VisibleLogo {
        let connectionID: UUID
        let key: NSString
        weak var entry: Entry?
    }
    private struct LogoRequest {
        let connectionID: UUID
        let task: Task<Entry?, Never>
        var subscribers = 0
    }
    private let cache = NSCache<NSString, Entry>()
    private var visibleLogo: VisibleLogo?
    private var pendingLogos: [String: LogoRequest] = [:]
    private var connectionGenerations: [String: UUID] = [:]
    private let gate: PosterRequestGate
    init(gate: PosterRequestGate = .shared) {
        self.gate = gate
        cache.countLimit = 100; cache.totalCostLimit = 80 * 1024 * 1024
    }
    func remove(connectionID: UUID) {
        let id = connectionID.uuidString
        connectionGenerations[id] = UUID()
        if visibleLogo?.connectionID == connectionID { visibleLogo = nil }
        for (key, request) in pendingLogos where request.connectionID == connectionID {
            request.task.cancel()
            pendingLogos[key] = nil
        }
        // Revocation is infrequent. Clearing this bounded cache avoids retaining an unbounded
        // index of every image key ever seen after NSCache has already evicted the image.
        cache.removeAllObjects()
    }
    func load(key: String, item: MediaItem, client: MediaServerClient,
              role: MediaArtworkRole = .poster, requestWidth: Int = 600) async -> NSImage? {
        await load(key: key, sources: item.artworkSources(for: role), client: client,
                   role: role, requestWidth: requestWidth)
    }

    func load(key: String, sources: [MediaArtworkSource], client: MediaServerClient,
              role: MediaArtworkRole, requestWidth: Int) async -> NSImage? {
        await loadEntry(key: key, sources: sources, client: client, role: role, requestWidth: requestWidth)?.image
    }

    func loadEntry(key: String, sources: [MediaArtworkSource], client: MediaServerClient,
                   role: MediaArtworkRole, requestWidth: Int) async -> Entry? {
        try? await requestEntry(key: key, sources: sources, client: client, role: role, requestWidth: requestWidth)
    }

    private func cacheKey(_ key: String, connection: ServerConnection, role: MediaArtworkRole,
                          width: Int, sources: [MediaArtworkSource]) -> NSString {
        // Keep role, size and identity even if a caller reuses its local key.
        String(reflecting: [key, connection.id.uuidString, connection.serverID, connection.userID,
            connection.baseURL.absoluteString, role.rawValue, String(width),
            String(reflecting: sources.map(\.cacheComponents))]) as NSString
    }

    func cachedLogo(key: String, connection: ServerConnection, sources: [MediaArtworkSource]) -> Entry? {
        let id = cacheKey(key, connection: connection, role: .logo,
                          width: MediaArtworkRole.logo.maximumWidth, sources: sources)
        if visibleLogo?.key == id, let entry = visibleLogo?.entry { return entry }
        return cache.object(forKey: id)
    }

    // NSCache may evict the wordmark while the banner still owns it. Only
    // bridge the current display, without extending its image's lifetime.
    func rememberVisibleLogo(_ entry: Entry, key: String, connection: ServerConnection) {
        let id = cacheKey(key, connection: connection, role: .logo,
                          width: MediaArtworkRole.logo.maximumWidth, sources: [entry.source])
        visibleLogo = VisibleLogo(connectionID: connection.id, key: id, entry: entry)
    }

    // Cancel an abandoned slide's request without cancelling the same
    // rendition still in use by a newly mounted detail.
    func loadLogo(key: String, sources: [MediaArtworkSource], client: MediaServerClient) async -> Entry? {
        guard !Task.isCancelled else { return nil }
        let width = MediaArtworkRole.logo.maximumWidth
        let id = cacheKey(key, connection: client.connection, role: .logo, width: width, sources: sources) as String
        let task = pendingLogos[id]?.task ?? Task {
            await self.loadEntry(key: key, sources: sources, client: client, role: .logo, requestWidth: width)
        }
        pendingLogos[id, default: LogoRequest(connectionID: client.connection.id, task: task)].subscribers += 1
        return await withTaskCancellationHandler {
            let result = await task.value
            if pendingLogos[id]?.task == task { pendingLogos[id] = nil }
            return Task.isCancelled || task.isCancelled ? nil : result
        } onCancel: {
            Task { @MainActor in
                guard self.pendingLogos[id]?.task == task else { return }
                self.pendingLogos[id]?.subscribers -= 1
                if self.pendingLogos[id]?.subscribers == 0 {
                    self.pendingLogos[id] = nil
                    task.cancel()
                }
            }
        }
    }

    // A cached Backdrop can supersede a smaller Thumb, but not vice versa.
    // Check the same key and priority limit as the pending detail request.
    func cachedDetailSource(for item: MediaItem, model: ApplicationModel,
                            through preview: MediaArtworkSource) -> MediaArtworkSource? {
        let sources = item.artworkSources(for: .detailBackdrop)
        guard let connection = model.connection, let limit = sources.firstIndex(of: preview) else { return nil }
        let width = MediaArtworkRole.detailBackdrop.maximumWidth
        let key = MediaPoster.requestKey(model: model, item: item, role: .detailBackdrop, requestWidth: width)
        let id = cacheKey(key, connection: connection, role: .detailBackdrop, width: width, sources: sources)
        guard let entry = cache.object(forKey: id), sources[...limit].contains(entry.source) else { return nil }
        return entry.source
    }

    // Detail distinguishes an unavailable upgrade from an explicit access
    // denial, which must clear even a previously successful preview.
    func requestEntry(key: String, sources: [MediaArtworkSource], client: MediaServerClient,
                      role: MediaArtworkRole, requestWidth: Int, through lastSource: MediaArtworkSource? = nil) async throws -> Entry? {
        let width = role.boundedWidth(requestWidth)
        guard !sources.isEmpty, !Task.isCancelled else { return nil }
        // The preview limits acceptable fallbacks, not cache identity. A
        // successful upgrade must remain reusable by an ordinary detail.
        var allowed = sources[...]
        if let lastSource {
            guard let index = sources.firstIndex(of: lastSource) else { return nil }
            allowed = sources[...index]
        }
        let connection = client.connection
        let connectionID = connection.id.uuidString
        let generation = connectionGenerations[connectionID]
        let id = cacheKey(key, connection: connection, role: role, width: width, sources: sources)
        if let found = cache.object(forKey: id), allowed.contains(found.source) { return found }
        await gate.acquire()
        let entry: Entry?
        do {
            entry = try await loadAcquired(sources: allowed, client: client, role: role, width: width,
                                           connectionID: connectionID, generation: generation)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        guard !Task.isCancelled, connectionGenerations[connectionID] == generation, let entry else { return nil }
        let cost = Int(entry.image.size.width * entry.image.size.height * 4)
        cache.setObject(entry, forKey: id, cost: cost)
        return entry
    }

    private func loadAcquired(sources: ArraySlice<MediaArtworkSource>, client: MediaServerClient,
                              role: MediaArtworkRole, width: Int,
                              connectionID: String, generation: UUID?) async throws -> Entry? {
        for artwork in sources {
            // Revocation and cancellation also gate each fallback request.
            guard !Task.isCancelled, connectionGenerations[connectionID] == generation else { return nil }
            let data: Data
            do {
                guard let loaded = try await client.imageData(source: artwork, width: width, role: role) else { continue }
                data = loaded
            } catch MediaServerError.httpStatus(let status) where status == 404 || status == 410 {
                continue
            } catch MediaServerError.httpStatus(let status) where status == 401 || status == 403 {
                throw MediaServerError.httpStatus(status)
            } catch { return nil }
            guard !Task.isCancelled, connectionGenerations[connectionID] == generation else { return nil }
            guard let (thumbnail, ink) = await Self.decode(data, width: width, role: role) else { continue }
            guard !Task.isCancelled, connectionGenerations[connectionID] == generation else { return nil }
            let image = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
            return Entry(image: image, source: artwork, logoInk: ink)
        }
        return nil
    }

    // Keep the request gate held during ImageIO work. Decode on the generic
    // executor rather than deferring decompression to the first UI frame.
    nonisolated private static func decode(_ data: Data, width: Int, role: MediaArtworkRole) async -> (CGImage, LogoInk?)? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: width,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        // Compatible servers can mislabel portrait images as Backdrop/Thumb.
        if role.isLandscape && Double(thumbnail.width) / Double(thumbnail.height) < 1.33 { return nil }
        guard role == .logo else { return (thumbnail, nil) }
        guard let ink = logoInk(thumbnail) else { return nil }
        return (thumbnail, ink)
    }

    // Sample once at decode time. Ink with insufficient contrast even against
    // a local light or dark outline leaves the text title in place.
    nonisolated private static func logoInk(_ image: CGImage) -> LogoInk? {
        let width = 80, height = 40
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        // Test against the actual field limits first, then pure black and
        // white. Middle tones frequently need an outline on either field.
        let onDarkField = 4.5 * (DetailArtworkAppearance.maximumDarkLuminance + 0.05) - 0.05
        let onLightField = (pow((0.63 + 0.055) / 1.055, 2.4) + 0.05) / 4.5 - 0.05
        var transparent = 0, visible = 0, bright = 0, dark = 0, blackEdge = 0, whiteEdge = 0
        for index in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = pixels[index + 3]
            if alpha < 32 { transparent += 1 }
            guard alpha >= 96 else { continue }
            visible += 1
            // Premultiplied color models the visible ink over a dark background.
            let color = SeatChromeRGB(red: Double(pixels[index]) / 255,
                                         green: Double(pixels[index + 1]) / 255,
                                         blue: Double(pixels[index + 2]) / 255)
            let blackLuminance = color.relativeLuminance
            if blackLuminance >= onDarkField { bright += 1 }
            if blackLuminance >= 4.5 * 0.05 - 0.05 { blackEdge += 1 }
            // Evaluate dark ink over white, including partial transparency.
            let white = 1 - Double(alpha) / 255
            let onWhite = SeatChromeRGB(red: color.red + white, green: color.green + white, blue: color.blue + white)
            let whiteLuminance = onWhite.relativeLuminance
            if whiteLuminance <= onLightField { dark += 1 }
            if whiteLuminance <= 1.05 / 4.5 - 0.05 { whiteEdge += 1 }
        }
        let minimumArea = width * height / 50
        guard transparent >= minimumArea, visible >= minimumArea else { return nil }
        if bright * 2 >= visible { return LogoInk(isLight: true, requiresOutline: false) }
        if dark * 2 >= visible { return LogoInk(isLight: false, requiresOutline: false) }
        if blackEdge * 2 >= visible { return LogoInk(isLight: true, requiresOutline: true) }
        if whiteEdge * 2 >= visible { return LogoInk(isLight: false, requiresOutline: true) }
        return nil
    }
}

struct MediaPoster: View {
    @ObservedObject var model: ApplicationModel
    let item: MediaItem
    var role: MediaArtworkRole = .poster
    var requestWidth: Int = 600
    var landscapeContentMode: ContentMode = .fit
    var showsPlaceholder = true
    var reportsHomeArtwork = false
    var heroCanvasHeight: CGFloat? = nil
    // Preloaded and departing carousel slides keep the same request identity,
    // but only the currently displayed slide may tint the surrounding window.
    var contributesHomeArtwork = true
    @State private var entry: PosterCache.Entry?
    @State private var loadedKey: String?
    @State private var homeArtwork: HomeArtworkSnapshot?
    @MainActor static func requestKey(model: ApplicationModel, item: MediaItem, role: MediaArtworkRole,
                                      requestWidth: Int, libraryID: String = "") -> String {
        String(reflecting: [model.connection?.id.uuidString ?? "", model.connection?.serverID ?? "",
            model.connection?.userID ?? "", model.connection?.baseURL.absoluteString ?? "", model.posterRevision.uuidString,
            item.id, role.rawValue, String(role.boundedWidth(requestWidth)),
            libraryID,
            String(reflecting: item.artworkSources(for: role).map(\.cacheComponents))])
    }
    private var key: String {
        Self.requestKey(model: model, item: item, role: role, requestWidth: requestWidth,
                        libraryID: reportsHomeArtwork ? model.selectedLibraryID : "")
    }
    // Keep the bitmap cache key stable when another library loses access.
    // Each displayed recommendation must still report under the current grant.
    private struct LoadID: Equatable {
        let key: String
        let homeAccess: UUID?
    }
    private var loadID: LoadID {
        let allowed = reportsHomeArtwork && model.canBrowseCurrentMedia && model.selectedLibrary != nil
        return LoadID(key: key, homeAccess: allowed ? model.windowArtworkRevision : nil)
    }
    private var reportedHomeArtwork: HomeArtworkSnapshot? {
        guard reportsHomeArtwork, contributesHomeArtwork, role == .landscape,
              let homeArtwork, homeArtwork.accessRevision == loadID.homeAccess,
              homeArtwork.isCurrent(requestKey: key, scope: HomeArtworkScope(model: model)) else { return nil }
        return homeArtwork
    }
    var body: some View {
        let request = loadID
        let mayLoad = !reportsHomeArtwork || request.homeAccess != nil
        MediaPosterContent(image: mayLoad && loadedKey == request.key ? entry?.image : nil,
                           pending: mayLoad && loadedKey != request.key && model.connection != nil && !item.artworkSources(for: role).isEmpty,
                           item: item, role: role, landscapeContentMode: landscapeContentMode,
                           showsPlaceholder: showsPlaceholder, heroCanvasHeight: heroCanvasHeight)
        .task(id: request) {
            guard !Task.isCancelled, request == loadID else { return }
            if loadedKey != request.key || !mayLoad { entry = nil; loadedKey = nil }
            homeArtwork = nil
            let requestScope = HomeArtworkScope(model: model)
            guard mayLoad, !item.artworkSources(for: role).isEmpty, let connection = model.connection,
                  let client = try? model.client(for: connection) else { loadedKey = request.key; return }
            if entry == nil {
                let loaded = await PosterCache.shared.loadEntry(key: request.key, sources: item.artworkSources(for: role),
                                                                client: client, role: role, requestWidth: requestWidth)
                guard !Task.isCancelled, request == loadID else { return }
                entry = loaded
            }
            loadedKey = request.key
            if let access = request.homeAccess, role == .landscape {
                homeArtwork = HomeArtworkSnapshot.make(scope: requestScope, itemID: item.id, requestKey: request.key,
                                                       loadedKey: request.key, image: entry?.image, accessRevision: access)
                homeArtwork?.original = entry
            }
        }
        .preference(key: HomeArtworkPreferenceKey.self, value: reportedHomeArtwork)
    }
}

struct MediaPosterContent: View {
    let image: NSImage?
    let pending: Bool
    let item: MediaItem
    var role: MediaArtworkRole = .poster
    var landscapeContentMode: ContentMode = .fit
    var showsPlaceholder = true
    var heroCanvasHeight: CGFloat? = nil

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                LinearGradient(colors: [Color(red: 0.16, green: 0.20, blue: 0.23), SeatStyle.panel], startPoint: .topLeading, endPoint: .bottomTrailing)
                if let image, let heroCanvasHeight {
                    FilmHeroImage(image: image, size: geometry.size, canvasHeight: heroCanvasHeight)
                } else if let image {
                    Image(nsImage: image).resizable()
                        .aspectRatio(contentMode: role.isLandscape ? landscapeContentMode : .fill)
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                } else if showsPlaceholder, pending {
                    ShelfRefreshSkeleton.fill
                        .accessibilityHidden(true)
                } else if showsPlaceholder {
                    VStack(spacing: 12) {
                        Image(systemName: "film").font(.system(size: 30, weight: .ultraLight))
                            .foregroundStyle(Color.white.opacity(0.5))
                        Text(role == .landscape ? "暂无横版海报" : "暂无海报").font(.system(size: 10))
                            .foregroundStyle(SeatChrome.tertiaryText)
                    }
                }
            }
        }
        .accessibilityLabel("\(item.name) 海报")
    }
}
