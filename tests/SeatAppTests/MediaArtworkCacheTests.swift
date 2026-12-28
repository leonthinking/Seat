import AppKit
import SwiftUI
import XCTest
import SeatCore
@testable import SeatApp

@MainActor
final class MediaArtworkCacheTests: XCTestCase {
    func testHeroPreparationIsBoundToTheDecodedEntryAndItsAccessGrant() throws {
        let source = MediaArtworkSource(itemID: "movie", type: .backdrop, tag: "same")
        let scope = HomeArtworkScope(connectionID: UUID(), serverID: "server", userID: "user",
                                     baseURL: "https://example.invalid", libraryID: "library", posterRevision: UUID())
        let grant = UUID()
        func makeEntry(_ color: NSColor) -> PosterCache.Entry {
            let image = NSImage(size: NSSize(width: 320, height: 180), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
            return PosterCache.Entry(image: image, source: source)
        }
        func prepare(_ entry: PosterCache.Entry, scope request: HomeArtworkScope,
                     key: String = "key", revision: UUID) throws -> HomeArtworkSnapshot {
            try XCTUnwrap(entry.heroSnapshot(scope: request, itemID: source.itemID,
                                             requestKey: key, accessRevision: revision))
        }
        weak var original: PosterCache.Entry?
        var remembered: HomeArtworkSnapshot?
        do {
            let entry = makeEntry(.blue)
            original = entry
            let first = try prepare(entry, scope: scope, revision: grant)
            remembered = first
            remembered?.selectionID = UUID()
            let warm = try prepare(entry, scope: scope, revision: grant)
            XCTAssertTrue(warm.image === first.image)
            XCTAssertTrue(warm.blurredBackground === first.blurredBackground)
            XCTAssertTrue(warm.original === entry)
            XCTAssertNil(warm.selectionID)
            let replacement = makeEntry(.red)
            let upgraded = try prepare(replacement, scope: scope, revision: grant)
            XCTAssertNotEqual(upgraded.imageID, first.imageID)
            XCTAssertTrue(upgraded.original === replacement)

            let refreshed = try prepare(entry, scope: scope, key: "new", revision: grant)
            XCTAssertEqual(refreshed.requestKey, "new")
            XCTAssertFalse(refreshed.image === first.image)
            let newGrant = UUID()
            let renewed = try prepare(entry, scope: scope, key: "new", revision: newGrant)
            XCTAssertEqual(renewed.accessRevision, newGrant)
            XCTAssertFalse(renewed.image === refreshed.image)
            let otherUser = HomeArtworkScope(connectionID: scope.connectionID, serverID: scope.serverID, userID: "other",
                baseURL: scope.baseURL, libraryID: scope.libraryID, posterRevision: scope.posterRevision)
            let other = try prepare(entry, scope: otherUser, key: "new", revision: newGrant)
            XCTAssertEqual(other.scope, otherUser)
            XCTAssertFalse(other.image === renewed.image)
            XCTAssertNil(entry.heroSnapshot(scope: nil, itemID: source.itemID, requestKey: "new", accessRevision: newGrant))
        }
        XCTAssertNil(original)
        XCTAssertNotNil(remembered?.blurredBackground)
        XCTAssertNil(remembered?.original, "A window tint must not pin a full-size poster in memory")
    }

    func testMountedMovieCardRetainsImageAcrossRoutesAndWithdrawsItOnAccountChange() async throws {
        // MovieCard need not observe the whole model. Its mounted MediaPoster
        // still has to retire a previously loaded image when the account changes.
        let first = makeClient(userID: "first")
        let second = makeClient(userID: "second", connectionID: first.client.connection.id)
        let requests = CacheRequests()
        let red = try XCTUnwrap(NSImage(size: NSSize(width: 40, height: 60), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }.tiffRepresentation)
        let secondReply = DispatchSemaphore(value: 0)
        ArtworkCacheURLProtocol.handler = { request in
            requests.append(request)
            if requests.values.count == 1 { return (200, red) }
            _ = secondReply.wait(timeout: .now() + 5)
            return (403, Data())
        }
        defer {
            secondReply.signal()
            first.session.invalidateAndCancel()
            second.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        let model = ApplicationModel(storage: CreditFixtureStorage(first.client.connection),
            credentials: CredentialAccess(read: { _ in "fixture" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { connection, _, _ in connection.userID == "first" ? first.client : second.client })
        let poster = MovieCard(model: model, item: try media(["ImageTags": ["Primary": "same"]]), caption: .white)
        let size = NSSize(width: 120, height: 240)
        let host = NSHostingController(rootView: poster.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        host.view.frame.size = size
        defer { window.contentViewController = nil; window.close() }
        func showsRed() throws -> Bool {
            host.view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            let center = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            return center.redComponent > 0.9 && center.blueComponent < 0.2
        }
        let loaded = ContinuousClock.now + .seconds(3)
        while try !showsRed(), ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertTrue(try showsRed())
        let revision = model.cardArtworkRevision
        model.page = "favorites"
        XCTAssertEqual(model.cardArtworkRevision, revision)
        XCTAssertTrue(try showsRed())
        XCTAssertEqual(requests.values.count, 1)

        model.saved.connections = [second.client.connection]
        XCTAssertNotEqual(model.cardArtworkRevision, revision)
        let changed = ContinuousClock.now + .seconds(3)
        while requests.values.count < 2, ContinuousClock.now < changed { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertFalse(try showsRed(), "The old poster must disappear before the new account receives its reply")
        XCTAssertEqual(requests.values.count, 2)
        secondReply.signal()
        await model.shutdown()
    }

    func testRetainedPostersSuspendPendingReadsWithoutRetryingFinishedOfflinePreviews() async throws {
        let fixture = makeClient(), connection = fixture.client.connection
        let store = ContinuingCache(directory: try thumbnailDirectory())
        let model = ApplicationModel(storage: CreditFixtureStorage(connection),
            credentials: CredentialAccess(read: { _ in "fixture" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { _, _, _ in fixture.client }, continuingCache: store)
        model.libraries = [MediaLibrary(id: "library", name: "Fixture")]
        model.selectedLibraryID = "library"
        let cached = try media(["Id": "cached", "ImageTags": ["Primary": "a"]])
        let missing = try media(["Id": "missing", "ImageTags": ["Primary": "b"]])
        let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: connection,
            sources: cached.artworkSources(for: .poster), width: 600, kind: .poster))
        let data = try png(width: 120, height: 180)
        store.saveArtwork(try XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage), sourceIndex: 0, key: key)
        let disk = await store.loadArtwork(key)
        XCTAssertNotNil(disk)
        let requests = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            guard let path = request.url?.path, path.contains("/Images/") else {
                throw ArtworkCacheURLProtocol.Delay.untilCancelled
            }
            requests.append(request)
            switch requests.values.filter({ $0.url?.path == path }).count {
            case 1: return (503, Data())
            case 2: throw ArtworkCacheURLProtocol.Delay.untilCancelled
            default: return (200, data)
            }
        }
        // As in a retained favorites grid, the host never replaces its cards.
        // Use the library as the foreground route to isolate poster requests.
        model.page = "home"
        let host = NSHostingController(rootView: HStack {
            MediaPoster(model: model, item: cached, previewKind: .poster, loadOn: .library)
            MediaPoster(model: model, item: missing, previewKind: .poster, loadOn: .library)
        }.frame(width: 240, height: 180))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 180), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer {
            window.contentViewController = nil
            window.close()
            fixture.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        func check(requested: Int, pending: Int) async throws {
            let limit = ContinuousClock.now + .seconds(3)
            var active = 0
            repeat {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(35))
                active = await fixture.session.allTasks.filter {
                    $0.originalRequest?.url?.path.contains("/Images/") == true
                }.count
            } while (requests.values.count < requested || active != pending) && ContinuousClock.now < limit
            XCTAssertEqual(requests.values.count, requested)
            XCTAssertEqual(active, pending)
        }
        try await check(requested: 0, pending: 0)
        // A departure to a different page can leave the old cards mounted
        // during the transition. It must not activate their network tasks.
        model.page = "servers"
        try await check(requested: 0, pending: 0)
        model.page = "home"
        try await check(requested: 0, pending: 0)
        model.page = "library"
        model.page = "home"
        model.page = "library"
        try await check(requested: 2, pending: 0)
        model.page = "home"
        try await check(requested: 2, pending: 0)
        model.page = "library"
        try await check(requested: 2, pending: 0)
        model.refreshFromToolbar()
        try await check(requested: 4, pending: 2)
        model.page = "home"
        try await check(requested: 4, pending: 0)
        model.page = "library"
        try await check(requested: 6, pending: 0)
        await model.shutdown()
    }

    func testMountedCardPostersRetryFailedBrowseArtworkWithoutObservingTheWholeWindow() async throws {
        let fixture = makeClient()
        let model = ApplicationModel(storage: CreditFixtureStorage(fixture.client.connection),
            credentials: CredentialAccess(read: { _ in "fixture" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { _, _, _ in fixture.client })
        model.libraries = [MediaLibrary(id: "library", name: "Fixture")]
        model.selectedLibraryID = "library"
        let requests = CacheRequests(), views = CacheRequests()
        let image = try XCTUnwrap(NSImage(size: NSSize(width: 160, height: 90), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }.tiffRepresentation)
        ArtworkCacheURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/Views") { views.append(request) }
            guard path.contains("/Images/") else { throw ArtworkCacheURLProtocol.Delay.untilCancelled }
            requests.append(request)
            if !path.contains("/loaded/"), requests.values.filter({ $0.url?.path == path }).count == 1 {
                return (503, Data())
            }
            return (200, image)
        }
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let poster = try media(["Id": "poster", "ImageTags": ["Primary": "a"]])
        let resume = try media(["Id": "resume", "BackdropImageTags": ["b"]])
        let episode = try media(["Id": "episode", "Type": "Episode", "BackdropImageTags": ["c"]])
        let neighbor = try media(["Id": "neighbor", "ImageTags": ["Primary": "d"]])
        let loaded = try media(["Id": "loaded", "ImageTags": ["Primary": "e"]])
        // A fixed root prevents any parent subscription from hiding a missed invalidation.
        let host = NSHostingController(rootView: HStack(spacing: 0) {
            MediaPoster(model: model, item: poster, previewKind: .poster)
            MediaPoster(model: model, item: resume, role: .landscape, previewKind: .continuing)
            MediaPoster(model: model, item: episode, role: .landscape)
            MediaPoster(model: model, item: neighbor, previewKind: .poster, allowsManualRefresh: false)
            MediaPoster(model: model, item: loaded, previewKind: .poster)
        }.frame(width: 400, height: 80))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 80), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        host.view.frame.size = NSSize(width: 400, height: 80)
        defer { window.contentViewController = nil; window.close() }
        func redSlots() throws -> [Int] {
            host.view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            return (0..<5).filter { index in
                let pixel = bitmap.colorAt(x: (2 * index + 1) * bitmap.pixelsWide / 10, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
                return (pixel?.redComponent ?? 0) > 0.9 && (pixel?.blueComponent ?? 1) < 0.2
            }
        }
        for round in 0...2 {
            if round > 0 { model.refreshFromToolbar() }
            let expected = round == 0 ? [4] : [0, 1, 4]
            let limit = ContinuousClock.now + .seconds(3)
            while try (redSlots() != expected || views.values.count < round || requests.values.count < 5), ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertEqual(try redSlots(), expected)
            XCTAssertEqual(views.values.count, round)
            XCTAssertEqual(requests.values.count, round == 0 ? 5 : 7)
        }
        await model.shutdown()
    }

    func testPosterKeepsItsSlotAndOnlyShowsMissingArtworkAfterTheRequestFinishes() async throws {
        let fixture = makeClient(), connection = fixture.client.connection
        let model = ApplicationModel(storage: CreditFixtureStorage(connection),
            credentials: CredentialAccess(read: { _ in "fixture" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { _, _, _ in fixture.client })
        let gate = DispatchSemaphore(value: 0), requests = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            requests.append(request)
            _ = gate.wait(timeout: .now() + 5)
            return (404, Data())
        }
        defer {
            gate.signal()
            fixture.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        let poster = MediaPoster(model: model, item: try media(["ImageTags": ["Primary": "pending"]]))
        let size = NSSize(width: 288, height: 205)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: HStack(spacing: 0) { poster; ShelfRefreshSkeleton.fill }
            .frame(width: size.width, height: size.height))
        window.contentViewController = host
        host.view.frame.size = size
        defer { window.contentViewController = nil; window.close() }
        func hasSolidPlaceholder() throws -> Bool {
            host.view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            func blue(_ x: Int, _ y: Int) throws -> CGFloat {
                try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)).blueComponent
            }
            let mid = bitmap.pixelsWide / 2
            let reference = try blue(mid + 10, bitmap.pixelsHigh / 2)
            for x in [12, mid - 12] {
                for y in [12, bitmap.pixelsHigh - 12] {
                    if try abs(blue(x, y) - reference) > 0.006 { return false }
                }
            }
            return true
        }
        let started = ContinuousClock.now + .seconds(3)
        while requests.values.isEmpty, ContinuousClock.now < started { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(requests.values.count, 1)
        XCTAssertTrue(try hasSolidPlaceholder())
        gate.signal()
        let finished = ContinuousClock.now + .seconds(3)
        while try hasSolidPlaceholder(), ContinuousClock.now < finished { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(try hasSolidPlaceholder(), "A confirmed 404 must release the loading placeholder")
        XCTAssertEqual(host.view.bounds.size, size)
    }

    func testCreditRailOnlyRequestsNearbyPortraitsAndReachesLastMultilineCredit() async throws {
        let fixture = makeClient()
        let model = ApplicationModel(storage: CreditFixtureStorage(fixture.client.connection),
            credentials: CredentialAccess(read: { _ in "fixture-token" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { _, _, _ in fixture.client })
        let requests = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            requests.append(request)
            return (404, Data())
        }
        defer {
            fixture.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        var credits = (0..<100).map { ["Id": "credit-\($0)", "Name": "演员 \($0)", "PrimaryImageTag": "v1"] }
        credits[99]["Name"] = "演职员表最后一位名字很长的演员"
        credits[99]["Role"] = "角色名也需要换行显示"
        let item = try media(["People": credits])
        var regions: [ShelfRefreshRegion] = []
        let root = MediaDetailInformationView(model: model, people: item.people, streams: [], portraitCache: PosterCache())
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 600, height: 320, alignment: .topLeading)
            .shelfRefreshViewport(CGSize(width: 600, height: 320))
            .onPreferenceChange(ShelfRefreshRegionsKey.self) { regions = $0 }
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        func rail(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { rail(in: $0) }.first
        }
        func waitForPortrait(_ index: Int) async throws {
            let expected = "/emby/Items/credit-\(index)/Images/Primary"
            let deadline = Date().addingTimeInterval(4)
            while !requests.values.contains(where: { $0.url?.path == expected }), Date() < deadline {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(requests.values.contains { $0.url?.path == expected })
        }
        try await waitForPortrait(0)
        try await Task.sleep(for: .milliseconds(180))
        let scroll = try XCTUnwrap(rail(in: host.view))
        let document = try XCTUnwrap(scroll.documentView)
        let height = scroll.contentView.bounds.height
        let captions = NSHostingView(rootView: VStack(spacing: 5) {
            Text("姓名\n换行").font(.callout.weight(.medium))
            Text("角色\n换行").font(.caption)
        }.fixedSize())
        XCTAssertGreaterThanOrEqual(height + 1, 80 + 5 + captions.fittingSize.height)
        XCTAssertLessThan(requests.values.count, 50, "Opening one detail must not request the whole cast")
        XCTAssertFalse(requests.values.contains { $0.url?.path.contains("credit-99/") == true })
        func visiblePortraits() -> [CGRect] {
            regions.filter { $0.cornerRadius == 14 && $0.visibleFrame.width > 70 }.map(\.frame)
        }
        let firstRow = visiblePortraits()
        XCTAssertTrue((4...6).contains(firstRow.count))
        XCTAssertTrue(firstRow.contains { $0.midX < 100 })
        XCTAssertFalse(firstRow.contains { $0.midX > 540 })
        XCTAssertGreaterThan(document.bounds.width, 10_000)
        scroll.contentView.scroll(to: CGPoint(x: document.bounds.width - scroll.contentView.bounds.width, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForPortrait(99)
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue((4...6).contains(visiblePortraits().count))
        XCTAssertTrue(visiblePortraits().contains { $0.midX > 540 }, "Refresh must cover the last visible portrait")
        XCTAssertEqual(scroll.contentView.bounds.height, height, accuracy: 1)
        XCTAssertLessThanOrEqual(document.bounds.height, height + 1, "The last person's name and role must fit")
        await model.shutdown()
    }

    func testDepartingCreditRailRejectsLateRowsAfterAccountChangeOrLibraryRevocation() async throws {
        let first = makeClient()
        let second = makeClient(userID: "other", connectionID: first.client.connection.id)
        let requests = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            requests.append(request)
            return (404, Data())
        }
        defer {
            first.session.invalidateAndCancel()
            second.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        var users: [String] = []
        let model = ApplicationModel(storage: CreditFixtureStorage(first.client.connection),
            credentials: CredentialAccess(read: { _ in "fixture-token" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { connection, _, _ in
                users.append(connection.userID)
                return connection.userID == "other" ? second.client : first.client
            })
        let cache = PosterCache()
        func view(_ visit: Int, _ names: [String]) throws -> some View {
            let people = names.map { ["Id": $0, "Name": $0, "PrimaryImageTag": "v1"] }
            let item = try media(["People": people])
            return MediaDetailInformationView(model: model, people: item.people, streams: [], portraitCache: cache)
                .frame(width: 600, height: 240).id(visit)
        }
        let host = NSHostingController(rootView: try view(0, ["first"]))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer { window.contentViewController = nil; window.close() }
        func waitFor(_ person: String) async throws {
            let path = "/emby/Items/\(person)/Images/Primary"
            let deadline = ContinuousClock.now + .seconds(4)
            while !requests.values.contains(where: { $0.url?.path == path }), ContinuousClock.now < deadline {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertTrue(requests.values.contains { $0.url?.path == path })
        }
        try await waitFor("first")
        // A row may become visible while the old detail is still fading out.
        model.saved.connections = [second.client.connection]
        host.rootView = try view(0, ["first", "late-account"])
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(users, ["viewer"])
        let library = MediaLibrary(id: "library", name: "Fixture")
        model.libraries = [library, MediaLibrary(id: "other", name: "Other")]
        host.rootView = try view(1, ["second"])
        try await waitFor("second")

        let grant = model.windowArtworkRevision
        model.libraries = [library]
        XCTAssertNotEqual(grant, model.windowArtworkRevision)
        XCTAssertTrue(model.canBrowseCurrentMedia)
        host.rootView = try view(1, ["second", "late-grant"])
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(users, ["viewer", "other"])
        host.rootView = try view(2, ["third"])
        try await waitFor("third")
        XCTAssertEqual(users, ["viewer", "other", "other"])
        XCTAssertEqual(requests.values.count, 3)
        await model.shutdown()
    }

    func testRealCreditPortraitsRejectMissingIdentitiesAndReplaceSameNameAndStaleImages() async throws {
        let fixture = makeClient()
        let connection = fixture.client.connection
        // Count requests across remounts in an empty cache, independently of
        // unrelated fixture images and connection revocations in the suite.
        let portraitCache = PosterCache()
        let model = ApplicationModel(storage: CreditFixtureStorage(connection),
            credentials: CredentialAccess(read: { _ in "fixture-token" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { _, _, _ in fixture.client })
        let recorder = CacheRequests()
        let images = try (0..<3).map { channel in
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 24,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 96, bitsPerPixel: 32))
            let pixels = try XCTUnwrap(bitmap.bitmapData)
            for offset in stride(from: 0, to: bitmap.bytesPerRow * bitmap.pixelsHigh, by: 4) {
                for index in 0..<3 { pixels[offset + index] = index == channel ? 255 : 0 }
                pixels[offset + 3] = 255
            }
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        func requestKey(_ request: URLRequest) -> String {
            let url = request.url!
            let tag = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "Tag" }?.value ?? ""
            return url.path + "@" + tag
        }
        let firstKey = "/emby/Items/person-A/Images/Primary@v1"
        let otherKey = "/emby/Items/person-B/Images/Primary@v1"
        let updatedKey = "/emby/Items/person-A/Images/Primary@v2"
        let payloads = [firstKey: images[0], otherKey: images[1], updatedKey: images[2]]
        ArtworkCacheURLProtocol.handler = { request in
            recorder.append(request)
            guard let data = payloads[requestKey(request)] else { return (404, Data()) }
            return (200, data)
        }
        defer {
            fixture.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        func credit(_ id: String?, _ tag: String?) -> [String: String] {
            var entry = ["Name": "同名演员", "Type": "Actor"]
            entry["Id"] = id
            entry["PrimaryImageTag"] = tag
            return entry
        }
        let invalid = [credit("../wrong", "v1"), credit(nil, "v1"), credit("person-X", nil),
                       credit("person-X", "  "), credit("person-X", String(repeating: "x", count: 4097))]
        func view(_ entries: [[String: String]]) throws -> some View {
            let item = try media(["People": entries])
            return MediaDetailInformationView(model: model, people: item.people, streams: [], portraitCache: portraitCache)
                .padding(12).frame(width: 800, height: 176).preferredColorScheme(.dark)
        }
        let first = credit("person-A", "v1")
        let second = credit("person-B", "v1")
        let updated = credit("person-A", "v2")
        let host = NSHostingController(rootView: try view([first, second] + invalid))
        let size = NSSize(width: 800, height: 176)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        host.view.frame = NSRect(origin: .zero, size: size)
        defer { window.contentViewController = nil; window.close() }

        // Read actual portrait pixels in order. Reusing a view by row position or
        // display name would leave the wrong color after the two people swap.
        func visibleColors() throws -> [Int] {
            host.view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            var colors: [Int] = []
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 8) {
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 8) {
                    // At alpha 1/255, rounding an antialiased placeholder corner
                    // can produce fully saturated, but invisible, blue pixels.
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.9 else { continue }
                    let components = [color.redComponent, color.greenComponent, color.blueComponent]
                    // ColorSync converts the device-RGB fixture to the window's
                    // display profile. Match the dominant hue, including wide gamut.
                    let sorted = components.sorted(by: >)
                    if sorted[0] > 0.65, sorted[0] - sorted[1] > 0.3,
                       let band = components.firstIndex(of: sorted[0]) {
                        if colors.last != band { colors.append(band) }
                        break
                    }
                }
            }
            return colors
        }
        func expect(_ expected: [Int]) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while try visibleColors() != expected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(35))
            }
            XCTAssertEqual(try visibleColors(), expected)
        }
        try await expect([0, 1])
        host.rootView = try view([second, updated] + invalid)
        try await expect([1, 2])
        XCTAssertTrue(recorder.values.map(requestKey).contains(updatedKey))
        host.rootView = try view([first, second] + invalid)
        try await expect([0, 1])
        XCTAssertEqual(recorder.values.map(requestKey).sorted(), [firstKey, otherKey, updatedKey].sorted())
        await model.shutdown()
    }

    func testPortraitLandscapeAndHeroSizesNeverShareCachedImage() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let portrait = try png(width: 200, height: 300)
        let landscape = try png(width: 2880, height: 1620)
        let recorder = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            recorder.append(request)
            return (200, request.url!.path.hasSuffix("Primary") ? portrait : landscape)
        }
        let item = try media(["ImageTags": ["Primary": "poster"], "BackdropImageTags": ["wide"]])
        let cache = PosterCache()
        let first = await cache.load(key: "same", item: item, client: fixture.client)
        let second = await cache.load(key: "same", item: item, client: fixture.client, role: .landscape)
        let hero = await cache.load(key: "same", item: item, client: fixture.client, role: .landscape, requestWidth: 1600)
        let cached = await cache.load(key: "same", item: item, client: fixture.client, role: .landscape, requestWidth: 1600)
        let detail = await cache.load(key: "same", item: item, client: fixture.client, role: .detailBackdrop, requestWidth: 6000)
        let detailCached = await cache.load(key: "same", item: item, client: fixture.client, role: .detailBackdrop, requestWidth: 2560)
        XCTAssertEqual(try XCTUnwrap(first).size, NSSize(width: 200, height: 300))
        XCTAssertEqual(try XCTUnwrap(second).size.width, 600)
        XCTAssertEqual(try XCTUnwrap(hero).size, NSSize(width: 1600, height: 900))
        XCTAssertTrue(hero === cached)
        XCTAssertEqual(try XCTUnwrap(detail).size, NSSize(width: 2560, height: 1440))
        XCTAssertTrue(detail === detailCached)
        XCTAssertEqual(recorder.values.map { $0.url!.path }, ["/emby/Items/movie/Images/Primary"] + Array(repeating: "/emby/Items/movie/Images/Backdrop/0", count: 3))
    }

    func testLogoCacheAcceptsLightAndDarkInkButRejectsEmptySolidAndMalformedTitleArt() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let size = NSSize(width: 240, height: 80)
        func art(_ ink: NSColor, withMargin: Bool) throws -> Data {
            try XCTUnwrap(NSImage(size: size, flipped: false) { bounds in
                ink.setFill()
                (withMargin ? bounds.insetBy(dx: 20, dy: 20) : bounds).fill()
                return true
            }.tiffRepresentation)
        }
        let payloads = try ["title": art(.white, withMargin: true), "green": art(.green, withMargin: true),
                            "gray": art(NSColor(srgbRed: 0.612, green: 0.612, blue: 0.612, alpha: 1), withMargin: true),
                            "dark": art(.black, withMargin: true), "red": art(.red, withMargin: true),
                            "charcoal": art(NSColor(srgbRed: 112/255, green: 112/255, blue: 112/255, alpha: 1), withMargin: true),
                            "blank": art(.clear, withMargin: false), "solid": art(.white, withMargin: false),
                            "malformed": Data([0])]
        ArtworkCacheURLProtocol.handler = { request in
            let tag = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "Tag" }?.value
            return (200, tag.flatMap { payloads[$0] } ?? Data())
        }
        let cache = PosterCache()
        for tag in payloads.keys.sorted() {
            let item = try media(["ImageTags": ["Logo": tag]])
            let result = await cache.load(key: "wordmark", item: item, client: fixture.client, role: .logo)
            XCTAssertEqual(result != nil, ["title", "green", "dark", "red", "gray", "charcoal"].contains(tag), tag)
        }
    }

    func testMulticolorLogoKeepsSourcePixelsAndUsesTheSharedCopyGradient() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let image = NSImage(size: NSSize(width: 300, height: 127), flipped: false) { _ in
            for x in stride(from: 20, to: 280, by: 40) {
                NSColor(srgbRed: 0.81, green: 0.95, blue: 0.24, alpha: 1).setFill()
                NSRect(x: x, y: 12, width: 24, height: 103).fill()
                NSColor(srgbRed: 0.97, green: 0.47, blue: 0.58, alpha: 1).setFill()
                NSRect(x: x + 2, y: 14, width: 20, height: 99).fill()
            }
            return true
        }
        let data = try XCTUnwrap(image.tiffRepresentation)
        ArtworkCacheURLProtocol.handler = { _ in (200, data) }
        let sources = try media(["ImageTags": ["Logo": "pink"]]).artworkSources(for: .logo)
        let loaded = await PosterCache().loadLogo(key: "pink", sources: sources, client: fixture.client)
        let entry = try XCTUnwrap(loaded)
        let ink = try XCTUnwrap(entry.logoInk)
        XCTAssertTrue(ink.isLight)
        XCTAssertLessThan(ink.fieldLimit, DetailArtworkAppearance.maximumDarkLuminance)

        func pixels(_ view: some View) throws -> Data {
            let renderer = ImageRenderer(content: view.frame(width: 280, height: 62, alignment: .bottomLeading))
            renderer.scale = 2
            return try XCTUnwrap(renderer.cgImage?.dataProvider?.data) as Data
        }
        let source = try pixels(Image(nsImage: entry.image).resizable().interpolation(.high).scaledToFit())
        XCTAssertTrue(source.contains { $0 != 0 })
        for light in [false, true] {
            let contrast = FilmHeroContrast(isLight: light, ink: ink)
            XCTAssertFalse(contrast.isLight)
            XCTAssertLessThan(contrast.limit, DetailArtworkAppearance.maximumDarkLuminance)
            let color = contrast.color(SeatChromeRGB(red: 0.98, green: 0.75, blue: 0.56))
            XCTAssertLessThanOrEqual(color.relativeLuminance, ink.fieldLimit + 0.0001)
            XCTAssertGreaterThan(color.red, color.green)
            XCTAssertGreaterThan(color.green, color.blue)
            for detail in [true, false] {
                let title = FilmHeroTitle(name: "影片", width: 900, logo: entry, isLight: light,
                                          isDetail: detail, reportsFrame: false)
                XCTAssertEqual(try pixels(title), source,
                               "The transparent bitmap must match a plain image without a halo, stroke, fill or tint")
            }
        }
    }

    func testReplacedLogoReusesOriginalBackdropWhileDetailUpgradeIsPending() throws {
        let sky = NSImage(size: NSSize(width: 48, height: 24), flipped: false) { rect in
            NSColor(srgbRed: 0.67, green: 0.90, blue: 0.98, alpha: 1).setFill()
            rect.fill()
            return true
        }
        let original = DetailArtworkAppearance.heroField(from: sky)
        XCTAssertTrue(original.isLight)
        let pink = PosterCache.LogoInk(isLight: true, fieldLimit: 0.03)
        let black = PosterCache.LogoInk(isLight: false, fieldLimit: 0.19)
        let gray = PosterCache.LogoInk(isLight: false, fieldLimit: 0.79)
        let preview = original.reading(ink: pink)
        XCTAssertFalse(preview.isLight)
        XCTAssertTrue(preview.toolbarAppearance.isLight, "Home without a Favorites segment still has text on the bright sky")
        XCTAssertTrue(preview.toolbarAppearance.colorField === original.colorField)
        XCTAssertTrue(preview.reading(ink: nil).colorField === original.colorField,
                      "A missing or withdrawn wordmark must restore the original field for plain text")
        let detail = preview.reading(ink: black)
        XCTAssertTrue(detail.isLight)
        XCTAssertTrue(detail.colorField === original.colorField, "A replacement must use the source colours")
        let brighter = preview.reading(ink: gray)
        let image = try XCTUnwrap(brighter.colorField)
        let field = try XCTUnwrap(ArtworkColorSamples(image: image, maximumDimension: 12))
        XCTAssertGreaterThan(field.headingColor.relativeLuminance, 0.77)
        XCTAssertTrue(original.reading(ink: pink).colorField === preview.colorField)
        XCTAssertTrue(preview.reading(ink: gray).colorField === image)
    }

    func testBlackAndWhiteLogoProtectsBothSetsOfLettersAcrossBackdrops() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        for portion in [0.3, 0.5, 0.7] {
            let mark = NSImage(size: NSSize(width: 320, height: 160), flipped: false) { rect in
                let content = rect.insetBy(dx: 40, dy: 18)
                NSColor.white.setFill()
                content.fill()
                NSColor.black.setFill()
                content.divided(atDistance: content.width * portion, from: .minXEdge).slice.fill()
                return true
            }
            let image = try XCTUnwrap(mark.tiffRepresentation)
            ArtworkCacheURLProtocol.handler = { _ in (200, image) }
            let sources = try media(["ImageTags": ["Logo": "two-tone"]]).artworkSources(for: .logo)
            let entry = await PosterCache().loadLogo(key: "two-tone", sources: sources, client: fixture.client)
            let ink = try XCTUnwrap(entry?.logoInk)
            let fields = try [NSColor.black, .white, .red, .green, .blue, .magenta].map { color in
                let backdrop = NSImage(size: NSSize(width: 48, height: 24), flipped: false) { rect in
                    color.setFill()
                    rect.fill()
                    return true
                }
                let reading = DetailArtworkAppearance.heroField(from: backdrop).reading(ink: ink)
                let field = try XCTUnwrap(reading.colorField)
                return try XCTUnwrap(ArtworkColorSamples(image: field, maximumDimension: 12)).headingColor
            }
            for left in fields {
                for right in fields {
                    let mixed = SeatChromeRGB(red: (left.red + right.red) / 2, green: (left.green + right.green) / 2,
                                              blue: (left.blue + right.blue) / 2)
                    let background = mixed.relativeLuminance + 0.05
                    XCTAssertGreaterThanOrEqual(min(background / 0.05, 1.05 / background), 4.5)
                }
            }
        }
    }

    func testHeroGradientProtectsMidtoneInkDuringOppositeToneUpgrades() throws {
        let images = [NSColor.white, NSColor.black].map { color in
            NSImage(size: NSSize(width: 40, height: 20), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
        }
        let appearances = images.map(DetailArtworkAppearance.heroField)
        XCTAssertEqual(appearances.map(\.isLight), [true, false])
        for lightInk in [false, true] {
            let luminance = lightInk ? 0.38 : 0.07
            let limit = lightInk ? (luminance + 0.05) / 4.7 - 0.05 : (luminance + 0.05) * 4.7 - 0.05
            let ink = PosterCache.LogoInk(isLight: lightInk, fieldLimit: limit)
            let detail = DetailArtwork(poster: nil, posterPending: false, landscape: images[1],
                appearance: appearances[1].reading(ink: ink),
                upgrade: .init(image: images[0], previous: appearances[0].reading(ink: ink), progress: 0.25))
            XCTAssertFalse(detail.changesCopyTone, "The same logo keeps its text colour")
            let toolbar = detail.toolbarStyle(itemID: "film", overPicture: true)
            XCTAssertFalse(toolbar.isLight)
            XCTAssertEqual(toolbar.titleBand, .full, "The top title crosses the bright preview independently of the logo")
            XCTAssertEqual(detail.toolbarStyle(itemID: "film", overPicture: false).titleBand, detail.appearance.titleBand)
            let fields = try appearances.map { appearance -> SeatChromeRGB in
                let reading = appearance.reading(ink: ink)
                XCTAssertEqual(reading.isLight, !lightInk)
                let field = try XCTUnwrap(reading.colorField)
                XCTAssertTrue(appearance.reading(ink: ink).colorField === field, "Reuse the prepared wash across layout passes")
                return try XCTUnwrap(ArtworkColorSamples(image: field, maximumDimension: 8)).headingColor
            }
            for progress in [0.0, 0.25, 0.5, 0.75, 1] {
                func mix(_ a: Double, _ b: Double) -> Double { a * (1 - progress) + b * progress }
                let backing = SeatChromeRGB(red: mix(fields[0].red, fields[1].red),
                                            green: mix(fields[0].green, fields[1].green),
                                            blue: mix(fields[0].blue, fields[1].blue)).relativeLuminance
                let ratio = (max(luminance, backing) + 0.05) / (min(luminance, backing) + 0.05)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "Readability during a tone change at \(progress)")
            }
        }
    }

    func testDetailRequestsALogoForBothLightAndDarkUsableBackdrops() async throws {
        let fixture = makeClient()
        let model = ApplicationModel(storage: CreditFixtureStorage(fixture.client.connection),
            credentials: CredentialAccess(read: { _ in "fixture" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { _, _, _ in fixture.client })
        let light = try XCTUnwrap(NSImage(size: NSSize(width: 180, height: 100), flipped: false) { rect in
            NSColor.green.setFill(); rect.fill(); return true
        }.tiffRepresentation)
        let scene = try XCTUnwrap(NSImage(size: NSSize(width: 180, height: 100), flipped: false) { rect in
            NSColor.blue.setFill(); rect.fill(); return true
        }.tiffRepresentation)
        let title = try XCTUnwrap(NSImage(size: NSSize(width: 180, height: 60), flipped: false) { rect in
            NSColor.white.setFill(); rect.insetBy(dx: 16, dy: 9).fill(); return true
        }.tiffRepresentation)
        let requests = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            requests.append(request)
            let path = request.url!.path
            if path.contains("/unusable/") { return (404, Data()) }
            if path.contains("/light/") && !path.hasSuffix("/Logo") { return (200, light) }
            return (200, path.hasSuffix("/Logo") ? title : scene)
        }
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let size = NSSize(width: 240, height: 140)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }

        for id in ["no-backdrop", "unusable", "no-logo", "reduced", "light", "displayed"] {
            let item = try media(["Id": id, "ImageTags": id == "no-logo" ? [:] : ["Logo": "logo-tag"],
                                  "BackdropImageTags": id == "no-backdrop" ? [] : ["scene-tag"]])
            var resolved = false
            let root = DetailArtworkHost(model: model, item: item,
                policyOverride: HomeAtmospherePolicy(reduceTransparency: id == "reduced", increasedContrast: false, reduceMotion: false)) { art in
                let ready = !art.landscapePending && (art.logo != nil) == (id == "displayed" || id == "light")
                    && (id != "light" || art.appearance.isLight)
                return Color.clear.onChange(of: ready, initial: true) { _, value in resolved = value }
            }
            let host = NSHostingController(rootView: root)
            host.sizingOptions = []
            window.contentViewController = host
            host.view.frame.size = size
            let deadline = ContinuousClock.now + .seconds(3)
            while !resolved, ContinuousClock.now < deadline {
                host.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertTrue(resolved, id)
        }
        let paths = requests.values.map { $0.url!.path }
        let visibleIDs = ["displayed", "light"]
        XCTAssertEqual(paths.filter { $0.hasSuffix("/Logo") }.sorted(),
                       visibleIDs.map { "/emby/Items/\($0)/Images/Logo" })
        for id in visibleIDs {
            XCTAssertEqual(paths.filter { $0.contains("/\(id)/") }, [
                "/emby/Items/\(id)/Images/Backdrop/0", "/emby/Items/\(id)/Images/Logo"])
        }
        XCTAssertFalse(paths.contains { $0.contains("/reduced/") || $0.contains("/no-backdrop/") })
        await model.shutdown()
    }

    func testMissingAndMalformedLandscapeImagesFallBackToDeclaredWidePrimary() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let wide = try png(width: 400, height: 225)
        let recorder = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            recorder.append(request)
            if request.url!.path.contains("Backdrop") { return (404, Data()) }
            return (200, request.url!.path.hasSuffix("Thumb") ? Data("invalid image".utf8) : wide)
        }
        let item = try media(["ImageTags": ["Primary": "still", "Thumb": "thumb"], "BackdropImageTags": ["missing"], "PrimaryImageAspectRatio": 16.0 / 9])
        let image = await PosterCache().load(key: "fallback", item: item, client: fixture.client, role: .landscape)
        XCTAssertEqual(try XCTUnwrap(image).size, NSSize(width: 400, height: 225))
        XCTAssertEqual(recorder.values.map { $0.url!.path.components(separatedBy: "/Images/").last! }, ["Backdrop/0", "Thumb", "Primary"])
    }

    func testOversizedDetailBackdropFallsBackToTheNextDeclaredImage() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let wide = try png(width: 400, height: 225)
        let recorder = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            recorder.append(request)
            return (200, request.url!.path.hasSuffix("/Backdrop/0") ? Data(count: 15 * 1024 * 1024 + 1) : wide)
        }
        let item = try media(["BackdropImageTags": ["oversized", "usable"], "ImageTags": ["Thumb": "unused"]])
        let image = await PosterCache().load(key: "oversized", item: item, client: fixture.client,
            role: .detailBackdrop, requestWidth: 2560)
        XCTAssertEqual(try XCTUnwrap(image).size, NSSize(width: 400, height: 225))
        XCTAssertEqual(recorder.values.map { $0.url!.path }, ["/emby/Items/movie/Images/Backdrop/0", "/emby/Items/movie/Images/Backdrop/1"])
    }

    func testPhysicallyPortraitBackdropIsRejectedAndNoUnknownPrimaryFallbackOccurs() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let portrait = try png(width: 200, height: 300)
        let wide = try png(width: 400, height: 225)
        let recorder = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            recorder.append(request)
            return (200, request.url!.path.hasSuffix("Thumb") ? wide : portrait)
        }
        let cache = PosterCache()
        let fallback = try media(["ImageTags": ["Primary": "poster", "Thumb": "thumb"], "BackdropImageTags": ["bad"]])
        let image = await cache.load(key: "physical", item: fallback, client: fixture.client, role: .landscape)
        XCTAssertEqual(try XCTUnwrap(image).size, NSSize(width: 400, height: 225))
        let missing = try media(["ImageTags": ["Primary": "poster"], "BackdropImageTags": ["bad"]])
        let noImage = await cache.load(key: "physical", item: missing, client: fixture.client, role: .landscape)
        XCTAssertNil(noImage)
        XCTAssertFalse(recorder.values.contains { $0.url!.path.hasSuffix("Primary") })
    }

    func testLaterOwnAndInheritedBackdropsRecoverFromMissingCorruptAndPortraitFirstImages() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let wide = try png(width: 400, height: 225)
        let portrait = try png(width: 200, height: 300)
        for owner in ["movie", "parent"] {
            for failure in ["missing", "corrupt", "portrait"] {
                let recorder = CacheRequests()
                ArtworkCacheURLProtocol.handler = { request in
                    recorder.append(request)
                    if request.url!.path.hasSuffix("/Backdrop/1") {
                        switch failure {
                        case "missing": return (404, Data())
                        case "corrupt": return (200, Data("invalid image".utf8))
                        default: return (200, portrait)
                        }
                    }
                    return (200, wide)
                }
                let values: [String: Any] = owner == "movie"
                    ? ["BackdropImageTags": ["", "broken", "good", "unused"], "ImageTags": ["Thumb": "unused-thumb"]]
                    : ["ParentBackdropItemId": "parent", "ParentBackdropImageTags": ["", "broken", "good", "unused"],
                       "ParentThumbItemId": "parent", "ParentThumbImageTag": "unused-thumb"]
                let cache = PosterCache()
                let item = try media(values)
                let image = await cache.load(key: "later-backdrop", item: item, client: fixture.client, role: .landscape)
                XCTAssertEqual(try XCTUnwrap(image).size, NSSize(width: 400, height: 225), "\(owner) / \(failure)")
                let hit = await cache.loadEntry(key: "later-backdrop", sources: item.artworkSources(for: .landscape),
                                                client: fixture.client, role: .landscape, requestWidth: 600)
                XCTAssertTrue(hit?.image === image)
                XCTAssertEqual(hit?.source, MediaArtworkSource(itemID: owner, type: .backdrop, tag: "good", index: 2),
                               "The detail preview must validate the decoded source even after a cache hit")
                XCTAssertEqual(recorder.values.map { $0.url!.path }, [
                    "/emby/Items/\(owner)/Images/Backdrop/1", "/emby/Items/\(owner)/Images/Backdrop/2"
                ], "The next declared backdrop must be tried before changing image type; stop after success")
            }
        }
    }

    func testDetailUpgradeSharesThePreferredImageButIgnoresCachedLowerPriorityFallbacks() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let wide = try png(width: 400, height: 225)
        let recorder = CacheRequests()
        let item = try media(["BackdropImageTags": ["wide"], "ImageTags": ["Thumb": "thumbnail"]])
        let sources = item.artworkSources(for: .detailBackdrop)
        let preferred = try XCTUnwrap(sources.first)
        let cache = PosterCache()
        func fetch(_ key: String, fromBanner: Bool) async throws -> PosterCache.Entry? {
            try await cache.requestEntry(key: key, sources: sources, client: fixture.client,
                                         role: .detailBackdrop, requestWidth: 2560, through: fromBanner ? preferred : nil)
        }
        ArtworkCacheURLProtocol.handler = { request in recorder.append(request); return (200, wide) }
        for bannerFirst in [true, false] {
            let key = "first-\(bannerFirst)"
            let first = try await fetch(key, fromBanner: bannerFirst)
            let second = try await fetch(key, fromBanner: !bannerFirst)
            XCTAssertEqual(first?.source, preferred)
            XCTAssertTrue(first === second)
        }
        XCTAssertEqual(recorder.values.count, 2, "Reopening from a different route must reuse the 2560 Backdrop")

        ArtworkCacheURLProtocol.handler = { request in
            recorder.append(request)
            return request.url!.path.hasSuffix("/Thumb") ? (200, wide) : (404, Data())
        }
        let thumb = try await fetch("fallback", fromBanner: false)
        XCTAssertEqual(thumb?.source.type, .thumb)
        let unavailable = try await fetch("fallback", fromBanner: true)
        XCTAssertNil(unavailable, "Do not downgrade the banner to a different cached image")
        XCTAssertEqual(recorder.values.count, 5, "Retry only the Backdrop, not the lower priority Thumb")
        ArtworkCacheURLProtocol.handler = { request in recorder.append(request); return (200, wide) }
        let recovered = try await fetch("fallback", fromBanner: true)
        let ordinary = try await fetch("fallback", fromBanner: false)
        XCTAssertEqual(recovered?.source, preferred)
        XCTAssertTrue(ordinary === recovered)
        XCTAssertEqual(recorder.values.count, 6)
    }

    func testAuthorizationFailureStopsFallbackAndIdentitySeparatesCachedImages() async throws {
        let fixture = makeClient()
        let other = makeClient(userID: "other", connectionID: fixture.client.connection.id)
        defer {
            fixture.session.invalidateAndCancel(); other.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        let wide = try png(width: 400, height: 225)
        let recorder = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in recorder.append(request); return (401, Data()) }
        let item = try media(["ImageTags": ["Thumb": "thumb"], "BackdropImageTags": ["wide"]])
        let cache = PosterCache()
        let rejected = await cache.load(key: "same", item: item, client: fixture.client, role: .landscape)
        XCTAssertNil(rejected)
        XCTAssertEqual(recorder.values.count, 1)
        ArtworkCacheURLProtocol.handler = { request in recorder.append(request); return (200, wide) }
        let first = await cache.load(key: "same", item: item, client: fixture.client, role: .landscape)
        let second = await cache.load(key: "same", item: item, client: other.client, role: .landscape)
        XCTAssertNotNil(first); XCTAssertNotNil(second)
        XCTAssertFalse(first === second)
        XCTAssertEqual(recorder.values.count, 3, "Even reused connection IDs must not share another account's image")
    }

    func testRevokingAnInFlightLogoAllowsANewRequestWithoutReusingOldInk() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let gate = PosterRequestGate(limit: 1)
        let cache = PosterCache(gate: gate)
        let sources = try media(["ImageTags": ["Logo": "declared"]]).artworkSources(for: .logo)
        let data = try XCTUnwrap(NSImage(size: NSSize(width: 120, height: 40), flipped: false) { rect in
            NSColor.white.setFill()
            rect.insetBy(dx: 12, dy: 6).fill()
            return true
        }.tiffRepresentation)
        let requests = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in requests.append(request); return (200, data) }
        await gate.acquire()
        let stale = Task { await cache.loadLogo(key: "film", sources: sources, client: fixture.client) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await gate.waitingCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = await gate.waitingCount
        XCTAssertEqual(waiting, 1)
        cache.remove(connectionID: fixture.client.connection.id)
        let fresh = Task { await cache.loadLogo(key: "film", sources: sources, client: fixture.client) }
        await gate.release()
        let previous = await stale.value
        let current = await fresh.value
        XCTAssertNil(previous)
        XCTAssertNotNil(current)
        XCTAssertTrue(current === cache.cachedLogo(key: "film", connection: fixture.client.connection, sources: sources))
        XCTAssertEqual(requests.values.map { $0.url!.path }, ["/emby/Items/movie/Images/Logo"])
    }

    func testRevokedQueuedLandscapeRequestDoesNotSendOrPoisonCache() async throws {
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let gate = PosterRequestGate(limit: 1)
        let cache = PosterCache(gate: gate)
        let item = try media(["BackdropImageTags": ["wide"], "ImageTags": ["Thumb": "thumb"]])
        let recorder = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in recorder.append(request); return (404, Data()) }
        await gate.acquire()
        let load = Task { await cache.load(key: "queued", item: item, client: fixture.client, role: .landscape) }
        let deadline = Date().addingTimeInterval(2)
        while await gate.waitingCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = await gate.waitingCount
        XCTAssertEqual(waiting, 1)
        cache.remove(connectionID: fixture.client.connection.id)
        await gate.release()
        let image = await load.value
        XCTAssertNil(image)
        XCTAssertTrue(recorder.values.isEmpty)
        let wide = try png(width: 400, height: 225)
        ArtworkCacheURLProtocol.handler = { request in recorder.append(request); return (200, wide) }
        let fresh = await cache.load(key: "queued", item: item, client: fixture.client, role: .landscape)
        XCTAssertNotNil(fresh)
        XCTAssertEqual(recorder.values.count, 1)
    }

    func testBrowseArtworkRestoresPosterAndHeroBeforeNetworkAndWithdrawsDeniedPreview() async throws {
        let directory = try thumbnailDirectory()
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let item = try media(["ImageTags": ["Primary": "card", "Thumb": "scene"], "BackdropImageTags": ["missing"]])
        for kind in [ContinuingCache.ArtworkKind.poster, .hero] {
            let sources = item.artworkSources(for: kind.role)
            let width = kind.maximumDimension
            let first = ContinuingCache(directory: directory)
            let data = try png(width: kind == .poster ? 120 : 960, height: kind == .poster ? 180 : 540)
            ArtworkCacheURLProtocol.handler = { $0.url!.path.contains("Backdrop") ? (404, Data()) : (200, data) }
            let live = await PosterCache().loadBrowseEntry(key: "fresh", sources: sources, client: fixture.client,
                kind: kind, requestWidth: width, store: first) { _ in XCTFail("Unexpected first-launch preview") }
            XCTAssertEqual(live?.source, sources.last)
            XCTAssertEqual(live?.isPreview, false)
            await first.flush()

            let store = ContinuingCache(directory: directory)
            let gate = PosterRequestGate(limit: 1), cache = PosterCache(gate: gate)
            ArtworkCacheURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
            await gate.acquire()
            var visible: PosterCache.Entry?
            let task = Task {
                await cache.loadBrowseEntry(key: "restart", sources: sources, client: fixture.client,
                    kind: kind, requestWidth: width, store: store) { visible = $0 }
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while await gate.waitingCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(visible?.source, sources.last)
            XCTAssertEqual(visible?.isPreview, true)
            XCTAssertEqual(visible?.image.size, live?.image.size)
            await gate.release()
            let offline = await task.value
            XCTAssertTrue(offline === visible)

            ArtworkCacheURLProtocol.handler = { _ in (403, Data()) }
            let denied = await cache.loadBrowseEntry(key: "restart", sources: sources, client: fixture.client,
                kind: kind, requestWidth: width, store: store) { _ in }
            XCTAssertNil(denied, "The offline preview must not satisfy a later request")
            let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: fixture.client.connection,
                sources: sources, width: width, kind: kind))
            let removed = await store.loadArtwork(key)
            XCTAssertNil(removed)
        }
    }

    func testBrowseArtworkHomePreviewHandsOffToDetailAndRetiresOnTrustFailure() async throws {
        try await assertColdPreviewRetired { throw URLError(.serverCertificateUntrusted) }
    }

    func testBrowseArtworkColdHomePreviewRetiresOnGoneOrCorruptDetailImage() async throws {
        try await assertColdPreviewRetired { (410, Data()) }
        try await assertColdPreviewRetired { (200, Data("invalid".utf8)) }
    }

    private func assertColdPreviewRetired(_ response: @escaping () throws -> (Int, Data)) async throws {
        let fixture = makeClient(), connection = fixture.client.connection
        let directory = try thumbnailDirectory()
        let seed = ContinuingCache(directory: directory)
        let movie = try media(["BackdropImageTags": ["scene"]])
        seed.saveBrowse(.init(libraryIDs: ["library"], items: [movie], homeLibraryID: "library",
                              homeLibraries: [MediaLibrary(id: "library", name: "Fixture")], recommendations: [movie]),
                        scope: .home, for: connection)
        let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: connection, sources: movie.landscapeArtworkSources,
                                                           width: 1600, kind: .hero))
        let data = try XCTUnwrap(NSImage(size: NSSize(width: 320, height: 180), flipped: false) { rect in
            NSColor.blue.setFill(); rect.fill(); return true
        }.tiffRepresentation)
        seed.saveArtwork(try XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage), sourceIndex: 0, key: key)
        await seed.flush()
        let store = ContinuingCache(directory: directory)
        let model = ApplicationModel(storage: CreditFixtureStorage(connection),
            credentials: CredentialAccess(read: { _ in "fixture" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { _, _, _ in fixture.client }, continuingCache: store)
        let gate = DispatchSemaphore(value: 0), requests = CacheRequests(), views = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            if request.url?.path.hasSuffix("/Views") == true { views.append(request) }
            guard request.url?.path.contains("/Images/") == true else { throw ArtworkCacheURLProtocol.Delay.untilCancelled }
            requests.append(request)
            if request.url?.query?.contains("MaxWidth=1600") == true { throw URLError(.notConnectedToInternet) }
            _ = gate.wait(timeout: .now() + 5)
            return try response()
        }
        let size = NSSize(width: 320, height: 180)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            gate.signal()
            window.contentViewController = nil
            window.close()
            fixture.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        model.refresh()
        let restored = ContinuousClock.now + .seconds(3)
        while views.values.isEmpty, ContinuousClock.now < restored { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(views.values.count, 1)
        XCTAssertEqual(model.selectedLibraryID, "")
        XCTAssertEqual(model.homeDisplayLibraryID, "library")
        let item = try XCTUnwrap(model.homeRecommendations.first)
        var artwork: HomeArtworkSnapshot?
        let home = NSHostingController(rootView: MediaPoster(model: model, item: item, role: .landscape,
            requestWidth: 1600, showsPlaceholder: false, reportsHomeArtwork: true)
            .onPreferenceChange(HomeArtworkPreferenceKey.self) { artwork = $0 })
        window.contentViewController = home
        home.view.frame.size = size
        let homeDeadline = ContinuousClock.now + .seconds(3)
        while artwork == nil || requests.values.isEmpty, ContinuousClock.now < homeDeadline {
            home.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = try XCTUnwrap(artwork)
        let original = try XCTUnwrap(snapshot.original)
        XCTAssertTrue(original.isPreview)
        XCTAssertTrue(snapshot.homeAppearance.hasArtwork)

        model.showDetail(item, fromHero: true)
        XCTAssertEqual(model.selectedLibraryID, "")
        XCTAssertEqual(model.homeDisplayLibraryID, "library")
        XCTAssertEqual(model.detail?.id, item.id)
        var states: [Bool] = []
        let detail = NSHostingController(rootView: DetailArtworkHost(model: model, item: item, preview: snapshot,
            policyOverride: HomeAtmospherePolicy(reduceTransparency: false, increasedContrast: false, reduceMotion: true)) { art in
            Color.clear.onChange(of: art.landscape === original.image, initial: true) { _, visible in states.append(visible) }
        })
        window.contentViewController = detail
        detail.view.frame.size = size
        let mounted = ContinuousClock.now + .seconds(3)
        while states.isEmpty || requests.values.count < 2, ContinuousClock.now < mounted {
            detail.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(states, [true], "The first detail frame must keep the exact preview, with no empty flash")
        gate.signal()
        let resolved = ContinuousClock.now + .seconds(3)
        while states.last != false, ContinuousClock.now < resolved { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(states, [true, false])
        let disk = await store.loadArtwork(key)
        XCTAssertNil(disk)
        await model.shutdown()
    }

    func testBrowseArtworkManualRefreshRetriesOnlyUnverifiedVisibleImages() async throws {
        let fixture = makeClient(), connection = fixture.client.connection
        let store = ContinuingCache(directory: try thumbnailDirectory())
        let model = ApplicationModel(storage: CreditFixtureStorage(connection),
            credentials: CredentialAccess(read: { _ in "fixture" }, save: { _, _ in }, remove: { _ in }),
            clientFactory: { _, _, _ in fixture.client }, continuingCache: store)
        model.libraries = [MediaLibrary(id: "library", name: "Fixture")]
        model.selectedLibraryID = "library"
        let movie = try media(["BackdropImageTags": ["scene"], "ImageTags": ["Logo": "title"]])
        let neighbor = try media(["Id": "hidden", "BackdropImageTags": ["scene"], "ImageTags": ["Logo": "title"]])
        let scene = try XCTUnwrap(NSImage(size: NSSize(width: 320, height: 180), flipped: false) { rect in
            NSColor.blue.setFill(); rect.fill(); return true
        }.tiffRepresentation)
        let logo = try XCTUnwrap(NSImage(size: NSSize(width: 120, height: 40), flipped: false) { rect in
            NSColor.white.setFill(); rect.insetBy(dx: 12, dy: 6).fill(); return true
        }.tiffRepresentation)
        let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: connection,
            sources: movie.landscapeArtworkSources, width: 1600, kind: .hero))
        store.saveArtwork(try XCTUnwrap(NSBitmapImageRep(data: scene)?.cgImage), sourceIndex: 0, key: key)
        let requests = CacheRequests(), views = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/Views") { views.append(request) }
            guard path.contains("/Images/") else { throw ArtworkCacheURLProtocol.Delay.untilCancelled }
            requests.append(request)
            if requests.values.filter({ $0.url?.path == path }).count == 1 { return (503, Data()) }
            return (200, path.hasSuffix("/Logo") ? logo : scene)
        }
        var banner: HomeArtworkSnapshot?, hasLogo = false
        let host = NSHostingController(rootView: VStack {
            MediaPoster(model: model, item: movie, role: .landscape, requestWidth: 1600, reportsHomeArtwork: true)
                .onPreferenceChange(HomeArtworkPreferenceKey.self) { banner = $0 }
            FilmLogoHost(model: model, item: movie, hasBackdrop: true) { entry in
                Color.clear.onChange(of: entry != nil, initial: true) { _, shown in hasLogo = shown }
            }
            MediaPoster(model: model, item: neighbor, role: .landscape, requestWidth: 1600,
                        reportsHomeArtwork: true, contributesHomeArtwork: false, allowsManualRefresh: false)
            FilmLogoHost(model: model, item: neighbor, hasBackdrop: true, active: false) { _ in Color.clear }
        }.frame(width: 320, height: 360))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 360), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        defer {
            window.contentViewController = nil
            window.close()
            fixture.session.invalidateAndCancel()
            ArtworkCacheURLProtocol.handler = nil
        }
        let initial = ContinuousClock.now + .seconds(3)
        while banner == nil || requests.values.count < 3, ContinuousClock.now < initial {
            try await Task.sleep(for: .milliseconds(10))
        }
        let first = try XCTUnwrap(banner)
        XCTAssertEqual(first.original?.isPreview, true)
        XCTAssertFalse(hasLogo)
        model.refreshFromToolbar()
        let retry = ContinuousClock.now + .seconds(3)
        while !hasLogo || banner?.original?.isPreview != false || views.values.isEmpty, ContinuousClock.now < retry {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(banner?.requestKey, first.requestKey)
        XCTAssertEqual(banner?.original?.isPreview, false)
        XCTAssertTrue(hasLogo)
        model.refreshFromToolbar()
        let verified = ContinuousClock.now + .seconds(3)
        while views.values.count < 2, ContinuousClock.now < verified { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(views.values.count, 2)
        let paths = requests.values.compactMap { $0.url?.path }
        XCTAssertEqual(paths.filter { $0.contains("/hidden/") }.count, 1, "Only the initial neighboring backdrop may preload")
        XCTAssertEqual(paths.filter { $0.contains("/movie/") && $0.hasSuffix("/Logo") }.count, 2)
        XCTAssertEqual(paths.filter { $0.contains("/movie/") && $0.contains("/Backdrop/") }.count, 2)
        await model.shutdown()
    }

    func testBrowseArtworkLogoPreservesAlphaAndCoalescesWithoutPromotingPreview() async throws {
        let directory = try thumbnailDirectory()
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let connection = fixture.client.connection
        let sources = try media(["ImageTags": ["Logo": "mark"]]).artworkSources(for: .logo)
        let first = ContinuingCache(directory: directory)
        let data = try XCTUnwrap(NSImage(size: NSSize(width: 120, height: 40), flipped: false) { rect in
            NSColor.white.setFill()
            rect.insetBy(dx: 12, dy: 6).fill()
            return true
        }.tiffRepresentation)
        ArtworkCacheURLProtocol.handler = { _ in (200, data) }
        let live = await PosterCache().loadBrowseEntry(key: "first", sources: sources, client: fixture.client,
            kind: .logo, requestWidth: 600, store: first) { _ in XCTFail("Unexpected first-launch preview") }
        XCTAssertEqual(live?.logoInk?.isLight, true)
        await first.flush()
        let store = ContinuingCache(directory: directory)
        let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: connection, sources: sources, width: 600, kind: .logo))
        let record = await store.loadArtwork(key)
        XCTAssertEqual(record?.data.starts(with: [0x89, 0x50, 0x4e, 0x47]), true)

        let gate = PosterRequestGate(limit: 1), cache = PosterCache(gate: gate)
        let requests = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in requests.append(request); return (200, data) }
        await gate.acquire()
        var previews: [PosterCache.Entry] = []
        func request() -> Task<PosterCache.Entry?, Never> {
            Task {
                await cache.loadBrowseEntry(key: "restart", sources: sources, client: fixture.client,
                    kind: .logo, requestWidth: 600, store: store) { preview in
                        cache.rememberVisibleLogo(preview, key: "restart", connection: connection)
                        previews.append(preview)
                    }
            }
        }
        let firstRequest = request()
        let deadline = ContinuousClock.now + .seconds(3)
        while previews.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let bridge = cache.displayedLogoPreview(key: "restart", connection: connection, sources: sources)
        XCTAssertTrue(bridge === previews.first)
        XCTAssertNil(cache.displayedLogoPreview(key: "different-grant", connection: connection, sources: sources))
        let secondRequest = request()
        while previews.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(previews.count, 2)
        for preview in previews {
            XCTAssertTrue(preview.isPreview)
            XCTAssertEqual(preview.logoInk?.isLight, true, "Transparent ink detection must survive the disk round trip")
            XCTAssertTrue(bridge === preview)
        }
        XCTAssertNil(cache.cachedLogo(key: "restart", connection: connection, sources: sources))
        await gate.release()
        let home = await firstRequest.value, detail = await secondRequest.value
        XCTAssertEqual(requests.values.count, 1)
        XCTAssertTrue(home === detail)
        XCTAssertEqual(home?.isPreview, false)
        await store.flush()

        ArtworkCacheURLProtocol.handler = { _ in throw URLError(.serverCertificateUntrusted) }
        let later = PosterCache()
        var stale: PosterCache.Entry?
        let untrusted = await later.loadBrowseEntry(key: "later", sources: sources, client: fixture.client,
            kind: .logo, requestWidth: 600, store: store) { preview in
                stale = preview
                later.rememberVisibleLogo(preview, key: "later", connection: connection)
            }
        XCTAssertNil(untrusted)
        XCTAssertNil(later.displayedLogoPreview(key: "later", connection: connection, sources: sources))
        XCTAssertEqual(stale?.isPreview, true)
        let removed = await store.loadArtwork(key)
        XCTAssertNil(removed)
    }

    func testBrowseArtworkHeroBudgetTracksInterleavedStores() async throws {
        let directory = try thumbnailDirectory()
        let stores = [ContinuingCache(directory: directory), ContinuingCache(directory: directory)]
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel() }
        let image = try XCTUnwrap(NSBitmapImageRep(data: png(width: 64, height: 36))?.cgImage)
        for index in 0..<11 {
            let source = MediaArtworkSource(itemID: "movie", type: .thumb, tag: "scene-\(index)")
            let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: fixture.client.connection,
                sources: [source], width: 1600, kind: .hero))
            let store = stores[index % 2]
            store.saveArtwork(image, sourceIndex: 0, key: key)
            let written = await store.loadArtwork(key)
            XCTAssertNotNil(written)
        }
        let folder = directory.appendingPathComponent("ContinuingCache")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".hero") }.count, 10)
    }

    func testBrowseArtworkBudgetsAreIndependentAndPurgeLeavesPageDataIntact() async throws {
        let directory = try thumbnailDirectory()
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel() }
        let store = ContinuingCache(directory: directory)
        let connection = fixture.client.connection
        let image = try XCTUnwrap(NSBitmapImageRep(data: png(width: 64, height: 36))?.cgImage)
        let item = try media(["ImageTags": ["Thumb": "tag"]])
        store.save(.init(libraryIDs: ["library"], homeLibraryID: nil, items: [item]), scope: .all, for: connection)
        let kinds: [ContinuingCache.ArtworkKind] = [.continuing, .poster, .hero, .logo]
        for kind in kinds {
            for index in 0...kind.limit {
                let source = MediaArtworkSource(itemID: "movie", type: .thumb, tag: "private-tag-\(index)")
                let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: connection, sources: [source], width: 600, kind: kind))
                store.saveArtwork(image, sourceIndex: 0, key: key)
            }
        }
        await store.flush()
        let folder = directory.appendingPathComponent("ContinuingCache")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for kind in kinds {
            let matches = files.filter { $0.pathExtension == kind.rawValue }
            XCTAssertEqual(matches.count, kind.limit)
            let sample = try XCTUnwrap(matches.first)
            XCTAssertFalse(sample.lastPathComponent.contains("private-tag"))
            let attrs = try FileManager.default.attributesOfItem(atPath: sample.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
        let restarted = ContinuingCache(directory: directory)
        restarted.removeAllArtwork(connectionID: connection.id)
        await restarted.flush()
        let page = await restarted.load(.all, for: connection)
        XCTAssertEqual(page?.items.map(\.id), [item.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }

    func testContinuingPreviewPaintsBeforeTheNetworkGateAndPreservesFallbackOnlyWhileAllowed() async throws {
        let directory = try thumbnailDirectory()
        let fixture = makeClient()
        let sources = try media(["BackdropImageTags": ["absent"], "ImageTags": ["Thumb": "version-1"]])
            .artworkSources(for: .landscape)
        let first = ContinuingCache(directory: directory)
        let wide = try png(width: 400, height: 225)
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        ArtworkCacheURLProtocol.handler = { $0.url!.path.hasSuffix("Thumb") ? (200, wide) : (404, Data()) }
        let live = await PosterCache().loadContinuingEntry(key: "session-1", sources: sources, client: fixture.client,
            requestWidth: 600, store: first) { _ in XCTFail("Unexpected first-launch preview") }
        XCTAssertEqual(live?.source, sources.last)
        await first.flush()

        let store = ContinuingCache(directory: directory)
        let gate = PosterRequestGate(limit: 1)
        let restarted = PosterCache(gate: gate)
        var visible: PosterCache.Entry?
        ArtworkCacheURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        await gate.acquire()
        let load = Task {
            await restarted.loadContinuingEntry(key: "session-2", sources: sources, client: fixture.client,
                requestWidth: 600, store: store) { visible = $0 }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while await gate.waitingCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let queued = await gate.waitingCount
        XCTAssertEqual(queued, 1)
        XCTAssertEqual(visible?.source, sources.last)
        XCTAssertEqual(visible?.image.size, NSSize(width: 400, height: 225))
        await gate.release()
        let offline = await load.value
        XCTAssertNotNil(offline)
        XCTAssertTrue(offline === visible)

        ArtworkCacheURLProtocol.handler = { _ in (403, Data()) }
        let denied = await restarted.loadContinuingEntry(key: "session-2", sources: sources, client: fixture.client,
            requestWidth: 600, store: store) { _ in }
        XCTAssertNil(denied)
        let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: fixture.client.connection, sources: sources, width: 600))
        let removed = await store.loadArtwork(key)
        XCTAssertNil(removed)

        store.saveArtwork(try XCTUnwrap(NSBitmapImageRep(data: wide)?.cgImage), sourceIndex: 1, key: key)
        ArtworkCacheURLProtocol.handler = { _ in throw URLError(.serverCertificateUntrusted) }
        var initiallyVisible = false
        let untrusted = await restarted.loadContinuingEntry(key: "session-2", sources: sources, client: fixture.client,
            requestWidth: 600, store: store) { _ in initiallyVisible = true }
        XCTAssertTrue(initiallyVisible)
        XCTAssertNil(untrusted)
        let untrustedBytes = await store.loadArtwork(key)
        XCTAssertNil(untrustedBytes)
    }

    func testContinuingArtworkFirstLoadedInSeriesDetailAlsoGetsAnOfflinePreview() async throws {
        let directory = try thumbnailDirectory()
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let sources = try media(["Type": "Episode", "ImageTags": ["Thumb": "scene"]]).artworkSources(for: .landscape)
        let cache = PosterCache(), store = ContinuingCache(directory: directory)
        let data = try png(width: 320, height: 180)
        let requests = CacheRequests()
        ArtworkCacheURLProtocol.handler = { request in requests.append(request); return (200, data) }
        let detail = await cache.loadEntry(key: "episode", sources: sources, client: fixture.client, role: .landscape, requestWidth: 600)
        let card = await cache.loadContinuingEntry(key: "episode", sources: sources, client: fixture.client,
            requestWidth: 600, store: store) { _ in XCTFail("Expected a memory hit") }
        XCTAssertNotNil(card)
        XCTAssertTrue(detail === card)
        XCTAssertEqual(requests.values.count, 1)
        await store.flush()

        ArtworkCacheURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        var previewed = false
        let restored = await PosterCache().loadContinuingEntry(key: "restarted", sources: sources, client: fixture.client,
            requestWidth: 600, store: ContinuingCache(directory: directory)) { _ in previewed = true }
        XCTAssertTrue(previewed)
        XCTAssertEqual(restored?.source, sources.first)
    }

    func testContinuingArtworkSurvivesProgressInvalidationButNotAColdReducedGrantWithoutRows() async throws {
        let directory = try thumbnailDirectory()
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let connection = fixture.client.connection
        let movie = try media(["ImageTags": ["Thumb": "scene"]])
        let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: connection, sources: movie.landscapeArtworkSources, width: 600))
        let store = ContinuingCache(directory: directory)
        let preview = try XCTUnwrap(NSBitmapImageRep(data: png(width: 320, height: 180))?.cgImage)
        store.saveArtwork(preview, sourceIndex: 0, key: key)
        for scope in [ContinuingCache.Scope.home, .all] {
            store.save(.init(libraryIDs: ["library"], homeLibraryID: nil, items: [movie]), scope: scope, for: connection)
        }
        func model(_ cache: ContinuingCache) -> ApplicationModel {
            ApplicationModel(storage: CreditFixtureStorage(connection),
                credentials: CredentialAccess(read: { _ in "fixture" }, save: { _, _ in }, remove: { _ in }),
                clientFactory: { _, _, _ in fixture.client }, continuingCache: cache)
        }
        let first = model(store)
        first.player = NativePlaybackController(item: movie, connection: connection, client: fixture.client) { _, _ in true }
        first.player = nil
        await first.shutdown()
        let next = ContinuingCache(directory: directory)
        let held = await next.loadArtwork(key)
        XCTAssertNotNil(held)
        for scope in [ContinuingCache.Scope.home, .all] {
            let rows = await next.load(scope, for: connection)
            XCTAssertEqual(rows?.items.map(\.id), [movie.id], "Opening a player cannot invalidate a confirmed snapshot")
        }
        ArtworkCacheURLProtocol.handler = { _ in (200, Data(#"{"Items":[]}"#.utf8)) }
        let restarted = model(next)
        restarted.refresh()
        let deadline = ContinuousClock.now + .seconds(3)
        while !restarted.homeContentReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(restarted.homeContentReady && restarted.libraries.isEmpty && !restarted.catalogFailed)
        await restarted.shutdown()
        let withdrawn = await next.loadArtwork(key)
        XCTAssertNil(withdrawn)
        for scope in [ContinuingCache.Scope.home, .all] {
            let rows = await next.load(scope, for: connection)
            XCTAssertNil(rows, "Losing access still retires cached media and artwork")
        }
    }

    func testContinuingArtworkBindsAccountTagSizeAndContentsAndOnlyEvictsItsOwnFiles() async throws {
        let directory = try thumbnailDirectory()
        let store = ContinuingCache(directory: directory)
        let fixture = makeClient()
        let other = makeClient(userID: "other", connectionID: fixture.client.connection.id)
        defer { fixture.session.invalidateAndCancel(); other.session.invalidateAndCancel() }
        let connection = fixture.client.connection
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png(width: 64, height: 36))?.cgImage)
        func key(_ id: String, _ server: ServerConnection, _ width: Int = 600) throws -> ContinuingCache.ArtworkKey {
            let source = MediaArtworkSource(itemID: "item", type: .thumb, tag: id)
            return try XCTUnwrap(ContinuingCache.ArtworkKey(connection: server, sources: [source], width: width))
        }
        let newest = try key("private-tag", connection)
        store.saveArtwork(bitmap, sourceIndex: 0, key: newest)
        let hit = await store.loadArtwork(newest)
        XCTAssertEqual(hit?.index, 0)
        XCTAssertTrue(hit?.data.starts(with: [0xff, 0xd8]) == true, "Only the re-encoded JPEG belongs on disk")
        for mismatch in try [key("changed", connection), key("private-tag", other.client.connection), key("private-tag", connection, 300)] {
            let miss = await store.loadArtwork(mismatch)
            XCTAssertNil(miss)
        }
        let folder = directory.appendingPathComponent("ContinuingCache")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        var bytes = try Data(contentsOf: file)
        for value in ["fixture.test", "fixture-token", "private-tag"] {
            XCTAssertFalse(file.lastPathComponent.contains(value))
            XCTAssertNil(bytes.range(of: Data(value.utf8)))
        }
        bytes[bytes.count - 1] ^= 0x42
        try bytes.write(to: file)
        let broken = await store.loadArtwork(newest)
        XCTAssertNil(broken)

        var separate = connection
        separate.id = UUID()
        let retained = try key("another", separate)
        store.saveArtwork(bitmap, sourceIndex: 0, key: retained)
        for i in 0...ContinuingCache.thumbnailLimit {
            store.saveArtwork(bitmap, sourceIndex: 0, key: try key("v\(i)", connection))
        }
        await store.flush()
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.count, ContinuingCache.thumbnailLimit + 1)
        store.remove(connectionID: connection.id)
        let kept = await store.loadArtwork(retained)
        XCTAssertNotNil(kept)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }

    func testRemovingConnectionDuringQueuedThumbnailRefreshCannotRecreateDiskPreview() async throws {
        let directory = try thumbnailDirectory()
        let fixture = makeClient()
        defer { fixture.session.invalidateAndCancel(); ArtworkCacheURLProtocol.handler = nil }
        let server = fixture.client.connection
        let sources = try media(["ImageTags": ["Thumb": "old"]]).artworkSources(for: .landscape)
        let key = try XCTUnwrap(ContinuingCache.ArtworkKey(connection: server, sources: sources, width: 600))
        let store = ContinuingCache(directory: directory)
        let wide = try png(width: 128, height: 72)
        store.saveArtwork(try XCTUnwrap(NSBitmapImageRep(data: wide)?.cgImage), sourceIndex: 0, key: key)
        ArtworkCacheURLProtocol.handler = { _ in (200, wide) }
        let gate = PosterRequestGate(limit: 1), cache = PosterCache(gate: gate)
        await gate.acquire()
        var previewed = false
        let load = Task {
            await cache.loadContinuingEntry(key: "session", sources: sources, client: fixture.client,
                                            requestWidth: 600, store: store) { _ in previewed = true }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while await gate.waitingCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(previewed)
        cache.remove(connectionID: server.id)
        store.remove(connectionID: server.id)
        await gate.release()
        let result = await load.value
        let disk = await store.loadArtwork(key)
        XCTAssertNil(result)
        XCTAssertNil(disk)
    }

    private func thumbnailDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func png(width: Int, height: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func media(_ extra: [String: Any]) throws -> MediaItem {
        var json: [String: Any] = ["Id": "movie", "Name": "Fixture", "Type": "Movie"]
        json.merge(extra) { _, new in new }
        return try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func makeClient(userID: String = "viewer", connectionID: UUID = UUID()) -> (client: MediaServerClient, session: URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtworkCacheURLProtocol.self]
        let session = URLSession(configuration: configuration)
        var connection = ServerConnection(kind: .emby, name: "Fixture", baseURL: URL(string: "https://fixture.test/emby")!,
                                          serverID: "server", userID: userID, username: userID, libraryIDs: ["library"])
        connection.id = connectionID
        return (MediaServerClient(connection: connection, token: "fixture-token", deviceID: "device", session: session), session)
    }
}

private final class CacheRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    var values: [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }
    func append(_ request: URLRequest) { lock.lock(); defer { lock.unlock() }; requests.append(request) }
}

private final class ArtworkCacheURLProtocol: URLProtocol {
    enum Delay: Error { case untilCancelled }
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch Delay.untilCancelled {
            // Leave Views unresolved without blocking the session's image requests.
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private final class CreditFixtureStorage: ApplicationPersisting {
    var saved = SavedApplication()
    init(_ connection: ServerConnection) {
        saved.connections = [connection]
        saved.selectedID = connection.id
    }
    func load() throws -> SavedApplication { saved }
    func save(_ value: SavedApplication) throws { saved = value }
}
