import Foundation
import Testing
import QuantumStore

/// `URLProtocol` stub: records the headers of every request and answers from a table keyed by URL.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Seen { var url: String; var authorization: String?; var range: String? }
    enum Reply { case body(status: Int, headers: [String: String], chunks: [Data]); case redirect(to: String) }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var seenLog: [Seen] = []

    static func register(_ url: String, _ reply: Reply) { lock.lock(); replies[url] = reply; lock.unlock() }
    static func seen(prefix: String) -> [Seen] { lock.lock(); defer { lock.unlock() }; return seenLog.filter { $0.url.hasPrefix(prefix) } }

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: c)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        Self.lock.lock()
        Self.seenLog.append(Seen(url: url.absoluteString, authorization: request.value(forHTTPHeaderField: "Authorization"),
                                 range: request.value(forHTTPHeaderField: "Range")))
        let reply = Self.replies[url.absoluteString]
        Self.lock.unlock()
        switch reply {
        case .redirect(let to)?:
            let r = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": to])!
            var next = URLRequest(url: URL(string: to)!)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields   // what URLSession does by default
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: r)
        case .body(let status, let headers, let chunks)?:
            let r = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
            for c in chunks { client?.urlProtocol(self, didLoad: c) }
            client?.urlProtocolDidFinishLoading(self)
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
        }
    }
}

private func drain(_ r: TransportResponse) async throws -> Data {
    var out = Data()
    for try await chunk in r.body { out.append(chunk) }
    return out
}

@Suite struct URLSessionTransportTests {
    static let token = "hf_test_token_value"

    @Test func tokenSentToHuggingFaceOnly() async throws {
        let hf = "https://huggingface.co/t1/resolve/main/a.bin"
        let other = "https://example.com/t1/a.bin"
        StubProtocol.register(hf, .body(status: 200, headers: ["Content-Length": "3"], chunks: [Data([1, 2, 3])]))
        StubProtocol.register(other, .body(status: 200, headers: ["Content-Length": "3"], chunks: [Data([1, 2, 3])]))
        let t = URLSessionTransport(session: StubProtocol.session(), bearerToken: { Self.token })
        _ = try await drain(try await t.fetch(URL(string: hf)!, from: 0))
        _ = try await drain(try await t.fetch(URL(string: other)!, from: 0))
        #expect(StubProtocol.seen(prefix: hf).first?.authorization == "Bearer \(Self.token)")
        #expect(StubProtocol.seen(prefix: other).first?.authorization == nil)
    }

    @Test func noTokenClosureOrEmptyTokenSendsNoHeader() async throws {
        let hf = "https://huggingface.co/t2/resolve/main/a.bin"
        StubProtocol.register(hf, .body(status: 200, headers: [:], chunks: [Data([9])]))
        _ = try await drain(try await URLSessionTransport(session: StubProtocol.session()).fetch(URL(string: hf)!, from: 0))
        _ = try await drain(try await URLSessionTransport(session: StubProtocol.session(), bearerToken: { nil }).fetch(URL(string: hf)!, from: 0))
        _ = try await drain(try await URLSessionTransport(session: StubProtocol.session(), bearerToken: { "" }).fetch(URL(string: hf)!, from: 0))
        let seen = StubProtocol.seen(prefix: hf)
        #expect(seen.count == 3)
        #expect(seen.allSatisfy { $0.authorization == nil })
    }

    @Test func lookalikeHostsAndPlainHTTPGetNoToken() async throws {
        let urls = ["https://huggingface.co.evil.example/t3/a", "https://cdn.huggingface.co/t3/a", "http://huggingface.co/t3/a"]
        for u in urls { StubProtocol.register(u, .body(status: 200, headers: [:], chunks: [Data([1])])) }
        let t = URLSessionTransport(session: StubProtocol.session(), bearerToken: { Self.token })
        for u in urls { _ = try await drain(try await t.fetch(URL(string: u)!, from: 0)) }
        for u in urls { #expect(StubProtocol.seen(prefix: u).first?.authorization == nil, "\(u)") }
    }

    @Test func redirectToCDNStripsTokenAndKeepsRange() async throws {
        let hf = "https://huggingface.co/t4/resolve/main/big.bin"
        let cdn = "https://cdn-lfs.example.net/t4/big.bin"
        StubProtocol.register(hf, .redirect(to: cdn))
        StubProtocol.register(cdn, .body(status: 206, headers: ["Content-Range": "bytes 5-7/8"], chunks: [Data([5]), Data([6, 7])]))
        let t = URLSessionTransport(session: StubProtocol.session(), bearerToken: { Self.token })
        let r = try await t.fetch(URL(string: hf)!, from: 5)
        #expect(r.startOffset == 5 && r.totalLength == 8)
        #expect(try await drain(r) == Data([5, 6, 7]))
        #expect(StubProtocol.seen(prefix: hf).first?.authorization == "Bearer \(Self.token)")
        let hop = StubProtocol.seen(prefix: cdn).first
        #expect(hop != nil)
        #expect(hop?.authorization == nil)
        #expect(hop?.range == "bytes=5-")
    }

    @Test func redirectBackToHuggingFaceKeepsToken() async throws {
        let a = "https://huggingface.co/t5/a", b = "https://huggingface.co/t5/b"
        StubProtocol.register(a, .redirect(to: b))
        StubProtocol.register(b, .body(status: 200, headers: [:], chunks: [Data([1])]))
        let t = URLSessionTransport(session: StubProtocol.session(), bearerToken: { Self.token })
        _ = try await drain(try await t.fetch(URL(string: a)!, from: 0))
        #expect(StubProtocol.seen(prefix: b).first?.authorization == "Bearer \(Self.token)")
    }

    @Test func chunksStatusesAndSemantics() async throws {
        let ok = "https://huggingface.co/t6/ok", ignored = "https://huggingface.co/t6/ignored", bad = "https://huggingface.co/t6/bad"
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        StubProtocol.register(ok, .body(status: 200, headers: ["Content-Length": "\(big.count)"], chunks: [big.prefix(100_000), big.dropFirst(100_000)]))
        StubProtocol.register(ignored, .body(status: 200, headers: ["Content-Length": "4"], chunks: [Data([1, 2, 3, 4])]))
        StubProtocol.register(bad, .body(status: 404, headers: [:], chunks: []))
        let t = URLSessionTransport(session: StubProtocol.session())
        let r = try await t.fetch(URL(string: ok)!, from: 0)
        #expect(r.startOffset == 0 && r.totalLength == Int64(big.count))
        #expect(try await drain(r) == big)
        // Range ignored (200 although offset > 0) → startOffset 0.
        let r2 = try await t.fetch(URL(string: ignored)!, from: 2)
        #expect(r2.startOffset == 0 && r2.totalLength == 4)
        _ = try await drain(r2)
        do { _ = try await t.fetch(URL(string: bad)!, from: 0); Issue.record("expected http error") }
        catch let e as StoreError { #expect(e == .http(404)) }
    }

    @Test func cancellingTheConsumerEndsTheStream() async throws {
        let u = "https://huggingface.co/t7/slow"
        StubProtocol.register(u, .body(status: 200, headers: [:], chunks: Array(repeating: Data(count: 1000), count: 50)))
        let t = URLSessionTransport(session: StubProtocol.session())
        let task = Task { () -> Int in
            let r = try await t.fetch(URL(string: u)!, from: 0)
            var n = 0
            for try await c in r.body { n += c.count; try Task.checkCancellation(); if n >= 1000 { withUnsafeCurrentTask { $0?.cancel() } } }
            return n
        }
        _ = try? await task.value   // must return, not hang
        #expect(task.isCancelled)
    }
}
