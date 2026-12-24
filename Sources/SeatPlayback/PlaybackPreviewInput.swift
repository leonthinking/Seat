import CMPV
import Darwin
import Foundation

/// libmpv reads on its demux thread. The only network input is a bounded range
/// on the existing original-file relay. Neither the URL nor a filename reaches
/// the decoder. The caller keeps this object alive until mpv_terminate_destroy.
final class PlaybackPreviewInput {
    static let blockBytes = 256 * 1024
    static let frameBudget = 8 * 1024 * 1024

    private let url: URL
    private let file: Int32
    private var length: Int64 = -1
    private var offset: Int64 = 0
    // A demuxer can inspect the tail and then seek straight back to the same
    // GOP. Keep up to one frame budget of blocks on this stream only.
    private var blocks: [(start: Int64, data: Data)] = []
    // Cancellation can arrive on any thread, including while read is waiting.
    private let lock = NSLock()
    private var remaining = 0
    // A short read can make mpv report an apparent seek completion using the
    // last good picture. Never reuse this stream after an actual read error.
    private var failed = false
    private var exhausted = false
    var exhaustedBudget: Bool { lock.withLock { exhausted } }
    private var cancelled = false
    private var currentTask: URLSessionDataTask?

    init(url: URL) throws {
        try SubtitleAudioExtractor.validate(url)
        self.url = url
        if url.isFileURL {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            var info = stat()
            guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
                if fd >= 0 { close(fd) }
                throw LocalPlaybackError.invalidURL
            }
            file = fd
            length = info.st_size
        } else {
            file = -1
        }
    }

    deinit {
        if file >= 0 { close(file) }
    }

    var stream: seat_mpv_preview_stream {
        seat_mpv_preview_stream(context: Unmanaged.passUnretained(self).toOpaque(), read: { context, bytes, count in
            guard let context, let bytes else { return -1 }
            return Unmanaged<PlaybackPreviewInput>.fromOpaque(context).takeUnretainedValue().read(bytes, count: count)
        }, seek: { context, position in
            guard let context else { return -1 }
            return Unmanaged<PlaybackPreviewInput>.fromOpaque(context).takeUnretainedValue().seek(position)
        }, size: { context in
            guard let context else { return -1 }
            return Unmanaged<PlaybackPreviewInput>.fromOpaque(context).takeUnretainedValue().size()
        }, cancel: { context in
            guard let context else { return }
            Unmanaged<PlaybackPreviewInput>.fromOpaque(context).takeUnretainedValue().cancel()
        })
    }

    func beginFrame() {
        lock.withLock { remaining = Self.frameBudget }
    }

    func checkRead() throws {
        if lock.withLock({ failed }) { throw LocalPlaybackError.noVideoFrame }
    }

    private func failRead() -> Int64 {
        lock.withLock { failed = true }
        return -1
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            return currentTask
        }
        task?.cancel()
    }

    // read, seek and size run serially on the mpv stream reader.
    private func size() -> Int64 {
        if length < 0, !fetchBlock() { return failRead() }
        return length
    }

    private func seek(_ position: Int64) -> Int64 {
        guard position >= 0, length < 0 ? position == 0 : position <= length else { return -1 }
        offset = position
        return position
    }

    private func read(_ bytes: UnsafeMutablePointer<CChar>, count: UInt64) -> Int64 {
        guard !lock.withLock({ cancelled || failed }) else { return -1 }
        if offset == length || count == 0 { return 0 }
        let maximum = Int(min(count, UInt64(Self.blockBytes)))
        if file >= 0 {
            let n = pread(file, bytes, maximum, offset)
            guard n > 0 else { return failRead() }
            offset += Int64(n)
            return Int64(n)
        }
        if let i = blocks.lastIndex(where: { offset >= $0.start && offset - $0.start < $0.data.count }) {
            if i != blocks.count - 1 { blocks.append(blocks.remove(at: i)) }
        } else if !fetchBlock() {
            return failRead()
        }
        guard let block = blocks.last else { return failRead() }
        let start = Int(offset - block.start)
        let n = min(maximum, block.data.count - start)
        block.data.copyBytes(to: UnsafeMutableRawBufferPointer(start: bytes, count: n), from: start ..< start + n)
        offset += Int64(n)
        return Int64(n)
    }

    private func fetchBlock() -> Bool {
        let count = lock.withLock {
            guard !cancelled, !failed else { return 0 }
            if remaining == 0 { exhausted = true; return 0 }
            let requested = length < 0 ? Self.blockBytes : min(Self.blockBytes, Int(length - offset))
            return min(remaining, requested)
        }
        guard count > 0 else { return false }
        let request = PlaybackPreviewRange(start: offset, count: count)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForResource = 2
        let session = URLSession(configuration: configuration, delegate: request, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var query = URLRequest(url: url)
        // Only the validated, loopback-only media relay receives this header.
        // It can release cancelled preview reads and reserve space for playback.
        query.setValue("1", forHTTPHeaderField: "X-Seat-Preview")
        query.setValue("bytes=\(offset)-\(offset + Int64(count - 1))", forHTTPHeaderField: "Range")
        query.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: query)
        guard lock.withLock({
            guard !cancelled, !failed, remaining >= count else { return false }
            remaining -= count
            currentTask = task
            return true
        }) else { return false }
        defer { lock.withLock { currentTask = nil } }
        task.resume()
        guard let (data, total) = request.wait(), length < 0 || length == total else {
            return false
        }
        length = total
        if blocks.count >= Self.frameBudget / Self.blockBytes { blocks.removeFirst() }
        blocks.append((offset, data))
        return true
    }
}

/// One serial URLSession delegate per requested block. Reject an ignored Range
/// at the response headers, before URLSession can accumulate the movie body.
private final class PlaybackPreviewRange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let start: Int64
    private let count: Int
    private let finished = DispatchSemaphore(value: 0)
    private var expected = 0
    private var total: Int64 = 0
    private var data = Data()
    private var success = false

    init(start: Int64, count: Int) {
        self.start = start
        self.count = count
    }

    func wait() -> (Data, Int64)? {
        guard finished.wait(timeout: .now() + 2.5) == .success, success else { return nil }
        return (data, total)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, response.statusCode == 206,
              let header = response.value(forHTTPHeaderField: "Content-Range"),
              let parts = header.wholeMatch(of: #/bytes ([0-9]+)-([0-9]+)/([0-9]+)/#),
              Int64(parts.1) == start, let end = Int64(parts.2), let size = Int64(parts.3),
              start <= end, end < size, end - start < count,
              response.expectedContentLength == -1 || response.expectedContentLength == end - start + 1,
              (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
        else { completionHandler(.cancel); return }
        total = size
        expected = Int(end - start + 1)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard chunk.count <= expected - data.count else { expected = 0; dataTask.cancel(); return }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        success = error == nil && expected > 0 && data.count == expected
        finished.signal()
    }
}
