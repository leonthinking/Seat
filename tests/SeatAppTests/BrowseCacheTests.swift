import Foundation
import SeatCore
import XCTest
@testable import SeatApp

final class BrowseCacheTests: XCTestCase {
    private typealias Entry = ContinuingCache.BrowseEntry
    private typealias Scope = ContinuingCache.BrowseScope
    private let connection = ServerConnection(kind: .emby, name: "private-name", baseURL: URL(string: "https://private-host.test")!,
                                              serverID: "private-server", userID: "private-user", username: "private-login",
                                              libraryIDs: ["a", "b", "removed"])
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let libraries = [MediaLibrary(id: "b", name: "剧集", collectionType: "tvshows"),
                             MediaLibrary(id: "a", name: "电影", collectionType: "movies")]
    private var empty: Entry { Entry(libraryIDs: ["b", "a"], items: []) }
    private var home: Entry { Entry(libraryIDs: ["b", "a"], items: [], homeLibraryID: "a", homeLibraries: libraries) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func file(_ scope: Scope) -> URL {
        directory.appendingPathComponent("ContinuingCache").appendingPathComponent(ContinuingCache.browseFilename(scope, connection.id))
    }

    private func libraryFile(_ id: String) -> URL {
        directory.appendingPathComponent("ContinuingCache").appendingPathComponent(ContinuingCache.libraryFilename(id, connection.id))
    }

    private func assertMiss(_ cache: ContinuingCache, _ scope: Scope, for server: ServerConnection? = nil,
                            file: StaticString = #filePath, line: UInt = #line) async {
        let result = await cache.loadBrowse(scope, for: server ?? connection)
        XCTAssertNil(result, file: file, line: line)
    }

    private func rows() throws -> [MediaItem] {
        try JSONDecoder().decode([MediaItem].self, from: Data(#"""
        [
          {"Id":"m","Type":"Movie","Name":"电影","Overview":"城市中的旅行","SortName":"film/title","Genres":["剧情","动作"],
           "ProductionYear":2020,"CommunityRating":8.4,"OfficialRating":"PG","RunTimeTicks":100000000,
           "UserData":{"IsFavorite":true,"PlaybackPositionTicks":10000000,"Played":false},
           "ImageTags":{"Primary":"poster","Thumb":"preview","Logo":"title","Other":"secret-other"},"BackdropImageTags":["","scene"],
           "People":[{"Name":"secret-person"}],"MediaStreams":[{"DeliveryUrl":"https://secret-host.test/sub"}],
           "MediaSources":[{"Id":"secret-source","Path":"/Volumes/secret-file"},{"Id":"secret-backup","DirectStreamUrl":"https://secret-host.test/?api_key=secret-key"}]},
          {"Id":"s1","Type":"Series","Name":"同名 第 1 季","Overview":"https://secret-host.test/?api_key=secret-token"},
          {"Id":"s2","Type":"Series","Name":"同名 第 2 季","UserData":{"IsFavorite":false},"Overview":"token=secret-token"},
          {"Id":"e","Type":"Episode","Name":"出发","SeriesId":"s1","SeriesName":"同名","SeasonId":"first","IndexNumber":2,
           "UserData":{"IsFavorite":true}}
        ]
        """#.utf8))
    }

    private func seedForChange(_ cache: ContinuingCache, item: MediaItem, profile: ServerConnection) throws {
        let items = try rows()
        for scope in [ContinuingCache.Scope.home, .all] {
            cache.save(.init(libraryIDs: home.libraryIDs, homeLibraryID: nil, items: [item]), scope: scope, for: profile)
        }
        cache.saveBrowse(.init(libraryIDs: home.libraryIDs, items: [items[1], item], homeLibraryID: "a",
                              homeLibraries: libraries, recommendations: [item, items[1]]), scope: .home, for: profile)
        cache.saveBrowse(.init(libraryIDs: home.libraryIDs, items: [item, items[1]], seriesLibraryIDs: ["s1": ["b"]]),
                         scope: .catalog, for: profile)
        cache.saveBrowse(.init(libraryIDs: home.libraryIDs, items: [item, items[3]]), scope: .favorites, for: profile)
        cache.saveLibrary(.init(libraries: libraries, libraryID: "a", items: [item, items[3]]), for: profile)
        cache.saveLibrary(.init(libraries: libraries, libraryID: "b", items: [items[1]]), for: profile)
    }

    func testDiskChangePatchesEveryExistingCopyWithoutRewritingOtherLibraries() async throws {
        let cache = ContinuingCache(directory: directory)
        var movie = try rows()[0]
        movie.id = "movie-1_2"
        try seedForChange(cache, item: movie, profile: connection)
        await cache.flush()
        let marker = Date(timeIntervalSince1970: 1)
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: libraryFile("b").path)
        movie.userData.isFavorite = false
        cache.apply(.init(item: movie, kind: .favorite, libraryIDs: ["a"]), for: connection)
        await cache.flush()
        let reopened = ContinuingCache(directory: directory)
        for scope in [ContinuingCache.Scope.home, .all] {
            let list = await reopened.load(scope, for: connection)
            XCTAssertEqual(list?.items.first?.userData, movie.userData)
        }
        let catalog = await reopened.loadBrowse(.catalog, for: connection)
        let banner = await reopened.loadBrowse(.home, for: connection)
        let favorites = await reopened.loadBrowse(.favorites, for: connection)
        let library = await reopened.loadLibrary("a", for: connection)
        XCTAssertEqual(catalog?.items.map(\.id), [movie.id, "s1"])
        XCTAssertEqual(catalog?.items.first?.userData, movie.userData)
        XCTAssertEqual(catalog?.seriesLibraryIDs, ["s1": ["b"]])
        XCTAssertEqual(banner?.items.last?.userData, movie.userData)
        XCTAssertEqual(banner?.recommendations.first?.userData, movie.userData)
        XCTAssertEqual(banner?.recommendations.first?.overview, movie.overview)
        XCTAssertEqual(favorites?.items.map(\.id), ["e"])
        XCTAssertEqual(library?.items.map(\.id), [movie.id, "e"])
        XCTAssertEqual(library?.items.first?.userData, movie.userData)
        let attributes = try FileManager.default.attributesOfItem(atPath: libraryFile("b").path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, marker)
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: libraryFile("a").path)
        reopened.apply(.init(item: movie, kind: .favorite, libraryIDs: ["a"]), for: connection)
        await reopened.flush()
        let repeated = try FileManager.default.attributesOfItem(atPath: libraryFile("a").path)
        XCTAssertEqual(repeated[.modificationDate] as? Date, marker)
        let folder = libraryFile("a").deletingLastPathComponent()
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: url)
            for field in ["private-", "secret-", "api_key", "MediaSources", "MediaStreams", "People", "Volumes"] {
                XCTAssertNil(data.range(of: Data(field.utf8)), field)
            }
        }
    }

    func testDiskChangePreservesProgressAcrossQueueTurnsAndRemovesCompletedResume() async throws {
        let first = ContinuingCache(directory: directory)
        let second = ContinuingCache(directory: directory)
        var movie = try rows()[0]
        try seedForChange(first, item: movie, profile: connection)
        movie.userData.playbackPositionTicks = 45_000_000
        second.apply(.init(item: movie, kind: .progress, libraryIDs: ["a"]), for: connection)
        var stale = try rows()[0]
        stale.userData.isFavorite = false
        first.apply(.init(item: stale, kind: .favorite, libraryIDs: ["a"]), for: connection)
        movie.userData.isFavorite = false
        let progress = await second.load(.all, for: connection)
        let saved = await first.loadLibrary("a", for: connection)
        XCTAssertEqual(progress?.items.first?.userData, movie.userData)
        XCTAssertEqual(saved?.items.first?.userData, movie.userData)
        movie.userData.played = true
        movie.userData.playbackPositionTicks = 0
        second.apply(.init(item: movie, kind: .played, libraryIDs: ["a"]), for: connection)
        for scope in [ContinuingCache.Scope.home, .all] {
            let list = await first.load(scope, for: connection)
            XCTAssertEqual(list?.items, [])
        }
        let catalog = await first.loadBrowse(.catalog, for: connection)
        XCTAssertEqual(catalog?.items.first?.userData, movie.userData)
        XCTAssertEqual(catalog?.items.last?.id, "s1")
    }

    func testDiskChangeOnlyInsertsWithinConfirmedLibraryGrants() async throws {
        let cache = ContinuingCache(directory: directory)
        var profile = connection
        profile.compatibilityMode = true
        let item = try rows()[0]
        cache.save(.init(libraryIDs: home.libraryIDs, homeLibraryID: "b", items: []), scope: .home, for: profile)
        cache.save(.init(libraryIDs: home.libraryIDs, homeLibraryID: nil, items: []), scope: .all, for: profile)
        cache.saveBrowse(empty, scope: .favorites, for: profile)
        cache.saveBrowse(empty, scope: .catalog, for: profile)
        let unconfirmed: [Set<String>] = [[], ["a", "removed"]]
        for grants in unconfirmed {
            cache.apply(.init(item: item, kind: .favorite, libraryIDs: grants), for: profile)
            cache.apply(.init(item: item, kind: .progress, libraryIDs: grants), for: profile)
            let favorites = await cache.loadBrowse(.favorites, for: profile)
            let all = await cache.load(.all, for: profile)
            XCTAssertEqual(favorites?.items, [])
            XCTAssertEqual(all?.items, [])
        }
        cache.apply(.init(item: item, kind: .favorite, libraryIDs: ["a"]), for: profile)
        cache.apply(.init(item: item, kind: .progress, libraryIDs: ["a"]), for: profile)
        let favorites = await cache.loadBrowse(.favorites, for: profile)
        let all = await cache.load(.all, for: profile)
        let rail = await cache.load(.home, for: profile)
        let catalog = await cache.loadBrowse(.catalog, for: profile)
        XCTAssertEqual(favorites?.items.map(\.id), [item.id])
        XCTAssertEqual(all?.items.map(\.id), [item.id])
        XCTAssertEqual(rail?.items, [])
        XCTAssertEqual(catalog?.items, [])
        var unsafe = item
        unsafe.id = "new"
        unsafe.name = "https://secret-host.test/?api_key=secret-key"
        cache.apply(.init(item: unsafe, kind: .favorite, libraryIDs: ["a"]), for: profile)
        cache.apply(.init(item: unsafe, kind: .progress, libraryIDs: ["a"]), for: profile)
        let stillFavorite = await cache.loadBrowse(.favorites, for: profile)
        let stillContinuing = await cache.load(.all, for: profile)
        XCTAssertEqual(stillFavorite?.items.map(\.id), [item.id])
        XCTAssertEqual(stillContinuing?.items.map(\.id), [item.id])
    }

    func testDiskChangeDoesNotSkipConfirmedRelatedRowsInAnotherLibrary() async throws {
        let cache = ContinuingCache(directory: directory)
        let items = try rows()
        try seedForChange(cache, item: items[0], profile: connection)
        var series = items[1], episode = items[3]
        series.userData = MediaUserData(playbackPositionTicks: 0, played: true, isFavorite: false)
        episode.userData = MediaUserData(playbackPositionTicks: 0, played: true, isFavorite: true)
        cache.apply(.init(item: series, kind: .played, related: [episode.id: episode]), for: connection)
        let library = await cache.loadLibrary("a", for: connection)
        let other = await cache.loadLibrary("b", for: connection)
        XCTAssertEqual(library?.items.last?.userData, episode.userData)
        XCTAssertEqual(library?.items.first?.userData, items[0].userData)
        XCTAssertEqual(other?.items.first?.userData.played, true)
    }

    func testDiskChangeIsBoundToExactAccountGrantAndExplicitAlias() async throws {
        let cache = ContinuingCache(directory: directory)
        var movie = try rows()[0]
        var alias = connection, separate = connection
        alias.id = UUID()
        separate.id = UUID()
        separate.userID = "different-account"
        for profile in [connection, alias, separate] { try seedForChange(cache, item: movie, profile: profile) }
        movie.userData.isFavorite = false
        let change = MediaCacheChange(item: movie, kind: .favorite, libraryIDs: ["a"])
        var mismatched = connection
        mismatched.userID = "different-account"
        cache.apply(change, for: mismatched)
        mismatched = connection
        mismatched.libraryIDs = ["b"]
        cache.apply(change, for: mismatched)
        let untouched = await cache.loadLibrary("a", for: connection)
        let untouchedList = await cache.loadBrowse(.favorites, for: connection)
        XCTAssertEqual(untouched?.items.first?.userData.isFavorite, true)
        XCTAssertEqual(untouchedList?.items.count, 2)
        cache.apply(change, for: connection)
        let untilExplicitlyApplied = await cache.loadBrowse(.favorites, for: alias)
        XCTAssertEqual(untilExplicitlyApplied?.items.count, 2)
        cache.apply(change, for: alias)
        let local = await cache.loadBrowse(.favorites, for: connection)
        let updated = await cache.loadBrowse(.favorites, for: alias)
        let neighbor = await cache.loadBrowse(.favorites, for: separate)
        XCTAssertEqual(local?.items.map(\.id), ["e"])
        XCTAssertEqual(updated?.items.map(\.id), ["e"])
        XCTAssertEqual(neighbor?.items.map(\.id), [movie.id, "e"])
    }

    func testDiskChangeCannotReviveRemovedPrunedOrDamagedRecords() async throws {
        let cache = ContinuingCache(directory: directory)
        let reopened = ContinuingCache(directory: directory)
        var movie = try rows()[0]
        try seedForChange(cache, item: movie, profile: connection)
        await cache.flush()
        let bad = Data("damaged".utf8)
        try bad.write(to: libraryFile("a"))
        try bad.write(to: file(.home))
        movie.userData.isFavorite = false
        let change = MediaCacheChange(item: movie, kind: .favorite, libraryIDs: ["a"])
        cache.apply(change, for: connection)
        await cache.flush()
        XCTAssertEqual(try Data(contentsOf: libraryFile("a")), bad)
        XCTAssertEqual(try Data(contentsOf: file(.home)), bad)
        reopened.pruneBrowse(except: ["b"], for: connection)
        cache.apply(change, for: connection)
        await assertMiss(cache, .catalog)
        let b = await reopened.loadLibrary("b", for: connection)
        XCTAssertNil(b)
        movie.userData.isFavorite = true
        let insert = MediaCacheChange(item: movie, kind: .favorite, libraryIDs: ["a"])
        cache.apply(insert, for: connection)
        await assertMiss(reopened, .favorites)
        try seedForChange(reopened, item: movie, profile: connection)
        cache.apply(change, for: connection)
        reopened.remove(connectionID: connection.id)
        cache.apply(insert, for: connection)
        await cache.flush()
        await reopened.flush()
        let folder = libraryFile("a").deletingLastPathComponent()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testLibraryRestartKeepsCompleteSeparateListsAndOnlySafeBrowsingFields() async throws {
        let cache = ContinuingCache(directory: directory)
        var original = try rows()
        original[0].dateCreated = Date(timeIntervalSinceReferenceDate: 123.456789)
        var overlap = original[0]
        overlap.name = "另一片库的同 ID 影片"
        for i in 0..<20 {
            var row = original[1]
            row.id = "season-\(i)"
            original.append(row)
        }
        cache.saveLibrary(.init(libraries: libraries, libraryID: "b", items: [overlap]), for: connection)
        cache.saveLibrary(.init(libraries: libraries, libraryID: "a", items: original), for: connection)
        await cache.flush()
        let url = libraryFile("a")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let data = try Data(contentsOf: url)
        for field in ["private-", "secret-", "api_key", "MediaSources", "MediaStreams", "People", "Volumes", "Overview"] {
            XCTAssertNil(data.range(of: Data(field.utf8)), field)
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path)
        let reopened = ContinuingCache(directory: directory)
        let a = await reopened.loadLibrary("a", for: connection)
        let b = await reopened.loadLibrary("b", for: connection)
        XCTAssertEqual(a?.libraryID, "a")
        XCTAssertEqual(a?.libraries, libraries)
        XCTAssertEqual(a?.libraryIDs, ["b", "a"])
        XCTAssertEqual(a?.items.map(\.id), original.map(\.id))
        XCTAssertEqual(b?.items.first?.name, overlap.name)
        let movie = try XCTUnwrap(a?.items.first)
        XCTAssertEqual(movie.name, original[0].name)
        XCTAssertEqual(movie.userData, original[0].userData)
        XCTAssertEqual(movie.genres, original[0].genres)
        XCTAssertEqual(movie.dateCreated, original[0].dateCreated)
        XCTAssertEqual(movie.imageTags["Primary"], original[0].imageTags["Primary"])
        XCTAssertTrue(movie.requiresExplicitPlaybackVersion)
        XCTAssertTrue(movie.mediaSources.isEmpty && movie.mediaStreams.isEmpty && movie.people.isEmpty)
        let aggregate = await reopened.loadBrowse(.catalog, for: connection)
        XCTAssertNil(aggregate, "A single library cannot satisfy a cross-library query")
    }

    func testLibraryRejectsWrongAccountGrantFileAndDamagedPayload() async throws {
        let cache = ContinuingCache(directory: directory)
        for id in ["a", "b"] {
            cache.saveLibrary(.init(libraries: libraries, libraryID: id, items: try rows()), for: connection)
        }
        await cache.flush()
        let pin = try JSONDecoder().decode(CertificatePin.self, from: Data(#"{"origin":"https://private-host.test:443","certificateDER":"AA==","approvedAt":0}"#.utf8))
        let changes: [(inout ServerConnection) -> Void] = [
            { $0.userID = "changed" }, { $0.libraryIDs.reverse() }, { $0.libraryIDs = ["a"] },
            { $0.compatibilityMode = true }, { $0.certificatePin = pin }
        ]
        for change in changes {
            var altered = connection
            change(&altered)
            let result = await cache.loadLibrary("a", for: altered)
            XCTAssertNil(result)
        }
        var payload = try Data(contentsOf: libraryFile("a"))
        try payload.write(to: libraryFile("b"))
        let swapped = await cache.loadLibrary("b", for: connection)
        XCTAssertNil(swapped)
        payload[1] ^= 1
        try payload.write(to: libraryFile("a"))
        let damaged = await cache.loadLibrary("a", for: connection)
        XCTAssertNil(damaged)
        let suspect = "../private-file"
        XCTAssertFalse(ContinuingCache.libraryFilename(suspect, connection.id).contains("/"))
        cache.saveLibrary(.init(libraries: libraries, libraryID: suspect, items: []), for: connection)
        await cache.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryFile(suspect).path))
    }

    func testLibraryEmptyResultsAndInvalidReplacementNeverRevivePriorRows() async throws {
        let cache = ContinuingCache(directory: directory)
        let items = try rows()
        let baseline = ContinuingCache.LibraryEntry(libraries: libraries, libraryID: "a", items: items)
        cache.saveLibrary(baseline, for: connection)
        cache.saveLibrary(.init(libraries: libraries, libraryID: "a", items: []), for: connection)
        await cache.flush()
        let empty = await ContinuingCache(directory: directory).loadLibrary("a", for: connection)
        XCTAssertEqual(empty?.items, [])
        let invalid: [ContinuingCache.LibraryEntry] = [
            .init(libraries: [libraries[0]], libraryID: "a", items: items),
            .init(libraries: libraries, libraryID: "a", items: items + items),
            .init(libraries: [.init(id: "a", name: "https://private.test")], libraryID: "a", items: items)
        ]
        for entry in invalid {
            cache.saveLibrary(baseline, for: connection)
            cache.saveLibrary(entry, for: connection)
            let result = await cache.loadLibrary("a", for: connection)
            XCTAssertNil(result)
        }
    }

    func testLibraryPruningAndRemovalRetireUnopenedFilesForOnlyThisConnection() async throws {
        let cache = ContinuingCache(directory: directory)
        var neighbor = connection
        neighbor.id = UUID()
        let entry = ContinuingCache.LibraryEntry(libraries: libraries, libraryID: "a", items: try rows())
        cache.saveLibrary(entry, for: neighbor)
        await cache.flush()
        let unrelated = directory.appendingPathComponent("ContinuingCache")
            .appendingPathComponent(connection.id.uuidString.lowercased() + "-library-" + String(repeating: "z", count: 64) + ".cache")
        try Data("leave intact".utf8).write(to: unrelated)
        for changed in [["a"], ["a", "b"], []] {
            for id in ["a", "b"] {
                cache.saveLibrary(.init(libraries: libraries, libraryID: id, items: entry.items), for: connection)
            }
            cache.pruneBrowse(except: home.libraryIDs, for: connection)
            await cache.flush()
            for id in ["a", "b"] { XCTAssertTrue(FileManager.default.fileExists(atPath: libraryFile(id).path)) }
            let reopened = ContinuingCache(directory: directory)
            reopened.pruneBrowse(except: changed, for: connection)
            reopened.pruneBrowse(except: home.libraryIDs, for: connection)
            await reopened.flush()
            for id in ["a", "b"] { XCTAssertFalse(FileManager.default.fileExists(atPath: libraryFile(id).path)) }
        }
        cache.saveBrowse(home, scope: .home, for: connection)
        cache.saveLibrary(entry, for: connection)
        cache.removeLibraries(connectionID: connection.id)
        let retired = await cache.loadLibrary("a", for: connection)
        let retained = await cache.loadBrowse(.home, for: connection)
        XCTAssertNil(retired)
        XCTAssertNotNil(retained)
        cache.saveLibrary(entry, for: connection)
        cache.remove(connectionID: connection.id)
        let removed = await cache.loadLibrary("a", for: connection)
        let other = await cache.loadLibrary("a", for: neighbor)
        XCTAssertNil(removed)
        XCTAssertNotNil(other)
        await cache.flush()
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("leave intact".utf8))
    }

    func testLibraryBudgetBoundsWholeFilesAndKeepsLatestWriteAcrossInstances() async throws {
        let ids = (0..<65).map { "library-\($0)" }
        let all = ids.map { MediaLibrary(id: $0, name: $0) }
        var profile = connection
        profile.libraryIDs = ids
        let cache = ContinuingCache(directory: directory)
        for id in ids.dropLast() {
            cache.saveLibrary(.init(libraries: all, libraryID: id, items: []), for: profile)
        }
        await cache.flush()
        let reopened = ContinuingCache(directory: directory)
        reopened.saveLibrary(.init(libraries: all, libraryID: ids[64], items: []), for: profile)
        await reopened.flush()
        let files = ids.map(libraryFile).filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(files.count, 64)
        XCTAssertTrue(files.contains(libraryFile(ids[64])))
        // Sparse files exercise the byte cap without encoding a large library.
        for url in files.prefix(2) {
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 64 * 1024 * 1024)
            try handle.close()
        }
        cache.saveLibrary(.init(libraries: all, libraryID: ids[64], items: []), for: profile)
        await cache.flush()
        let existing = files.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertLessThan(existing.count, 64)
        let last = await cache.loadLibrary(ids[64], for: profile)
        XCTAssertEqual(last?.items, [])
    }

    func testHomeRestoresOrderedLibrariesAndOnlySafeBannerMetadata() async throws {
        let cache = ContinuingCache(directory: directory)
        let items = try rows()
        cache.saveBrowse(Entry(libraryIDs: home.libraryIDs, items: [items[0]], homeLibraryID: "a", homeLibraries: libraries,
                               recommendations: Array(items.prefix(3)), homeFallback: true), scope: .home, for: connection)
        cache.save(.init(libraryIDs: home.libraryIDs, homeLibraryID: nil, items: []), scope: .home, for: connection)
        await cache.flush()
        let url = file(.home)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let data = try Data(contentsOf: url)
        for privateField in ["private-", "secret-", "api_key", "MediaSources", "MediaStreams", "People", "Volumes"] {
            XCTAssertNil(data.range(of: Data(privateField.utf8)), privateField)
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path)
        let reopened = ContinuingCache(directory: directory)
        let snapshot = await reopened.loadBrowse(.home, for: connection)
        let result = try XCTUnwrap(snapshot)
        XCTAssertEqual(result.homeLibraries, libraries)
        XCTAssertEqual(result.homeLibraryID, "a")
        XCTAssertTrue(result.homeFallback)
        XCTAssertEqual(result.items.map(\.id), ["m"])
        XCTAssertNil(result.items.first?.overview)
        XCTAssertEqual(result.recommendations.map(\.overview), ["城市中的旅行", nil, nil])
        let movie = try XCTUnwrap(result.recommendations.first)
        XCTAssertEqual(movie.artworkSources(for: .logo), items[0].artworkSources(for: .logo))
        XCTAssertEqual(movie.landscapeArtworkSources, items[0].landscapeArtworkSources)
        XCTAssertEqual(movie.userData, items[0].userData)
        XCTAssertTrue(movie.requiresExplicitPlaybackVersion)
        XCTAssertTrue(movie.mediaSources.isEmpty && movie.mediaStreams.isEmpty && movie.people.isEmpty)
        let continuing = await reopened.load(.home, for: connection)
        XCTAssertEqual(continuing?.items, [])
    }

    func testCatalogPreservesSubsecondOrderMissingDatesAndSeriesOrigins() async throws {
        let cache = ContinuingCache(directory: directory)
        var items = try rows()
        items[0].dateCreated = Date(timeIntervalSinceReferenceDate: 45678.1234567)
        items[1].dateCreated = Date(timeIntervalSinceReferenceDate: 45678.1234568)
        items[0].premiereDate = Date(timeIntervalSinceReferenceDate: 1234.1234567)
        let entry = Entry(libraryIDs: home.libraryIDs, items: items, seriesLibraryIDs: ["s1": ["a", "b"], "s2": ["b"]])
        cache.saveBrowse(entry, scope: .catalog, for: connection)
        await cache.flush()
        let snapshot = await ContinuingCache(directory: directory).loadBrowse(.catalog, for: connection)
        let result = try XCTUnwrap(snapshot)
        XCTAssertEqual(result.items.map(\.id), items.map(\.id))
        XCTAssertEqual(result.items.map(\.dateCreated), items.map(\.dateCreated))
        XCTAssertEqual(ServerBrowseFeed.recent(result.items).map(\.id), ["s1", "m"])
        XCTAssertEqual(ServerBrowseFeed.missingDateCount(result.items), 2)
        XCTAssertEqual(result.seriesLibraryIDs, entry.seriesLibraryIDs)
        XCTAssertTrue(SeriesPosterGrid(items: result.items, libraryIDs: result.seriesLibraryIDs).seasonsByPosterID.isEmpty)
        let movie = try XCTUnwrap(result.items.first)
        XCTAssertEqual(movie.premiereDate, items[0].premiereDate)
        XCTAssertEqual(movie.productionYear, 2020)
        XCTAssertEqual(movie.communityRating, 8.4)
        XCTAssertEqual(movie.officialRating, "PG")
        XCTAssertEqual(movie.sortName, "film/title")
        XCTAssertEqual(movie.genres, ["剧情", "动作"])
        XCTAssertTrue(result.items.allSatisfy { $0.overview == nil })
    }

    func testFavoritesRequireConfirmedMembershipAndPreserveEmptyResults() async throws {
        let cache = ContinuingCache(directory: directory)
        let items = try rows()
        let favorites = Entry(libraryIDs: empty.libraryIDs, items: [items[0], items[3]])
        cache.saveBrowse(favorites, scope: .favorites, for: connection)
        let result = await cache.loadBrowse(.favorites, for: connection)
        XCTAssertEqual(result?.items.map(\.id), ["m", "e"])
        XCTAssertEqual(result?.items.last?.seriesID, "s1")
        XCTAssertEqual(result?.items.last?.indexNumber, 2)
        for invalid in [items[1], items[2]] {
            cache.saveBrowse(favorites, scope: .favorites, for: connection)
            cache.saveBrowse(Entry(libraryIDs: empty.libraryIDs, items: [invalid]), scope: .favorites, for: connection)
            await assertMiss(cache, .favorites)
        }
        cache.saveBrowse(favorites, scope: .favorites, for: connection)
        cache.saveBrowse(empty, scope: .favorites, for: connection)
        await cache.flush()
        let cleared = await ContinuingCache(directory: directory).loadBrowse(.favorites, for: connection)
        XCTAssertEqual(cleared?.items, [])
    }

    func testUnvisitedScopesArePrunedOnNarrowingAndReordering() async throws {
        for changed in [["b"], ["a", "b"], []] {
            let cache = ContinuingCache(directory: directory)
            for scope in Scope.allCases { cache.saveBrowse(scope == .home ? home : empty, scope: scope, for: connection) }
            cache.pruneBrowse(except: home.libraryIDs, for: connection)
            await cache.flush()
            for scope in Scope.allCases { XCTAssertTrue(FileManager.default.fileExists(atPath: file(scope).path)) }
            let reopened = ContinuingCache(directory: directory)
            reopened.pruneBrowse(except: changed, for: connection)
            reopened.pruneBrowse(except: home.libraryIDs, for: connection)
            for scope in Scope.allCases {
                await assertMiss(reopened, scope)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file(scope).path))
            }
        }
    }

    func testIdentityScopeAndCorruptionAreIsolated() async throws {
        let cache = ContinuingCache(directory: directory)
        cache.saveBrowse(empty, scope: .catalog, for: connection)
        cache.saveBrowse(empty, scope: .favorites, for: connection)
        var changed = connection
        changed.userID = "someone-else"
        await assertMiss(cache, .catalog, for: changed)
        changed = connection
        changed.libraryIDs.reverse()
        await assertMiss(cache, .catalog, for: changed)
        let bytes = try Data(contentsOf: file(.catalog))
        try bytes.write(to: file(.favorites))
        await assertMiss(cache, .favorites)
        for index in [0, 1, 33, bytes.count - 1] {
            var corrupt = bytes
            corrupt[index] ^= 1
            try corrupt.write(to: file(.catalog))
            await assertMiss(cache, .catalog)
        }
        let handle = try FileHandle(forWritingTo: file(.catalog))
        try handle.truncate(atOffset: 64 * 1024 * 1024 + 1)
        try handle.close()
        await assertMiss(cache, .catalog)
    }

    func testInvalidOriginsAndHomeSelectionsDiscardStaleRecords() async throws {
        let cache = ContinuingCache(directory: directory)
        let items = try rows()
        for origins in [["s1": Set(["removed"])], ["missing": Set(["b"])], ["s1": Set<String>()]] {
            cache.saveBrowse(empty, scope: .catalog, for: connection)
            cache.saveBrowse(Entry(libraryIDs: empty.libraryIDs, items: items, seriesLibraryIDs: origins), scope: .catalog, for: connection)
            await assertMiss(cache, .catalog)
        }
        var reordered = home
        reordered.homeLibraries.reverse()
        var outside = home
        outside.homeLibraryID = "removed"
        let many = (0..<13).map { i -> MediaItem in
            var row = items[0]
            row.id = "movie-\(i)"
            return row
        }
        var oversizedBanner = home
        oversizedBanner.recommendations = Array(many.prefix(11))
        let oversizedRail = Entry(libraryIDs: home.libraryIDs, items: many, homeLibraryID: "a", homeLibraries: libraries)
        for invalid in [reordered, outside, oversizedBanner, oversizedRail] {
            cache.saveBrowse(home, scope: .home, for: connection)
            cache.saveBrowse(invalid, scope: .home, for: connection)
            await assertMiss(cache, .home)
        }
    }

    func testRemovalIsFIFOAndScopedToConnection() async throws {
        let cache = ContinuingCache(directory: directory)
        var other = connection
        other.id = UUID()
        cache.saveBrowse(empty, scope: .catalog, for: other)
        for scope in Scope.allCases { cache.saveBrowse(scope == .home ? home : empty, scope: scope, for: connection) }
        cache.removeBrowse(.catalog, connectionID: connection.id)
        await assertMiss(cache, .catalog)
        let retained = await cache.loadBrowse(.favorites, for: connection)
        XCTAssertNotNil(retained)
        cache.saveBrowse(empty, scope: .catalog, for: connection)
        cache.remove(connectionID: connection.id)
        await cache.flush()
        let reopened = ContinuingCache(directory: directory)
        for scope in Scope.allCases { await assertMiss(reopened, scope) }
        let neighbor = await reopened.loadBrowse(.catalog, for: other)
        XCTAssertNotNil(neighbor)
    }
}
