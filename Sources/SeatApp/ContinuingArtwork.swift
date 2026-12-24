import CryptoKit
import Darwin
import Foundation
import ImageIO
import SeatCore
import UniformTypeIdentifiers

extension ContinuingCache {
    // Independent budgets per server. A long scroll through Movies must not
    // evict the home banner, title or any of the existing Continue previews.
    enum ArtworkKind: String, Sendable {
        case continuing = "thumb", poster, hero, logo

        var role: MediaArtworkRole {
            switch self {
            case .continuing, .hero: .landscape
            case .poster: .poster
            case .logo: .logo
            }
        }

        var limit: Int {
            switch self {
            case .continuing: ContinuingCache.thumbnailLimit
            case .poster: 144
            case .hero: 10
            case .logo: 16
            }
        }

        var maximumDimension: Int { self == .hero ? 1600 : 600 }
        var maximumBytes: Int {
            switch self {
            case .continuing, .poster: 256 * 1024
            case .hero: 1024 * 1024
            case .logo: 512 * 1024
            }
        }
    }

    // Serialize writers from overlapping cache instances without delaying
    // page snapshots. Quotas follow what's actually on disk at write time.
    struct ArtworkStore: Sendable {
        private static let io = DispatchQueue(label: "Seat.ContinuingCache.artwork", qos: .utility)
        var queue: DispatchQueue { Self.io }
    }

    // Unlike the in-process key, this identity survives launch, but a new
    // artwork tag or account is a miss. Preserve the original .thumb format.
    struct ArtworkKey: Sendable, Equatable {
        let connectionID: UUID
        let kind: ArtworkKind
        fileprivate let name: String
        fileprivate let digest: Data

        init?(connection: ServerConnection, sources: [MediaArtworkSource], width: Int, kind: ArtworkKind = .continuing) {
            guard !sources.isEmpty, width > 0, width <= kind.maximumDimension, sources.allSatisfy(\.isValid),
                  let identity = ContinuingCache.fingerprint(connection),
                  let components = try? JSONEncoder().encode(sources.map(\.cacheComponents)) else { return nil }
            connectionID = connection.id
            self.kind = kind
            let namespace = kind == .continuing ? "landscape" : kind.rawValue
            digest = Data(SHA256.hash(data: identity + Data("\(namespace)-v1-\(width)".utf8) + components))
            let hash = digest.map { String(format: "%02x", $0) }.joined()
            name = "\(connectionID.uuidString.lowercased())-\(hash).\(kind.rawValue)"
        }
    }

    static let thumbnailLimit = 32

    func loadArtwork(_ key: ArtworkKey) async -> (index: Int, data: Data)? {
        await withCheckedContinuation { continuation in
            artworkStore.queue.async { continuation.resume(returning: self.readArtworkOnQueue(key)) }
        }
    }

    private func readArtworkOnQueue(_ key: ArtworkKey) -> (index: Int, data: Data)? {
        guard let record = read(key.name, maximumBytes: key.kind.maximumBytes),
              record.count > SHA256.Digest.byteCount + 1 else { return nil }
        let payload = record.dropFirst(SHA256.Digest.byteCount)
        guard record.prefix(SHA256.Digest.byteCount) == Data(SHA256.hash(data: key.digest + payload)),
              let index = payload.first else { return nil }
        return (Int(index), Data(payload.dropFirst()))
    }

    // Encode the already decoded rendition. Don't keep server bytes, metadata,
    // request headers or source URLs. The index identifies the actual fallback.
    func saveArtwork(_ image: CGImage, sourceIndex: Int, key: ArtworkKey, onlyIfMissing: Bool = false) {
        guard let index = UInt8(exactly: sourceIndex), max(image.width, image.height) <= key.kind.maximumDimension else { return }
        artworkStore.queue.async {
            if onlyIfMissing, self.readArtworkOnQueue(key)?.index == sourceIndex { return }
            let data = NSMutableData()
            let type: UTType = key.kind == .logo ? .png : .jpeg
            guard let encoder = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return }
            let options = [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary
            CGImageDestinationAddImage(encoder, image, type == .png ? nil : options)
            guard CGImageDestinationFinalize(encoder), data.length + 1 + SHA256.Digest.byteCount <= key.kind.maximumBytes else { return }
            let payload = Data([index]) + (data as Data)
            let checksum = Data(SHA256.hash(data: key.digest + payload))
            guard self.write(checksum + payload, to: key.name) else { return }
            self.trimArtworkOnQueue(key)
        }
    }

    private func trimArtworkOnQueue(_ key: ArtworkKey) {
        guard let fd = openDirectory(create: false) else { return }
        defer { Darwin.close(fd) }
        let names = artworkFiles(key.connectionID, kind: key.kind)
        guard names.count > key.kind.limit else { return }
        // Only a full bucket needs file timestamps. Never evict the new write.
        let files = names.compactMap { name -> (name: String, date: Double)? in
            var info = stat()
            guard name != key.name, fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            return (name, Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }
        for file in files.sorted(by: { $0.date < $1.date }).prefix(names.count - key.kind.limit) {
            delete(file.name)
        }
    }

    func removeArtwork(_ key: ArtworkKey) {
        artworkStore.queue.async { self.delete(key.name) }
    }

    func removeAllArtwork(connectionID: UUID) {
        artworkStore.queue.async { self.removeArtworkOnQueue(connectionID: connectionID) }
    }

    private func removeArtworkOnQueue(connectionID: UUID) {
        guard let fd = openDirectory(create: false) else { return }
        defer { Darwin.close(fd) }
        for name in artworkFiles(connectionID) { delete(name) }
    }

    private func artworkFiles(_ connectionID: UUID, kind: ArtworkKind? = nil) -> [String] {
        let prefix = connectionID.uuidString.lowercased() + "-"
        let suffix = kind.map { "." + $0.rawValue }
        let folder = directory.appendingPathComponent("ContinuingCache", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { name in
            guard name.hasPrefix(prefix) else { return false }
            if let suffix { return name.hasSuffix(suffix) }
            return ArtworkKind(rawValue: (name as NSString).pathExtension) != nil
        }
    }
}
