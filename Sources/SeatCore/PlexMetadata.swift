import Foundation

/// PMS wraps server identity, library sections and paginated lists in the same envelope.
/// Metadata rows are never filtered here. Their positions determine subsequent page offsets.
struct PlexContainer: Decodable, Sendable {
    let machineIdentifier: String?
    let friendlyName: String?
    let size: Int?
    let totalSize: Int?
    let offset: Int?
    let librarySectionID: String?
    let libraries: [MediaLibrary]
    let directoryCount: Int?
    let metadata: [PlexMetadata]

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: PlexField.self)
        let fields = try root.nestedContainer(keyedBy: PlexField.self, forKey: .mediaContainer)
        machineIdentifier = try fields.decodeIfPresent(String.self, forKey: .machineIdentifier)
        friendlyName = fields.text(.friendlyName)
        size = try fields.decodeIfPresent(Int.self, forKey: .size)
        totalSize = try fields.decodeIfPresent(Int.self, forKey: .totalSize)
        offset = try fields.decodeIfPresent(Int.self, forKey: .offset)
        librarySectionID = try fields.identifier(.librarySectionID)
        metadata = try fields.decodeIfPresent([PlexMetadata].self, forKey: .metadata) ?? []

        var sections: [MediaLibrary] = []
        if fields.contains(.directory) {
            var directories = try fields.nestedUnkeyedContainer(forKey: .directory)
            directoryCount = directories.count
            var seen: Set<String> = []
            while !directories.isAtEnd {
                let entry = try directories.nestedContainer(keyedBy: PlexField.self)
                guard let type = entry.text(.type), type == "movie" || type == "show" else { continue }
                guard let id = try entry.identifier(.key), seen.insert(id).inserted, let title = entry.text(.title)
                else { throw MediaServerError.invalidResponse }
                sections.append(MediaLibrary(id: id, name: title, collectionType: type == "movie" ? "movies" : "tvshows"))
            }
        } else { directoryCount = nil }
        libraries = sections
    }
}

struct PlexMetadata: Decodable, Sendable {
    let librarySectionID: String?
    private let item: MediaItem?

    private static let types = ["movie": "Movie", "show": "Series", "season": "Season",
                                "episode": "Episode", "video": "Video"]

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: PlexField.self)
        librarySectionID = try fields.identifier(.librarySectionID)
        guard let type = fields.text(.type).flatMap({ Self.types[$0] }),
              let id = try fields.identifier(.ratingKey), let title = fields.text(.title) else {
            item = nil
            return
        }
        var result = MediaItem(id: id, name: title, type: type)
        result.sortName = fields.text(.titleSort)
        result.overview = fields.text(.summary)
        result.officialRating = fields.text(.contentRating)
        result.productionYear = fields.integer(.year)
        result.premiereDate = fields.text(.originallyAvailableAt).flatMap(Self.releaseDate)
        if let added = fields.integer(.addedAt), (1...253_402_300_799).contains(added) {
            result.dateCreated = Date(timeIntervalSince1970: TimeInterval(added))
        }
        result.communityRating = [fields.number(.audienceRating), fields.number(.rating)]
            .compactMap { $0 }.first { (0...10).contains($0) }
        result.genres = fields.tags(.genre).compactMap(\.name)
        for (key, role) in [(PlexField.role, "Actor"), (.director, "Director"), (.writer, "Writer"), (.producer, "Producer")] {
            result.people += fields.tags(key).compactMap { credit in
                credit.name.map { MediaCredit(name: $0, role: credit.role, type: role) }
            }
        }
        result.indexNumber = fields.integer(.index)
        if type == "Episode" {
            result.parentID = try fields.identifier(.parentRatingKey)
            result.seasonID = result.parentID
            result.seriesID = try fields.identifier(.grandparentRatingKey)
            result.seriesName = fields.text(.grandparentTitle)
            result.parentIndexNumber = fields.integer(.parentIndex)
        } else if type == "Season" {
            result.parentID = try fields.identifier(.parentRatingKey)
            result.seriesID = result.parentID
            result.seriesName = fields.text(.parentTitle)
        }
        result.userData = fields.userData(for: type)
        result.runTimeTicks = fields.ticks(.duration)
        if result.isPlayable {
            let versions = try fields.decodeIfPresent([PlexVersion].self, forKey: .media) ?? []
            result.mediaSources = versions.compactMap(\.source)
            if result.mediaSources.count == 1 {
                result.mediaStreams = result.mediaSources[0].mediaStreams ?? []
                result.runTimeTicks = result.runTimeTicks ?? result.mediaSources[0].runTimeTicks
            }
        }

        // Episode thumbnails are stills. Their "art" frequently belongs to the series.
        result.imageTags["Primary"] = fields.artwork(.thumb, owner: id)
        if type == "Episode" { result.imageTags["Thumb"] = result.imageTags["Primary"] }
        if let art = fields.artwork(.art, owner: id) { result.backdropImageTags = [art] }
        if let series = result.seriesID,
           let art = fields.artwork(.art, owner: series) ?? fields.artwork(type == "Episode" ? .grandparentArt : .parentArt, owner: series) {
            result.parentBackdropItemID = series
            result.parentBackdropImageTags = [art]
        }
        item = result
    }

    func mediaItem() throws -> MediaItem {
        guard let item, Set(item.mediaSources.map(\.id)).count == item.mediaSources.count
        else { throw MediaServerError.invalidResponse }
        return item
    }

    private static let releaseFormat = Date.ISO8601FormatStyle().year().month().day()
    private static func releaseDate(_ value: String) -> Date? {
        guard value.utf8.count == 10, let date = try? releaseFormat.parse(value),
              releaseFormat.format(date) == value else { return nil }
        return date
    }
}

/// A Plex Media entry is one version. A multi-part version needs concatenation, so
/// exposing only its first Part as a playable cut would silently truncate the film.
private struct PlexVersion: Decodable {
    let source: MediaSource?

    init(from decoder: Decoder) throws {
        let media = try decoder.container(keyedBy: PlexField.self)
        guard var parts = try? media.nestedUnkeyedContainer(forKey: .part), parts.count == 1,
              let part = try? parts.nestedContainer(keyedBy: PlexField.self),
              let key = try? part.decode(String.self, forKey: .key), !key.isEmpty,
              part.flag(.accessible) != false, part.flag(.exists) != false else {
            source = nil
            return
        }
        let partID = try part.identifier(.id)
        guard let id = try media.identifier(.id) ?? partID else { source = nil; return }
        // The client also validates the full route before requesting it. Check the
        // selected part here while both the numeric id and path are still available.
        if let partID, key.hasPrefix("/library/parts/"), !key.hasPrefix("/library/parts/\(partID)/") {
            throw MediaServerError.invalidResponse
        }
        var version = MediaSource(id: id)
        version.directStreamURL = key
        version.container = part.text(.container) ?? media.text(.container)
        version.runTimeTicks = part.ticks(.duration) ?? media.ticks(.duration)
        version.size = part.integer(.size).map(Int64.init)
        version.supportsDirectPlay = true
        version.supportsTranscoding = false
        if let path = part.text(.file), path.utf8.count <= 4096, !path.contains("://"),
           !path.contains("?"), !path.contains("#"),
           !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            // File is the server's filesystem path. Retain only the display name.
            version.path = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
            version.name = version.path
        }
        var streams = ((try? part.decode([PlexStream].self, forKey: .stream)) ?? []).compactMap(\.stream)
        // Catalog rows usually omit Stream, even when the Media summary contains both codecs.
        for (type, key) in [("Video", PlexField.videoCodec), ("Audio", .audioCodec)] {
            let indices = streams.indices.filter { streams[$0].type == type }
            // A single summary cannot reliably identify one track among many.
            guard indices.count <= 1 else { continue }
            var stream = indices.first.map { streams[$0] } ?? MediaStream()
            stream.type = type
            stream.codec = stream.codec ?? media.text(key)
            if type == "Video" {
                stream.width = stream.width ?? media.integer(.width)
                stream.height = stream.height ?? media.integer(.height)
                stream.profile = stream.profile ?? media.text(.videoProfile)
                stream.aspectRatio = media.number(.aspectRatio).map { String($0) }
            } else {
                stream.channels = stream.channels ?? media.integer(.audioChannels)
            }
            if let index = indices.first { streams[index] = stream }
            else if stream.codec != nil {
                if type == "Video" { streams.insert(stream, at: 0) }
                else { streams.append(stream) }
            }
        }
        version.mediaStreams = streams
        source = version
    }
}

private struct PlexStream: Decodable {
    let stream: MediaStream?

    init(from decoder: Decoder) throws {
        guard let fields = try? decoder.container(keyedBy: PlexField.self),
              let kind = fields.integer(.streamType), (1...3).contains(kind) else {
            stream = nil
            return
        }
        var result = MediaStream()
        result.type = ["Video", "Audio", "Subtitle"][kind - 1]
        result.index = fields.integer(.index)
        result.codec = fields.text(.codec)
        result.title = fields.text(.title)
        result.displayTitle = fields.text(.displayTitle)
        result.language = fields.text(.languageCode) ?? fields.text(.language)
        result.width = fields.integer(.width); result.height = fields.integer(.height)
        result.bitDepth = fields.integer(.bitDepth)
        result.profile = fields.text(.profile)
        result.frameRate = fields.number(.frameRate)
        result.colorSpace = fields.text(.colorSpace)
        result.channels = fields.integer(.channels)
        result.channelLayout = fields.text(.audioChannelLayout)
        result.sampleRate = fields.integer(.samplingRate)
        if let kbps = fields.integer(.bitrate), kbps <= Int.max / 1_000 { result.bitRate = kbps * 1_000 }
        result.isDefault = fields.flag(.defaultTrack)
        result.isForced = fields.flag(.forced)
        if kind == 3 {
            let text = ["srt", "subrip", "ass", "ssa", "vtt", "webvtt"].contains(result.codec?.lowercased() ?? "")
            result.isTextSubtitleStream = text
            result.isExternal = fields.contains(.key)
            if result.isExternal == true {
                guard let key = try? fields.decode(String.self, forKey: .key),
                      key.hasPrefix("/library/streams/"), let id = Int(key.dropFirst("/library/streams/".count)),
                      id > 0, key == "/library/streams/\(id)" else {
                    stream = nil
                    return
                }
                result.index = result.index ?? id
                if text { result.deliveryURL = key }
            }
        }
        stream = result
    }
}

private struct PlexTag: Decodable {
    let name: String?
    let role: String?
    init(from decoder: Decoder) throws {
        let fields = try? decoder.container(keyedBy: PlexField.self)
        name = fields?.text(.tag)
        role = fields?.text(.character)
    }
}

private enum PlexField: String, CodingKey {
    case mediaContainer = "MediaContainer", metadata = "Metadata", directory = "Directory"
    case media = "Media", part = "Part", stream = "Stream"
    case genre = "Genre", role = "Role", director = "Director", writer = "Writer", producer = "Producer"
    case character = "role", defaultTrack = "default"
    case machineIdentifier, friendlyName, size, totalSize, offset, librarySectionID
    case id, key, type, title, titleSort, tag, summary, contentRating, rating, audienceRating
    case year, originallyAvailableAt, addedAt, index, parentIndex, parentTitle, grandparentTitle
    case ratingKey, parentRatingKey, grandparentRatingKey, thumb, art, parentArt, grandparentArt
    case viewCount, viewOffset, leafCount, viewedLeafCount, duration, accessible, exists, container, file
    case videoCodec, audioCodec, videoProfile, audioChannels, width, height, aspectRatio, streamType
    case codec, displayTitle, languageCode, language, bitDepth, profile, frameRate, colorSpace
    case channels, audioChannelLayout, samplingRate, bitrate, forced
}

private extension KeyedDecodingContainer where Key == PlexField {
    func text(_ key: Key) -> String? {
        guard contains(key), let value = try? decode(String.self, forKey: key).trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    func integer(_ key: Key) -> Int? {
        guard contains(key) else { return nil }
        if let value = try? decode(Int.self, forKey: key), value >= 0 { return value }
        guard let raw = try? decode(String.self, forKey: key), let value = Int(raw), value >= 0,
              String(value) == raw else { return nil }
        return value
    }

    func identifier(_ key: Key) throws -> String? {
        if !contains(key) || (try? decodeNil(forKey: key)) == true { return nil }
        guard let value = integer(key), value > 0 else { throw MediaServerError.invalidResponse }
        return String(value)
    }

    func number(_ key: Key) -> Double? {
        guard contains(key) else { return nil }
        let value = (try? decode(Double.self, forKey: key)) ?? text(key).flatMap(Double.init)
        return value?.isFinite == true ? value : nil
    }

    func flag(_ key: Key) -> Bool? {
        guard contains(key) else { return nil }
        if let value = try? decode(Bool.self, forKey: key) { return value }
        guard let value = integer(key), value <= 1 else { return nil }
        return value == 1
    }

    func ticks(_ key: Key) -> Int64? {
        guard let ms = integer(key), ms <= Int64.max / 10_000 else { return nil }
        return Int64(ms) * 10_000
    }

    func tags(_ key: Key) -> [PlexTag] { (try? decodeIfPresent([PlexTag].self, forKey: key)) ?? [] }

    func artwork(_ key: Key, owner: String) -> String? {
        guard contains(key), let value = try? decode(String.self, forKey: key), value.utf8.count <= 4096 else { return nil }
        let path = "/library/metadata/\(owner)/" + (key == .thumb ? "thumb" : "art")
        if value == path { return value }
        guard value.hasPrefix(path + "/"), value.utf8.count > path.utf8.count + 1,
              value.utf8.dropFirst(path.utf8.count + 1).allSatisfy({ (48...57).contains($0) }) else { return nil }
        return value
    }

    func userData(for type: String) -> MediaUserData {
        // PMS omits zeroes for unwatched videos. A malformed value must never
        // masquerade as a confirmed zero when Seat reads back a state change.
        let offset = contains(.viewOffset) ? ticks(.viewOffset) : 0
        let played: Bool?
        if (type == "Series" || type == "Season") && contains(.leafCount) {
            let viewed = contains(.viewedLeafCount) ? integer(.viewedLeafCount) : 0
            if let count = integer(.leafCount), let viewed, viewed <= count {
                played = count > 0 && viewed == count
            } else { played = nil }
        } else {
            played = contains(.viewCount) ? integer(.viewCount).map { $0 > 0 } : false
        }
        var state = MediaUserData(playbackPositionTicks: offset ?? 0, played: played ?? false,
                                  playedKnown: played != nil, isFavoriteKnown: false, playbackPositionKnown: offset != nil)
        state.permitsRewatchProgress = true
        return state
    }
}
