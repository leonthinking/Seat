import AVFoundation
import Darwin
import Foundation
import SeatCore
import SeatPlayback

extension Notification.Name {
    static let seatErrorLogDidChange = Notification.Name("seatErrorLogDidChange")
}

/// Only the installed application may use the real profile. Tests and the
/// offline showcase can exercise the entire log UI with process-local data.
actor SeatErrorLog {
    static let shared: SeatErrorLog = {
        #if !SEAT_OFFLINE_DEMO
        if Bundle.main.bundleIdentifier == "com.theater.mac",
           Bundle.main.bundleURL.pathExtension == "app",
           Bundle.main.executableURL?.lastPathComponent == "Seat",
           NSClassFromString("XCTestCase") == nil,
           ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            return SeatErrorLog(directory: ApplicationStorage.defaultDirectory())
        }
        #endif
        return SeatErrorLog(directory: nil)
    }()

    enum Event: String, Codable, Sendable, CaseIterable {
        case playbackStart, playbackInterrupted, progressStart, progressWrite, progressStop
        case trackSelection, seek, subtitle, episode, playbackPreparation, refresh, detail, storage, login

        var title: String {
            switch self {
            case .playbackStart: return "开始播放"
            case .playbackInterrupted: return "播放中断"
            case .progressStart: return "开始同步进度"
            case .progressWrite: return "同步观看进度"
            case .progressStop: return "结束同步进度"
            case .trackSelection: return "切换音轨或字幕"
            case .seek: return "跳转播放位置"
            case .subtitle: return "加载字幕"
            case .episode: return "切换剧集"
            case .playbackPreparation: return "准备播放"
            case .refresh: return "刷新片库"
            case .detail: return "加载详情"
            case .storage: return "本机存储"
            case .login: return "登录服务器"
            }
        }
    }

    enum Engine: String, Codable, Sendable { case mpv, avPlayer }

    static let maximumEntries = 100
    static let maximumBytes = 64 * 1024
    static let retentionSeconds: Int64 = 7 * 24 * 60 * 60
    nonisolated let directory: URL?
    private let now: @Sendable () -> Date
    private var memory: [Entry] = []

    init(directory: URL?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    func record(_ event: Event, error: (any Error)? = nil, engine: Engine? = nil) async {
        guard !Task.isCancelled, let cause = Cause.classify(error) else { return }
        let time = Int64(now().timeIntervalSince1970)
        let entry = Entry(time: time, version: SeatVersion.current.split(separator: ".").compactMap { UInt64($0) },
                          event: event, engine: engine, cause: cause)
        // A failure in the log must neither interrupt playback nor recursively
        // generate more log records.
        do { _ = try access(.insert(entry), at: time) }
        catch { return }
        await Self.notify()
    }

    struct Row: Equatable, Sendable {
        let context: String
        let issue: String

        var line: String { "\(context)  \(issue)" }
    }

    func lines() throws -> [String] { try rows().map(\.line) }

    func rows() throws -> [Row] {
        let entries = try access(.read, at: Int64(now().timeIntervalSince1970))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return entries.compactMap { entry in
            guard let summary = entry.cause.summary else { return nil }
            let time = formatter.string(from: Date(timeIntervalSince1970: Double(entry.time)))
            let version = entry.version.map(String.init).joined(separator: ".")
            let player = entry.engine.map { $0 == .mpv ? " · mpv" : " · AVPlayer" } ?? ""
            return Row(context: "\(time)  Seat \(version)", issue: "\(entry.event.title)\(player)  \(summary)")
        }
    }

    func clear() async throws {
        _ = try access(.clear, at: Int64(now().timeIntervalSince1970))
        await Self.notify()
    }

    @MainActor private static func notify() {
        NotificationCenter.default.post(name: .seatErrorLogDidChange, object: nil)
    }

    // Keep the serialized vocabulary closed. Even a manually edited log never
    // contributes arbitrary prose, URLs, NSError domains or userInfo to exports.
    private struct Entry: Codable {
        let time: Int64
        let version: [UInt64]
        let event: Event
        let engine: Engine?
        let cause: Cause
    }

    private enum Cause: Codable {
        case unknown, address, response, network, certificate, unsupported, authentication, access, progress
        case player, timeout, track, subtitle, relay, storage
        case http(Int), mpv(Int32), url(Int), av(Int)

        private static let urlReasons: [Int: String] = [
            URLError.timedOut.rawValue: "网络请求超时",
            URLError.cannotFindHost.rawValue: "找不到服务器",
            URLError.cannotConnectToHost.rawValue: "无法连接服务器",
            URLError.networkConnectionLost.rawValue: "网络连接中断",
            URLError.notConnectedToInternet.rawValue: "网络不可用",
            URLError.secureConnectionFailed.rawValue: "安全连接失败",
            URLError.serverCertificateUntrusted.rawValue: "服务器证书不受信任"
        ]
        private static let avReasons: [Int: String] = [
            AVError.unknown.rawValue: "系统播放器出错",
            AVError.fileFormatNotRecognized.rawValue: "无法识别媒体格式",
            AVError.fileFailedToParse.rawValue: "无法解析媒体文件",
            AVError.decoderNotFound.rawValue: "未找到解码器",
            AVError.decoderTemporarilyUnavailable.rawValue: "解码器暂不可用"
        ]

        static func classify(_ error: (any Error)?) -> Cause? {
            guard let error else { return .unknown }
            switch error {
            case is CancellationError: return nil
            case let server as MediaServerError:
                switch server {
                case .httpStatus(let code) where (400...599).contains(code): return .http(code)
                case .invalidAddress, .insecureAddress, .wrongServerKind, .plexServerMismatch: return .address
                case .httpStatus, .invalidResponse, .webPage: return .response
                case .network: return .network
                case .certificate: return .certificate
                case .invalidPlexToken: return .authentication
                case .invalidScope, .externalStream: return .access
                case .reportingUncertain, .invalidReportingState: return .progress
                case .subtitleTooLarge: return .subtitle
                case .unsupportedMedia, .unsupportedCompatibilityMedia, .unsupportedLocalMedia,
                     .directPlayUnavailable: return .unsupported
                }
            case let local as LocalPlaybackError:
                switch local {
                case .closed, .superseded: return nil
                case .decodingFailed(let code) where (-20 ... -1).contains(code): return .mpv(code)
                case .timeout: return .timeout
                case .invalidTrack, .subtitleTrackConflict, .trackOperationInProgress: return .track
                case .invalidSubtitle, .subtitleTooLarge: return .subtitle
                default: return .player
                }
            case let url as URLError:
                if url.code == .cancelled || url.code == .userCancelledAuthentication { return nil }
                return urlReasons[url.code.rawValue] == nil ? .network : .url(url.code.rawValue)
            case let av as AVError:
                if av.code == .operationCancelled { return nil }
                return avReasons[av.code.rawValue] == nil ? .player : .av(av.code.rawValue)
            case let relay as PlaybackRelayError: return relay == .stopped ? nil : .relay
            case is CertificateTrustError: return .certificate
            case is PlexAccountError: return .authentication
            case let archive as SubtitleArchiveError:
                switch archive {
                case .invalidReference: return .subtitle
                case .unavailable: return .storage
                }
            case is ApplicationPersistenceError, is CredentialStoreError: return .storage
            case is LibraryCatalogError, is DecodingError: return .response
            case let cocoa as CocoaError where cocoa.code == .userCancelled: return nil
            default: return .unknown
            }
        }

        var summary: String? {
            switch self {
            case .unknown: return "UNKNOWN · 未知错误"
            case .address: return "ADDRESS · 服务器地址或类型不匹配"
            case .response: return "RESPONSE · 服务器响应异常"
            case .network: return "NETWORK · 网络连接失败"
            case .certificate: return "TLS · 证书验证失败"
            case .unsupported: return "FORMAT · 当前模式无法播放此媒体"
            case .authentication: return "AUTH · 登录授权失败"
            case .access: return "ACCESS · 无法访问此资源"
            case .progress: return "PROGRESS · 无法确认进度同步状态"
            case .player: return "PLAYER · 播放引擎出错"
            case .timeout: return "TIMEOUT · 播放操作超时"
            case .track: return "TRACK · 音轨或字幕轨不可用"
            case .subtitle: return "SUBTITLE · 字幕文件不可用"
            case .relay: return "RELAY · 本机播放连接失败"
            case .storage: return "STORAGE · 本机数据读写失败"
            case .http(let code):
                switch code {
                case 401: return "HTTP 401 · 登录失效或凭据无效"
                case 403: return "HTTP 403 · 访问被拒绝"
                case 404: return "HTTP 404 · 未找到资源"
                case 400...599: return "HTTP \(code) · 服务器请求失败"
                default: return nil
                }
            case .mpv(let code): return (-20 ... -1).contains(code) ? "MPV \(code) · 本地解码失败" : nil
            case .url(let code): return Self.urlReasons[code].map { "URL \(code) · \($0)" }
            case .av(let code): return Self.avReasons[code].map { "AV \(code) · \($0)" }
            }
        }
    }

    private enum Operation { case read, insert(Entry), clear }

    private func access(_ operation: Operation, at time: Int64) throws -> [Entry] {
        func updated(_ existing: [Entry]) -> [Entry] {
            if case .clear = operation { return [] }
            var rows = existing.filter {
                $0.time >= time - Self.retentionSeconds && $0.time <= time + 60 &&
                $0.version.count == 3 && $0.cause.summary != nil
            }
            if case .insert(let entry) = operation { rows.insert(entry, at: 0) }
            return Array(rows.prefix(Self.maximumEntries))
        }
        guard let directory else {
            memory = updated(memory)
            return memory
        }
        return try Disk(directory: directory).access(operation, update: updated)
    }

    private struct Disk {
        let directory: URL
        private static let file = "events-v1.json"
        // Separate instances in one process can share a directory during a
        // profile reload. Hold this only over synchronous, bounded file I/O.
        private static let lock = NSLock()
        private enum Failure: Error { case unsafe, unavailable, malformed }

        func access(_ operation: Operation, update: ([Entry]) -> [Entry]) throws -> [Entry] {
            try Self.lock.withLock {
                let inserting: Bool
                if case .insert = operation { inserting = true } else { inserting = false }
                guard let folder = try openFolder(create: inserting) else { return [] }
                defer { Darwin.close(folder) }
                guard flock(folder, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
                let original = try openFile(in: folder)
                defer { if let original { Darwin.close(original) } }
                if case .clear = operation {
                    if original != nil, unlinkat(folder, Self.file, 0) != 0 { throw Failure.unavailable }
                    return []
                }
                let rows: [Entry]
                do { rows = try original.map(read) ?? [] }
                catch Failure.malformed where inserting { rows = [] }
                let result = update(rows)
                if inserting || result.count != rows.count {
                    try write(result, in: folder)
                }
                return result
            }
        }

        private func openFolder(create: Bool) throws -> Int32? {
            guard directory.isFileURL, [nil, "", "localhost"].contains(directory.host),
                  directory.query == nil, directory.fragment == nil, directory.user == nil, directory.password == nil,
                  directory.path.hasPrefix("/"), !directory.path.utf8.contains(0),
                  !directory.pathComponents.contains(".."), directory.pathComponents.count > 2 else { throw Failure.unsafe }
            // These two system aliases are common in temporary URLs. Avoid
            // resolving any links controlled by the profile or its ancestors.
            let parent = directory.deletingLastPathComponent().path
            let path = ["/var", "/tmp"].contains(where: { parent == $0 || parent.hasPrefix($0 + "/") })
                ? "/private" + parent : parent
            let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
            let base = Darwin.open(path, flags)
            guard base >= 0 else {
                if !create, errno == ENOENT { return nil }
                throw Failure.unavailable
            }
            defer { Darwin.close(base) }
            func child(_ name: String, in parent: Int32) throws -> Int32? {
                if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw Failure.unavailable }
                let child = openat(parent, name, flags)
                if child < 0, !create, errno == ENOENT { return nil }
                guard child >= 0 else { throw Failure.unsafe }
                return child
            }
            guard let root = try child(directory.lastPathComponent, in: base) else { return nil }
            defer { Darwin.close(root) }
            var info = stat()
            guard fstat(root, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw Failure.unsafe }
            try rejectACL(root)
            guard let folder = try child("ErrorLogs", in: root) else { return nil }
            do {
                guard fstat(folder, &info) == 0, info.st_uid == geteuid(),
                      info.st_mode & 0o777 == 0o700 else { throw Failure.unsafe }
                try rejectACL(folder)
                return folder
            } catch {
                Darwin.close(folder)
                throw error
            }
        }

        private func rejectACL(_ descriptor: Int32) throws {
            guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
                if errno == ENOENT { return }
                throw Failure.unavailable
            }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            guard acl_valid(acl) == 0, acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1,
                  errno == EINVAL else { throw Failure.unsafe }
        }

        private func openFile(in folder: Int32) throws -> Int32? {
            var named = stat()
            guard fstatat(folder, Self.file, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw Failure.unavailable
            }
            guard named.st_mode & S_IFMT == S_IFREG else { throw Failure.unsafe }
            let fd = openat(folder, Self.file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw Failure.unsafe }
            do {
                let info = try checkedFile(fd)
                guard info.st_ino == named.st_ino, info.st_dev == named.st_dev else { throw Failure.unsafe }
                return fd
            } catch {
                Darwin.close(fd)
                throw error
            }
        }

        private func checkedFile(_ fd: Int32) throws -> stat {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_mode & 0o777 == 0o600 else { throw Failure.unsafe }
            try rejectACL(fd)
            return info
        }

        private func read(_ fd: Int32) throws -> [Entry] {
            let size = try checkedFile(fd).st_size
            guard size > 0, size <= SeatErrorLog.maximumBytes else { throw Failure.malformed }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            guard let bytes = try handle.read(upToCount: Int(size)), bytes.count == size,
                  let entries = try? JSONDecoder().decode([Entry].self, from: bytes) else { throw Failure.malformed }
            return entries
        }

        private func write(_ entries: [Entry], in folder: Int32) throws {
            let bytes = try JSONEncoder().encode(entries)
            guard bytes.count <= SeatErrorLog.maximumBytes else { throw Failure.malformed }
            let temporary = ".events-\(UUID().uuidString).tmp"
            let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { throw Failure.unavailable }
            defer {
                Darwin.close(fd)
                _ = unlinkat(folder, temporary, 0)
            }
            guard fchmod(fd, 0o600) == 0 else { throw Failure.unavailable }
            let info = try checkedFile(fd)
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            var named = stat()
            guard fstatat(folder, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_ino == named.st_ino, info.st_dev == named.st_dev, named.st_nlink == 1,
                  renameat(folder, temporary, folder, Self.file) == 0 else { throw Failure.unavailable }
        }
    }
}
