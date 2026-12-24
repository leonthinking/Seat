import Darwin
import Foundation
@testable import SeatCore
import XCTest
@testable import SeatApp

final class ContinuingCacheTests: XCTestCase {
    private let connection = ServerConnection(kind: .emby, name: "PrivateName", baseURL: URL(string: "https://private.test/emby")!,
                                              serverID: "private-server", userID: "private-user", username: "private-login",
                                              libraryIDs: ["a", "b", "removed"])
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var folder: URL { directory.appendingPathComponent("ContinuingCache", isDirectory: true) }
    private var empty: ContinuingCache.Entry { .init(libraryIDs: ["b", "a"], homeLibraryID: nil, items: []) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func onlyFile() throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        return try XCTUnwrap(files.first)
    }

    private func assertMiss(_ cache: ContinuingCache, _ scope: ContinuingCache.Scope, _ server: ServerConnection,
                            file: StaticString = #filePath, line: UInt = #line) async {
        let result = await cache.load(scope, for: server)
        XCTAssertNil(result, file: file, line: line)
    }

    private func rows() throws -> [MediaItem] {
        try JSONDecoder().decode([MediaItem].self, from: Data(#"""
        [
          {"Id":"z","Type":"Episode","Name":"归来","SeriesId":"show","SeriesName":"故事","SeasonId":"s2","ParentId":"s2",
           "ParentIndexNumber":2,"IndexNumber":4,"IndexNumberEnd":5,"RunTimeTicks":700000000,
           "UserData":{"PlaybackPositionTicks":300000000,"Played":false},
           "ImageTags":{"Primary":"poster","Thumb":"preview","Other":"secret-other"},"PrimaryImageAspectRatio":1.6,
           "BackdropImageTags":["","scene"],"ParentBackdropItemId":"show","ParentBackdropImageTags":["scene2"],
           "ParentThumbItemId":"s2","ParentThumbImageTag":"season","SeriesThumbImageTag":"wide",
           "Overview":"secret-overview","People":[{"Name":"secret-person"}],
           "MediaStreams":[{"DeliveryUrl":"https://secret-delivery.test/sub"}],
           "MediaSources":[{"Id":"secret-source","Path":"/Volumes/secret-file",
                            "DirectStreamUrl":"https://secret-stream.test/?api_key=secret-token","TranscodingUrl":"secret-transcode"}]},
          {"Id":"a","Type":"Movie","Name":"电影","ProductionYear":2024,"UserData":{"IsFavorite":true},
           "ImageTags":{"Thumb":"https://secret-image.test/api_key=secret-token"}},
          {"Id":"m","Type":"Series","Name":"剧集"}
        ]
        """#.utf8))
    }

    func testReopenPreservesOrderProgressArtworkAndMissingFlagsWithoutPrivateFields() async throws {
        let cache = ContinuingCache(directory: directory)
        let items = try rows()
        cache.save(.init(libraryIDs: ["b", "a"], homeLibraryID: nil, items: items), scope: .all, for: connection)
        await cache.flush()
        let file = try onlyFile()
        for (url, permissions) in [(folder, 0o700), (file, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, permissions)
        }
        let bytes = try Data(contentsOf: file)
        for value in ["private-", "PrivateName", "private.test", "secret-", "api_key", "MediaSources", "MediaStreams", "Overview"] {
            XCTAssertNil(bytes.range(of: Data(value.utf8)), value)
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        let result = await ContinuingCache(directory: directory).load(.all, for: connection)
        let loaded = try XCTUnwrap(result)
        XCTAssertEqual(loaded.libraryIDs, ["b", "a"])
        XCTAssertNil(loaded.homeLibraryID)
        XCTAssertEqual(loaded.items.map(\.id), ["z", "a", "m"])
        XCTAssertEqual(loaded.items.map(\.userData), items.map(\.userData))
        let episode = try XCTUnwrap(loaded.items.first)
        XCTAssertEqual(episode.landscapeArtworkSources, items[0].landscapeArtworkSources)
        XCTAssertEqual(episode.seriesName, "故事")
        XCTAssertEqual(episode.seasonID, "s2")
        XCTAssertEqual(episode.parentID, "s2")
        XCTAssertEqual(episode.indexNumberEnd, 5)
        XCTAssertEqual(episode.runTimeTicks, 700000000)
        XCTAssertTrue(episode.mediaStreams.isEmpty && episode.mediaSources.isEmpty && episode.people.isEmpty)
        XCTAssertNil(episode.overview)
        XCTAssertEqual(loaded.items.first { $0.id == "a" }?.productionYear, 2024)
    }

    func testProgressCannotUpdateCachedEpisodeWhoseIDWasReassigned() async throws {
        let cache = ContinuingCache(directory: directory)
        let episode = try rows()[0]
        cache.save(.init(libraryIDs: ["a"], homeLibraryID: nil, items: [episode]), scope: .all, for: connection)
        var changed = episode
        changed.indexNumber = 3
        changed.userData = MediaUserData(playbackPositionTicks: 0, played: true)
        cache.apply(.init(item: changed, kind: .progress, libraryIDs: ["a"]), for: connection)
        let preserved = await cache.load(.all, for: connection)
        XCTAssertEqual(preserved?.items.first?.userData, episode.userData)
        XCTAssertEqual(preserved?.items.first?.indexNumber, 4)

        changed.indexNumber = nil
        changed.userData = MediaUserData(playbackPositionTicks: 420_000_000, played: false)
        cache.apply(.init(item: changed, kind: .progress, libraryIDs: ["a"]), for: connection)
        let patched = await cache.load(.all, for: connection)
        XCTAssertEqual(patched?.items.first?.userData.resumePositionTicks, 420_000_000)
        XCTAssertEqual(patched?.items.first?.indexNumber, 4)
    }

    func testPlexRewatchAndArtworkSurviveCacheUpdatesWithoutStoringPaths() async throws {
        let plex = ServerConnection(kind: .plex, name: "Fixture", baseURL: URL(string: "https://plex.test")!,
                                    serverID: "plex:fixture", userID: "viewer", username: "viewer", libraryIDs: ["1"])
        var episode = try JSONDecoder().decode(PlexMetadata.self, from: Data(#"""
            {"ratingKey":321,"type":"episode","title":"Rewatch","viewCount":2,"viewOffset":32000,
             "grandparentRatingKey":100,"thumb":"/library/metadata/321/thumb/4","art":"/library/metadata/321/art",
             "grandparentArt":"/library/metadata/100/art/5"}
            """#.utf8)).mediaItem()
        XCTAssertEqual(episode.userData.resumePositionTicks, 320_000_000)
        XCTAssertEqual(episode.landscapeArtworkSources.count, 3)
        let cache = ContinuingCache(directory: directory)
        cache.save(.init(libraryIDs: ["1"], homeLibraryID: nil, items: [episode]), scope: .home, for: plex)
        cache.save(.init(libraryIDs: ["1"], homeLibraryID: nil, items: []), scope: .all, for: plex)
        cache.saveBrowse(.init(libraryIDs: ["1"], items: [episode]), scope: .catalog, for: plex)
        cache.saveLibrary(.init(libraries: [.init(id: "1", name: "TV")], libraryID: "1", items: [episode]), for: plex)
        cache.saveBrowse(.init(libraryIDs: ["1"], items: []), scope: .favorites, for: plex)
        let reopened = ContinuingCache(directory: directory)
        let home = await reopened.load(.home, for: plex)
        XCTAssertEqual(home?.items.first?.userData, episode.userData)
        let favorites = await reopened.loadBrowse(.favorites, for: plex)
        XCTAssertNil(favorites)
        episode.userData.playbackPositionTicks = 470_000_000
        reopened.apply(.init(item: episode, kind: .progress, libraryIDs: ["1"]), for: plex)
        let updated = await cache.load(.home, for: plex)
        let all = await cache.load(.all, for: plex)
        let catalog = await cache.loadBrowse(.catalog, for: plex)
        let library = await cache.loadLibrary("1", for: plex)
        for row in [updated?.items.first, all?.items.first, catalog?.items.first, library?.items.first] {
            XCTAssertEqual(row?.userData, episode.userData)
            XCTAssertEqual(row?.userData.resumePositionTicks, 470_000_000)
            XCTAssertEqual(row?.landscapeArtworkSources, episode.landscapeArtworkSources)
            XCTAssertEqual(row?.artworkSources(for: .poster), episode.artworkSources(for: .poster))
        }
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: file)
            XCTAssertNil(data.range(of: Data("metadata".utf8)), "No resource paths in cached rows")
        }
        episode.userData.playbackPositionTicks = 0
        cache.apply(.init(item: episode, kind: .progress, libraryIDs: ["1"]), for: plex)
        let finished = await reopened.load(.all, for: plex)
        XCTAssertEqual(finished?.items, [])

        // A known completed MediaBrowser item with a stale positive offset stays completed.
        episode.userData.playbackPositionTicks = 320_000_000
        cache.save(.init(libraryIDs: ["a"], homeLibraryID: nil, items: [episode]), scope: .all, for: connection)
        let emby = await reopened.load(.all, for: connection)
        XCTAssertEqual(emby?.items.first?.userData.resumePositionTicks, 0)
        XCTAssertTrue(emby?.items.first?.landscapeArtworkSources.isEmpty == true)
    }

    func testLargeListKeepsEveryRowInOrderIncludingMultilineTitles() async throws {
        let cache = ContinuingCache(directory: directory)
        let template = try rows()[0]
        let items = (0...512).map { index -> MediaItem in
            var item = template
            item.id = "episode-\(index)"
            item.name = "片名\n第 \(index) 集"
            return item
        }
        cache.save(.init(libraryIDs: ["a"], homeLibraryID: nil, items: items), scope: .all, for: connection)
        let result = await cache.load(.all, for: connection)
        XCTAssertEqual(result?.items.map(\.id), items.map(\.id))
        XCTAssertEqual(result?.items.map(\.name), items.map(\.name))
    }

    func testKnownVersionChoiceStillPreventsAutoplayWhenDetailsOmitSources() async throws {
        let items = try JSONDecoder().decode([MediaItem].self, from: Data(#"""
        [
          {"Id":"multiple","MediaSources":[{"Id":"secret-first"},{"Id":"secret-second"}]},
          {"Id":"unusable","MediaSources":[{"Id":"secret-third","RequiresOpening":true}]},
          {"Id":"single","MediaSources":[{"Id":"secret-single"}]},
          {"Id":"missing"}
        ]
        """#.utf8))
        let cache = ContinuingCache(directory: directory)
        cache.save(.init(libraryIDs: ["a"], homeLibraryID: nil, items: items), scope: .all, for: connection)
        let result = await cache.load(.all, for: connection)
        let loaded = try XCTUnwrap(result).items
        XCTAssertEqual(loaded.map(\.id), items.map(\.id))
        XCTAssertTrue(loaded.allSatisfy { $0.mediaSources.isEmpty })
        XCTAssertEqual(loaded.map(\.requiresExplicitPlaybackVersion), [true, true, false, false])
        let bytes = try Data(contentsOf: onlyFile())
        XCTAssertNil(bytes.range(of: Data("secret-".utf8)))
        XCTAssertNil(bytes.range(of: Data("MediaSources".utf8)))
    }

    func testQueuedChangesPreserveConfirmedEmptyAndRemoveOnlyRequestedFiles() async throws {
        let cache = ContinuingCache(directory: directory)
        let full = ContinuingCache.Entry(libraryIDs: ["a"], homeLibraryID: nil, items: try rows())
        var other = connection
        other.id = UUID()
        cache.save(full, scope: .all, for: connection)
        cache.save(full, scope: .home, for: connection)
        cache.save(full, scope: .all, for: other)
        cache.remove(.all, connectionID: connection.id)
        cache.save(empty, scope: .all, for: connection)
        let complete = await cache.load(.all, for: connection)
        XCTAssertEqual(complete?.items, [])
        XCTAssertEqual(complete?.libraryIDs, empty.libraryIDs)
        let home = await cache.load(.home, for: connection)
        XCTAssertEqual(home?.items.map(\.id), full.items.map(\.id))
        let neighbor = folder.appendingPathComponent("artwork")
        try Data([1]).write(to: neighbor)
        cache.remove(.home, connectionID: connection.id)
        await cache.flush()
        let reopened = ContinuingCache(directory: directory)
        await assertMiss(reopened, .home, connection)
        let stillEmpty = await reopened.load(.all, for: connection)
        XCTAssertEqual(stillEmpty?.items, [])
        reopened.save(full, scope: .home, for: connection)
        reopened.remove(connectionID: connection.id)
        await assertMiss(reopened, .home, connection)
        await assertMiss(reopened, .all, connection)
        let untouched = await reopened.load(.all, for: other)
        XCTAssertEqual(untouched?.items.map(\.id), full.items.map(\.id))
        XCTAssertEqual(try Data(contentsOf: neighbor), Data([1]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testIdentityIncludesAccountAddressCertificateModeAndSelectionOrder() async throws {
        let cache = ContinuingCache(directory: directory)
        cache.save(empty, scope: .all, for: connection)
        let pin = try JSONDecoder().decode(CertificatePin.self, from: Data(#"{"origin":"https://private.test:443","certificateDER":"AA==","approvedAt":0}"#.utf8))
        let mutations: [(inout ServerConnection) -> Void] = [
            { $0.userID = "another" }, { $0.username = "another" }, { $0.serverID = "another" },
            { $0.kind = .jellyfin }, { $0.baseURL = URL(string: "https://private.test/other")! },
            { $0.certificatePin = pin }, { $0.compatibilityMode = true },
            { $0.libraryIDs.reverse() }, { $0.libraryIDs.removeLast() }
        ]
        for mutate in mutations {
            var changed = connection
            mutate(&changed)
            await assertMiss(cache, .all, changed)
        }
        let original = await cache.load(.all, for: connection)
        XCTAssertNotNil(original)
    }

    func testInvalidScopesAndDuplicateRowsCannotReplaceACompleteSnapshotWithStaleContent() async throws {
        let cache = ContinuingCache(directory: directory)
        let duplicate = try rows()[0]
        let invalid: [ContinuingCache.Entry] = [
            .init(libraryIDs: [], homeLibraryID: nil, items: []),
            .init(libraryIDs: ["a", "a"], homeLibraryID: nil, items: []),
            .init(libraryIDs: ["a", "outside"], homeLibraryID: nil, items: []),
            .init(libraryIDs: ["a"], homeLibraryID: "a", items: []),
            .init(libraryIDs: ["a"], homeLibraryID: nil, items: [duplicate, duplicate])
        ]
        for entry in invalid {
            cache.save(empty, scope: .all, for: connection)
            cache.save(entry, scope: .all, for: connection)
            await assertMiss(cache, .all, connection)
        }
        var compatible = connection
        compatible.compatibilityMode = true
        let scoped = ContinuingCache.Entry(libraryIDs: ["a"], homeLibraryID: "a", items: [])
        cache.save(scoped, scope: .home, for: connection)
        await assertMiss(cache, .home, connection)
        cache.save(scoped, scope: .home, for: compatible)
        cache.save(empty, scope: .all, for: compatible)
        let compatibleHome = await cache.load(.home, for: compatible)
        XCTAssertEqual(compatibleHome?.homeLibraryID, "a")
        let compatibleList = await cache.load(.all, for: compatible)
        XCTAssertNotNil(compatibleList)
        cache.save(empty, scope: .home, for: compatible)
        await assertMiss(cache, .home, compatible)
        cache.save(.init(libraryIDs: ["a"], homeLibraryID: "b", items: []), scope: .home, for: compatible)
        await assertMiss(cache, .home, compatible)
    }

    func testCorruptOversizedCrossScopeAndPublicFilesAreMisses() async throws {
        let cache = ContinuingCache(directory: directory)
        cache.save(empty, scope: .all, for: connection)
        await cache.flush()
        let file = try onlyFile()
        let original = try Data(contentsOf: file)
        cache.save(empty, scope: .home, for: connection)
        await cache.flush()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let home = try XCTUnwrap(files.first { $0.lastPathComponent != file.lastPathComponent })
        try original.write(to: home)
        await assertMiss(cache, .home, connection)
        for index in [0, original.count - 1] {
            var corrupt = original
            corrupt[index] ^= 1
            try corrupt.write(to: file)
            await assertMiss(cache, .all, connection)
        }
        try original.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        await assertMiss(cache, .all, connection)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        let restored = await cache.load(.all, for: connection)
        XCTAssertNotNil(restored)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 64 * 1024 * 1024 + 1)
        try handle.close()
        await assertMiss(cache, .all, connection)
    }

    func testNeverReadsThroughLinksOrWritesOutsideCache() async throws {
        let cache = ContinuingCache(directory: directory)
        cache.save(empty, scope: .all, for: connection)
        await cache.flush()
        let file = try onlyFile()
        let target = directory.appendingPathComponent("neighbor")
        let manager = FileManager.default
        try manager.moveItem(at: file, to: target)
        let bytes = try Data(contentsOf: target)
        try manager.createSymbolicLink(at: file, withDestinationURL: target)
        await assertMiss(cache, .all, connection)
        cache.save(.init(libraryIDs: ["a"], homeLibraryID: nil, items: []), scope: .all, for: connection)
        cache.remove(connectionID: connection.id)
        await cache.flush()
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        let sibling = directory.appendingPathComponent("sibling", isDirectory: true)
        try manager.moveItem(at: folder, to: sibling)
        try manager.createSymbolicLink(at: folder, withDestinationURL: sibling)
        cache.save(empty, scope: .all, for: connection)
        await cache.flush()
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: sibling.path), [])
    }
}
