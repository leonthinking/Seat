import AppKit
import Combine
import ImageIO
import SwiftUI
import SeatCore

// These keys are local to the running process. Lengths keep server-provided
// delimiters unambiguous without reflecting nested arrays on every card update.
private func artworkMemoryKey(_ fields: [String], sources: [MediaArtworkSource]) -> String {
    var key = ""
    key.reserveCapacity(224)
    func append(_ value: String) {
        key += "\(value.utf8.count):"
        key += value
    }
    for field in fields { append(field) }
    for source in sources {
        for component in source.cacheComponents { append(component) }
    }
    return key
}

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
        // The thumbnail, blur and contrast samples belong to this decoded
        // image. Keep at most one ungraded preparation with the cache entry.
        // The snapshot holds only a weak reference back to its original.
        @MainActor private var preparedHero: HomeArtworkSnapshot?

        @MainActor func heroSnapshot(scope: HomeArtworkScope?, itemID: String,
                                     requestKey: String, accessRevision: UUID) -> HomeArtworkSnapshot? {
            if let preparedHero, preparedHero.itemID == itemID,
               preparedHero.accessRevision == accessRevision,
               preparedHero.isCurrent(requestKey: requestKey, scope: scope) {
                return preparedHero
            }
            var snapshot = HomeArtworkSnapshot.make(scope: scope, itemID: itemID, requestKey: requestKey,
                                                    loadedKey: requestKey, image: image, accessRevision: accessRevision)
            snapshot?.original = self
            preparedHero = snapshot
            return snapshot
        }

        let previewKey: ContinuingCache.ArtworkKey?
        var isPreview: Bool { previewKey != nil }
        init(image: NSImage, source: MediaArtworkSource, logoInk: LogoInk? = nil,
             previewKey: ContinuingCache.ArtworkKey? = nil) {
            self.image = image
            self.source = source
            self.logoInk = logoInk
            self.previewKey = previewKey
        }
    }
    struct LogoInk: Equatable {
        let isLight: Bool
        // The lightest acceptable dark field or the darkest acceptable
        // light field, expressed as relative luminance.
        let fieldLimit: Double
        var hasOpposingLetters = false
    }
    private struct VisibleLogo {
        let connectionID: UUID
        let key: NSString
        weak var entry: Entry?
    }
    private struct LogoRequest {
        let connectionID: UUID
        let task: Task<Entry?, Error>
        var subscribers = 0
    }
    private let cache = NSCache<NSString, Entry>()
    let invalidated = PassthroughSubject<UUID, Never>()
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
        invalidated.send(connectionID)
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

    func loadContinuingEntry(key: String, sources: [MediaArtworkSource], client: MediaServerClient,
                             requestWidth: Int, store: ContinuingCache, onPreview: (Entry) -> Void) async -> Entry? {
        await loadBrowseEntry(key: key, sources: sources, client: client, kind: .continuing,
                              requestWidth: requestWidth, store: store, onPreview: onPreview)
    }

    // A disk preview can paint before the network gate opens. It never populates
    // the live image cache or substitutes for a newly denied image.
    func loadBrowseEntry(key: String, sources: [MediaArtworkSource], client: MediaServerClient,
                         kind: ContinuingCache.ArtworkKind, requestWidth: Int, store: ContinuingCache,
                         onPreview: (Entry) -> Void) async -> Entry? {
        guard !Task.isCancelled else { return nil }
        let connection = client.connection
        let generation = connectionGenerations[connection.id.uuidString]
        let width = kind == .logo ? kind.role.maximumWidth : kind.role.boundedWidth(requestWidth)
        let id = cacheKey(key, connection: connection, role: kind.role, width: width, sources: sources)
        let diskKey = ContinuingCache.ArtworkKey(connection: connection, sources: sources, width: width, kind: kind)
        func remember(_ live: Entry, onlyIfMissing: Bool = false) {
            guard let diskKey, !live.isPreview, let index = sources.firstIndex(of: live.source),
                  let image = live.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            store.saveArtwork(image, sourceIndex: index, key: diskKey, onlyIfMissing: onlyIfMissing)
        }
        func memoryHit() -> Entry? {
            if kind == .logo { return cachedLogo(key: key, connection: connection, sources: sources) }
            return cache.object(forKey: id)
        }
        if let hit = memoryHit() {
            // A series detail can warm this same rendition before ContinueCard.
            remember(hit, onlyIfMissing: true)
            return hit
        }
        func current() -> Bool { !Task.isCancelled && connectionGenerations[connection.id.uuidString] == generation }
        var preview: Entry?
        if kind == .logo, let diskKey, visibleLogo?.key == id, visibleLogo?.entry?.previewKey == diskKey {
            preview = visibleLogo?.entry
        } else if let diskKey, let record = await store.loadArtwork(diskKey), sources.indices.contains(record.index), current(),
                  let (image, ink) = await Self.decode(record.data, width: width, role: kind.role), current() {
            // Another surface may have completed its verification during disk I/O.
            if let live = memoryHit() { return live }
            preview = Entry(image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)),
                            source: sources[record.index], logoInk: ink, previewKey: diskKey)
        }
        if let preview { onPreview(preview) }
        guard current() else { return nil }
        func withdraw() {
            if kind == .logo, visibleLogo?.key == id, visibleLogo?.entry?.isPreview == true { visibleLogo = nil }
            if let diskKey { store.removeArtwork(diskKey) }
        }
        do {
            let live: Entry?
            if kind == .logo {
                live = try await requestLogo(key: key, sources: sources, client: client)
            } else {
                live = try await requestEntry(key: key, sources: sources, client: client,
                                              role: kind.role, requestWidth: width)
            }
            guard current() else { return nil }
            if let live { remember(live) }
            else if preview != nil { withdraw() }
            return live
        } catch {
            guard current() else { return nil }
            if ServerBrowseFeed.canRetainSnapshot(after: error) { return preview }
            withdraw()
            return nil
        }
    }

    private func cacheKey(_ key: String, connection: ServerConnection, role: MediaArtworkRole,
                          width: Int, sources: [MediaArtworkSource]) -> NSString {
        // Keep role, size and identity even if a caller reuses its local key.
        artworkMemoryKey([key, connection.id.uuidString, connection.serverID, connection.userID,
            connection.baseURL.absoluteString, role.rawValue, String(width)], sources: sources) as NSString
    }

    func cachedLogo(key: String, connection: ServerConnection, sources: [MediaArtworkSource]) -> Entry? {
        let id = cacheKey(key, connection: connection, role: .logo,
                          width: MediaArtworkRole.logo.maximumWidth, sources: sources)
        if visibleLogo?.key == id, let entry = visibleLogo?.entry, !entry.isPreview { return entry }
        return cache.object(forKey: id)
    }

    // A detail opened before verification completes can paint the mounted
    // banner's exact title on frame one. It still joins the live request.
    func displayedLogoPreview(key: String, connection: ServerConnection, sources: [MediaArtworkSource]) -> Entry? {
        let width = MediaArtworkRole.logo.maximumWidth
        guard let entry = visibleLogo?.entry, let previewKey = entry.previewKey,
              visibleLogo?.key == cacheKey(key, connection: connection, role: .logo, width: width, sources: sources),
              previewKey == ContinuingCache.ArtworkKey(connection: connection, sources: sources, width: width, kind: .logo)
        else { return nil }
        return entry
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
        try? await requestLogo(key: key, sources: sources, client: client)
    }

    private func requestLogo(key: String, sources: [MediaArtworkSource], client: MediaServerClient) async throws -> Entry? {
        guard !Task.isCancelled else { return nil }
        let width = MediaArtworkRole.logo.maximumWidth
        let id = cacheKey(key, connection: client.connection, role: .logo, width: width, sources: sources) as String
        let task = pendingLogos[id]?.task ?? Task {
            try await self.requestEntry(key: key, sources: sources, client: client, role: .logo, requestWidth: width)
        }
        pendingLogos[id, default: LogoRequest(connectionID: client.connection.id, task: task)].subscribers += 1
        return try await withTaskCancellationHandler {
            let result = await task.result
            if pendingLogos[id]?.task == task { pendingLogos[id] = nil }
            guard !Task.isCancelled, !task.isCancelled else { return nil }
            return try result.get()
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
        // Reserve the bounded thumbnail, blur and colour samples with a
        // full-size hero. A normal Continue thumbnail does not need them.
        let heroCost = role == .landscape && width == role.maximumWidth ? 384 * 1024 : 0
        cache.setObject(entry, forKey: id, cost: cost + heroCost)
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
            }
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

    // Sample once at decode time. Evaluate both extremes with the actual
    // alpha channel, so fine transparent edges cannot dictate the background.
    nonisolated private static func logoInk(_ image: CGImage) -> LogoInk? {
        let width = 120, height = 60
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var transparent = 0
        var black = 0, white = 0
        var overBlack = [Double](), overWhite = [Double]()
        var coreLight = [Double](), coreDark = [Double]()
        for index in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = pixels[index + 3]
            if alpha < 32 { transparent += 1 }
            guard alpha >= 96 else { continue }
            // Premultiplied color models the visible ink over a dark background.
            let color = SeatChromeRGB(red: Double(pixels[index]) / 255,
                                         green: Double(pixels[index + 1]) / 255,
                                         blue: Double(pixels[index + 2]) / 255)
            // Evaluate dark ink over white, including partial transparency.
            let lift = 1 - Double(alpha) / 255
            let onWhite = SeatChromeRGB(red: color.red + lift, green: color.green + lift, blue: color.blue + lift)
            let light = color.relativeLuminance, dark = onWhite.relativeLuminance
            overBlack.append(light)
            overWhite.append(dark)
            if alpha >= 235 {
                coreLight.append(light)
                coreDark.append(dark)
                let cutoff = UInt8(Double(alpha) * 0.06)
                if max(pixels[index], pixels[index + 1], pixels[index + 2]) <= cutoff { black += 1 }
                if min(pixels[index], pixels[index + 1], pixels[index + 2]) >= alpha - cutoff { white += 1 }
            }
        }
        let minimumArea = width * height / 50, opaque = coreLight.count
        guard transparent >= minimumArea, overBlack.count >= minimumArea else { return nil }
        // Some transparent titles pair a black name with a white subtitle.
        // Don't let a majority vote erase the smaller line. Ignore antialiasing.
        if opaque >= minimumArea, min(black, white) * 100 >= 15 * opaque, (black + white) * 5 >= opaque * 4 {
            return LogoInk(isLight: true, fieldLimit: 1.05 / 4.5 - 0.05, hasOpposingLetters: true)
        }
        // Fine antialiasing over black can make a pink or white logo look
        // like gray ink. Prefer the interior when enough strokes survive.
        if opaque >= minimumArea, opaque * 3 >= overBlack.count {
            overBlack = coreLight
            overWhite = coreDark
        }
        let midpoint = overBlack.count / 2
        let light = overBlack.sorted()[midpoint] + 0.05
        let dark = overWhite.sorted()[overWhite.count - 1 - midpoint] + 0.05
        let againstBlack = light / 0.05, againstWhite = 1.05 / dark
        guard max(againstBlack, againstWhite) >= 4.5 else { return nil }
        if againstBlack >= againstWhite {
            return LogoInk(isLight: true, fieldLimit: max(0, light / 4.7 - 0.05))
        }
        return LogoInk(isLight: false, fieldLimit: min(1, dark * 4.7 - 0.05))
    }
}

// The hero also depends on provisional library membership, access to the
// selected library and the window palette grant. Keep its full subscription.
private struct HomePosterReader<Content: View>: View {
    @ObservedObject var model: ApplicationModel
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

struct MediaPoster: View {
    let model: ApplicationModel
    let item: MediaItem
    var role: MediaArtworkRole = .poster
    var requestWidth: Int = 600
    var landscapeContentMode: ContentMode = .fit
    var showsPlaceholder = true
    var previewKind: ContinuingCache.ArtworkKind? = nil
    /// Home retains a small favorites grid. Keep its cards stable and
    /// observe the current page only while a poster has outstanding work.
    var loadOn: BrowseDestination?
    private var deferLoad: Bool {
        guard let loadOn else { return false }
        // A retained tab can leave the tree through a secondary page.
        // That transition is not permission to start its queued requests.
        return model.page != loadOn.rawValue && model.coveredSearchList != loadOn
    }
    var reportsHomeArtwork = false
    var heroCanvasHeight: CGFloat? = nil
    // Preloaded and departing carousel slides keep the same request identity,
    // but only the currently displayed slide may tint the surrounding window.
    var contributesHomeArtwork = true
    var allowsManualRefresh = true
    @State private var retry = 0
    @State private var entry: PosterCache.Entry?
    @State private var displayed: (request: LoadID, complete: Bool)?
    private var loadedKey: String? { displayed?.request.key }
    @State private var homeArtwork: HomeArtworkSnapshot?
    @MainActor static func requestKey(model: ApplicationModel, item: MediaItem, role: MediaArtworkRole,
                                      requestWidth: Int, libraryID: String = "") -> String {
        requestKey(connection: model.connection, revision: model.posterRevision, item: item, role: role,
                   requestWidth: requestWidth, libraryID: libraryID)
    }

    static func requestKey(connection: ServerConnection?, revision: UUID, item: MediaItem, role: MediaArtworkRole,
                           requestWidth: Int, libraryID: String = "") -> String {
        artworkMemoryKey([connection?.id.uuidString ?? "", connection?.serverID ?? "",
            connection?.userID ?? "", connection?.baseURL.absoluteString ?? "", revision.uuidString,
            item.id, role.rawValue, String(role.boundedWidth(requestWidth)), libraryID],
            sources: item.artworkSources(for: role))
    }
    private var key: String {
        Self.requestKey(model: model, item: item, role: role, requestWidth: requestWidth,
                        libraryID: reportsHomeArtwork ? model.homeDisplayLibraryID : "")
    }
    // Keep the bitmap cache key stable when another library loses access.
    // Each displayed recommendation must still report under the current grant.
    private struct LoadID: Equatable {
        let key: String
        let homeAccess: UUID?
        let retry: Int
    }
    private var loadID: LoadID {
        let allowed = reportsHomeArtwork && model.canBrowseCurrentMedia && model.hasDisplayHomeLibrary
        return LoadID(key: key, homeAccess: allowed ? model.windowArtworkRevision : nil, retry: retry)
    }
    private func reportedHomeArtwork(for request: LoadID) -> HomeArtworkSnapshot? {
        guard reportsHomeArtwork, contributesHomeArtwork, role == .landscape,
              let homeArtwork, homeArtwork.accessRevision == request.homeAccess,
              homeArtwork.isCurrent(requestKey: request.key, scope: HomeArtworkScope(model: model)) else { return nil }
        return homeArtwork
    }

    // Publish the sharp hero and the window palette together on both the
    // preview and live paths. A denied refresh withdraws both in the same frame.
    private func display(_ result: PosterCache.Entry?, request: LoadID, scope: HomeArtworkScope?,
                         complete: Bool = true) {
        guard !Task.isCancelled, request == loadID else { return }
        // A transient failure can finish with the very same disk preview.
        // Record completion even when there is no new bitmap to display.
        let sameImage = result?.previewKey != nil && result?.previewKey == entry?.previewKey && loadedKey == request.key
        displayed = (request, complete)
        if sameImage { return }
        if result == nil, entry?.isPreview == true, let homeArtwork {
            model.withdrawHomePreview(homeArtwork)
        }
        entry = result
        if let access = request.homeAccess, role == .landscape {
            homeArtwork = result?.heroSnapshot(scope: scope, itemID: item.id,
                                                requestKey: request.key, accessRevision: access)
        }
    }

    var body: some View {
        if reportsHomeArtwork {
            HomePosterReader(model: model) {
                let request = loadID
                poster(for: request)
                    .preference(key: HomeArtworkPreferenceKey.self, value: reportedHomeArtwork(for: request))
            }
        } else {
            // The parent supplies the complete item. Network identity,
            // invalidations and explicit retries can change independently.
            let _ = model.cardArtworkRevision
            poster(for: loadID)
        }
    }

    private func poster(for request: LoadID) -> some View {
        let mayLoad = !reportsHomeArtwork || request.homeAccess != nil
        // Suspend pending reads when the retained grid leaves the screen.
        // A finished request (including a failed one) keeps its task identity
        // across tab changes, so toggling a tab never acts as a retry.
        let finished = displayed?.request == request && displayed?.complete == true
        let activeRequest = !finished && deferLoad ? nil : request
        return MediaPosterContent(image: mayLoad && loadedKey == request.key ? entry?.image : nil,
                           pending: mayLoad && loadedKey != request.key && model.connection != nil && !item.artworkSources(for: role).isEmpty,
                           item: item, role: role, landscapeContentMode: landscapeContentMode,
                           showsPlaceholder: showsPlaceholder, heroCanvasHeight: heroCanvasHeight)
        .onChange(of: model.manualArtworkRefresh) { _, revision in
            // A retry is task state, not a new artwork identity. Don't wake
            // hidden neighbors or clear the visible preview while checking.
            guard !deferLoad, allowsManualRefresh, reportsHomeArtwork || previewKind != nil,
                  entry == nil || entry?.isPreview == true else { return }
            retry = revision
        }
        .task(id: activeRequest) {
            // The task and its identifier must use the same visibility
            // snapshot, even if a pair of tab changes coalesces into one frame.
            guard let request = activeRequest, !Task.isCancelled, request == loadID else { return }
            if finished && loadOn != nil { return }
            if loadedKey != request.key || !mayLoad || (entry?.isPreview == true && homeArtwork?.accessRevision != request.homeAccess) {
                entry = nil
                displayed = nil
                homeArtwork = nil
            }
            let requestScope = HomeArtworkScope(model: model)
            let sources = item.artworkSources(for: role)
            guard mayLoad, !sources.isEmpty, let connection = model.connection,
                  let client = try? model.client(for: connection) else {
                display(nil, request: request, scope: requestScope)
                return
            }
            if let entry, !entry.isPreview {
                display(entry, request: request, scope: requestScope)
                return
            }
            let loaded: PosterCache.Entry?
            if let kind = reportsHomeArtwork ? .hero : previewKind, kind.role == role, let store = model.continuingCache {
                loaded = await PosterCache.shared.loadBrowseEntry(key: request.key, sources: sources,
                    client: client, kind: kind, requestWidth: requestWidth, store: store) { preview in
                        display(preview, request: request, scope: requestScope, complete: false)
                    }
            } else {
                loaded = await PosterCache.shared.loadEntry(key: request.key, sources: sources,
                                                           client: client, role: role, requestWidth: requestWidth)
            }
            display(loaded, request: request, scope: requestScope)
        }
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
        content.accessibilityLabel("\(item.name) 海报")
    }

    @ViewBuilder private var content: some View {
        // Pending grid posters have no need for a gradient, image sizing
        // or a separate geometry reader beneath the opaque loading colour.
        if role == .poster, image == nil, showsPlaceholder, pending, heroCanvasHeight == nil {
            ShelfRefreshSkeleton.fill
        } else {
            GeometryReader { geometry in
                ZStack {
                    let base = LinearGradient(colors: [Color(red: 0.16, green: 0.20, blue: 0.23), SeatStyle.panel],
                                              startPoint: .topLeading, endPoint: .bottomTrailing)
                    if heroCanvasHeight != nil && image == nil {
                        // Only a missing recommendation needs the retained window
                        // colour behind the toolbar. Never mask the photo itself.
                        let height = max(1, geometry.size.height)
                        base.mask {
                            LinearGradient(stops: [
                                .init(color: .clear, location: min(1, 10 / height)),
                                .init(color: .white, location: min(1, SeatSidebarMetrics.titlebarHeight * 2 / height))
                            ], startPoint: .top, endPoint: .bottom)
                        }
                    } else {
                        base
                    }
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
        }
    }
}
