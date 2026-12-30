import Combine
import CryptoKit
import Foundation
import TinyASR
import zlib

/// The model code (e.g. zh-Hant) and its file (zh.tzf) are different.
struct TinySpeechAsset: Sendable, Equatable {
    let file: String
    let compressedBytes: Int
    let bytes: Int
    let digest: String

    var url: URL {
        URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/models/\(file).gz")!
    }

    func matches(_ data: Data) -> Bool {
        data.count == bytes && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest
    }

    /// Bound the output before decoding and authenticate the actual file the runtime will load.
    func unpack(_ url: URL) throws -> Data {
        guard try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int == compressedBytes,
              let input = gzopen(url.path, "rb") else { throw LocalSubtitleSpeech.Failure.installation }
        defer { gzclose(input) }
        var data = Data(count: bytes + 1)
        let count = data.withUnsafeMutableBytes { gzread(input, $0.baseAddress, UInt32($0.count)) }
        var code: Int32 = 0
        gzerror(input, &code)
        guard code == Z_OK, count == bytes, gzeof(input) != 0 else { throw LocalSubtitleSpeech.Failure.installation }
        data.removeLast()
        guard matches(data) else { throw LocalSubtitleSpeech.Failure.installation }
        return data
    }

    static let vad: Self = .init(file: "silero_vad.onnx", compressedBytes: 1936861, bytes: 2204103,
                  digest: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")

    static func pack(for language: CaptionLanguage) -> Self {
        switch language {
        case .english, .russian, .ukrainian:
            .init(file: "en-ru-uk.tzf", compressedBytes: 33400935, bytes: 38257705,
                  digest: "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69")
        case .simplified, .traditional:
            .init(file: "zh.tzf", compressedBytes: 37248441, bytes: 49852403,
                  digest: "77e634e6b16298862169df056b9f279dc9d4fd13f982eccc4f690c86a35e1bdd")
        case .japanese:
            .init(file: "ja.tzf", compressedBytes: 38764152, bytes: 43302166,
                  digest: "a26b9d0a81371d26fd8bb53feff6488051496d9843da86a74f5838dc560b6da8")
        case .korean:
            .init(file: "ko.tzf", compressedBytes: 37771646, bytes: 42241406,
                  digest: "e35c44fd5da9f41daed7a7a2f18ef5cf3c00946a828de698258a28dce367dc4b")
        case .french, .german:
            .init(file: "fr-de.tzf", compressedBytes: 32274593, bytes: 37013290,
                  digest: "18d414e8063fc51930fde88790432d1072043f8a23962c494371471d3cdbb4dc")
        case .spanish, .italian, .portuguese:
            .init(file: "en-es-it-pt.tzf", compressedBytes: 32201841, bytes: 36923569,
                  digest: "93d31b5893148bc52012611ad0075fd84d1b51eee5b32bac8fca39fa1c8afdf3")
        case .arabic:
            .init(file: "ar.tzf", compressedBytes: 31288207, bytes: 47732701,
                  digest: "9d7104277ee5cb5e6e2b66ad135ea1eea841ea43b1eb4108227e1ad47bcfaf41")
        case .cantonese:
            .init(file: "yue.tzf", compressedBytes: 39728127, bytes: 44359429,
                  digest: "a1976fee77ded43003a17bfd6c77645b264c79b3d09543e2bb07d26fa648132c")
        case .thai:
            .init(file: "th-lo.tzf", compressedBytes: 36804890, bytes: 41183271,
                  digest: "2d80ed75a6ac3e7e7bf7a584f8ec3c879e82f100e5d0a5559147623e1764a42e")
        case .vietnamese:
            .init(file: "vi.tzf", compressedBytes: 36794081, bytes: 41179177,
                  digest: "6c4f2ad58ad6444bae8c636c98d0ed6ef8305f266bac5769d948dcb366ade31f")
        case .indonesian:
            .init(file: "id-ms.tzf", compressedBytes: 31307751, bytes: 37020915,
                  digest: "6cf71c6dff66da4e56b82cba4aa1b2042674cd3da3ba599e84e9fdf9b3533b3b")
        case .hindi:
            .init(file: "hi-mr-ur.tzf", compressedBytes: 31845599, bytes: 42916681,
                  digest: "8b936c34c4aa1857425c016e5e304db87419129d3509835fd539ade5ddd4a133")
        case .dutch:
            .init(file: "nl-sv-no-da-is-af.tzf", compressedBytes: 38278216, bytes: 42774575,
                  digest: "e1e95c3cee91f2c3f812ef772588260b91312858924b791976af831baa1604be")
        case .polish:
            .init(file: "pl-cs-sk.tzf", compressedBytes: 31813790, bytes: 39697123,
                  digest: "85fe86f3c4dd21c290d8e564def1b3c0b45c92590a39f17baf3205d16189ca84")
        case .turkish:
            .init(file: "tr-az.tzf", compressedBytes: 31313514, bytes: 37020527,
                  digest: "7026d94521e77c9a85daa14a24a5b255cb27fce9455de2bb4d1c92a3ff2cd3e6")
        }
    }
}

/// The same pack can serve several languages and both the player and Settings.
/// A download belongs to the app, even if the initiating popover is dismissed.
@MainActor
final class TinySpeechDownloads: ObservableObject {
    static let shared = TinySpeechDownloads()
    let installed = PassthroughSubject<TinySpeechAsset, Never>()
    @Published private(set) var jobs = [String: Task<Void, Never>]()
    @Published private(set) var failures = Set<String>()
    private let store: TinySubtitleSpeech

    init(store: TinySubtitleSpeech = .shared) { self.store = store }

    func start(_ language: CaptionLanguage) {
        let pack = TinySpeechAsset.pack(for: language)
        guard jobs[pack.file] == nil else { return }
        failures.remove(pack.file)
        jobs[pack.file] = Task { [store] in
            defer { jobs[pack.file] = nil }
            do {
                try await store.install(language)
                installed.send(pack)
            } catch is CancellationError {
                return
            } catch {
                failures.insert(pack.file)
            }
        }
    }
}

private final class SpeechDownloadLimit: NSObject, URLSessionDownloadDelegate {
    let limit: Int64
    init(_ limit: Int) { self.limit = Int64(limit) }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
    }
}

/// One model shared by short, independent file recognizers. No audio or text is cached.
actor TinySubtitleSpeech {
    typealias Failure = LocalSubtitleSpeech.Failure
    typealias Cue = LocalSubtitleSpeech.Cue
    typealias Fetch = @Sendable (TinySpeechAsset) async throws -> (URL, URLResponse)

    static let shared = TinySubtitleSpeech(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Seat/TinyASR", isDirectory: true))

    private let directory: URL
    private let fetch: Fetch
    private var installing = Set<String>()
    private var loaded: (pack: TinySpeechAsset, model: TinyASR.Model)?
    private var expiry: Task<Void, Never>?

    init(directory: URL, fetch: @escaping Fetch = { asset in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 300
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        return try await session.download(from: asset.url, delegate: SpeechDownloadLimit(asset.compressedBytes))
    }) {
        self.directory = directory
        self.fetch = fetch
    }

    private func installed(_ asset: TinySpeechAsset) -> Bool {
        let url = directory.appendingPathComponent(asset.file)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink == false, info.fileSize == asset.bytes,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return asset.matches(data)
    }

    func availability(_ language: CaptionLanguage) -> LocalSubtitleSpeech.Availability {
        let pack = TinySpeechAsset.pack(for: language)
        if loaded?.pack == pack { return .installed }
        if installing.contains(pack.file) { return .downloading }
        return installed(pack) && installed(.vad) ? .installed : .downloadable
    }

    /// Called only by the download button. Publish each shared asset atomically.
    func install(_ language: CaptionLanguage) async throws {
        try Task.checkCancellation()
        let pack = TinySpeechAsset.pack(for: language)
        guard installing.insert(pack.file).inserted else { throw Failure.downloading }
        defer { installing.remove(pack.file) }
        do {
            for asset in [TinySpeechAsset.vad, pack] where !installed(asset) {
                try Task.checkCancellation()
                let (temporary, response) = try await fetch(asset)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Task.checkCancellation()
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.installation }
                let data = try asset.unpack(temporary)
                try Task.checkCancellation()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try data.write(to: directory.appendingPathComponent(asset.file), options: .atomic)
            }
        } catch {
            try Task.checkCancellation()
            throw Failure.installation
        }
    }

    private func model(for language: CaptionLanguage) throws -> TinyASR.Model {
        let pack = TinySpeechAsset.pack(for: language)
        if loaded?.pack != pack {
            loaded = nil
            guard installed(pack), installed(.vad) else { throw Failure.needsModel }
            let model = try TinyASR.Model(asrURL: directory.appendingPathComponent(pack.file),
                                          vadURL: directory.appendingPathComponent(TinySpeechAsset.vad.file),
                                          threads: 4)
            loaded = (pack, model)
        }
        guard let model = loaded?.model else { throw Failure.recognition }
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            await self?.unload()
        }
        return model
    }

    private func unload() {
        if !Task.isCancelled { loaded = nil }
    }

    func transcribe(_ pcm: Data, language: CaptionLanguage, window: SubtitleSpeechWindow) async throws -> [Cue] {
        try Task.checkCancellation()
        guard !pcm.isEmpty else { return [] }
        guard pcm.count.isMultiple(of: 2), pcm.count <= 30 * 32_000 else { throw Failure.audio }
        return try await LocalSubtitleSpeech.recognizeNonSilent(pcm) { samples in
            try self.recognize(samples, language: language, window: window)
        }
    }

    private func recognize(_ pcm: Data, language: CaptionLanguage, window: SubtitleSpeechWindow) throws -> [Cue] {
        do {
            try Task.checkCancellation()
            let file = try model(for: language).makeFileRecognizer(language: language.rawValue)
            let samples = pcm.withUnsafeBytes { buffer in
                stride(from: 0, to: buffer.count, by: 2).map {
                    Float(buffer.loadUnaligned(fromByteOffset: $0, as: Int16.self)) / 32768
                }
            }
            try Task.checkCancellation()
            var words = try file.push(samples)
            try Task.checkCancellation()
            words.append(contentsOf: try file.finish())
            try Task.checkCancellation()
            return Self.segment(words, duration: Double(pcm.count) / 32_000, window: window)
        } catch {
            try Task.checkCancellation()
            throw error as? Failure ?? Failure.recognition
        }
    }

    static func segment(_ words: [TinyASR.Word], duration: Double, window: SubtitleSpeechWindow) -> [Cue] {
        // Context informs recognition, but must not become duplicate text in adjacent windows.
        LocalSubtitleSpeech.segment(words.compactMap {
            let midpoint = window.readStart + ($0.start + $0.end) / 2
            guard (window.initial || midpoint >= window.start), midpoint < window.end else { return nil }
            let text = $0.text.hasSuffix("。.") ? String($0.text.dropLast()) : $0.text
            return Cue(start: $0.start, end: $0.end, text: ($0.join == true ? "" : " ") + text)
        }, duration: duration)
    }
}
