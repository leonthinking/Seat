import Foundation

final class MediaServerResponseProtocol: URLProtocol {
    private struct Reply {
        let status: Int
        let data: Data
        let headers: [String: String]
        let onRequest: (() -> Void)?
    }

    private static let lock = NSLock()
    private static var queue: [Reply] = []
    private static var history: [URLRequest] = []
    static var requests: [URLRequest] { lock.withLock { history } }

    static func enqueue(_ json: Any, status: Int = 200, headers: [String: String] = [:], onRequest: (() -> Void)? = nil) {
        let data = json as? Data ?? (try! JSONSerialization.data(withJSONObject: json))
        lock.withLock { queue.append(Reply(status: status, data: data, headers: headers, onRequest: onRequest)) }
    }

    static func reset() {
        lock.withLock { queue = []; history = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply: Reply? = Self.lock.withLock {
            Self.history.append(request)
            return Self.queue.isEmpty ? nil : Self.queue.removeFirst()
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        reply.onRequest?()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
