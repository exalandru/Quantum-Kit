import Foundation

/// Answer of a transport to `fetch(_:from:)`.
public struct TransportResponse: Sendable {
    /// Where the body starts: `offset` if the Range request was honoured, `0` if it was ignored.
    public let startOffset: Int64
    /// Total length of the resource when known.
    public let totalLength: Int64?
    public let body: AsyncThrowingStream<Data, Error>

    public init(startOffset: Int64, totalLength: Int64?, body: AsyncThrowingStream<Data, Error>) {
        self.startOffset = startOffset; self.totalLength = totalLength; self.body = body
    }
}

/// Injected network layer of the installer.
public protocol BlobTransport: Sendable {
    func fetch(_ url: URL, from offset: Int64) async throws -> TransportResponse
}

/// Production transport over `URLSession` (`Range: bytes=<offset>-`). The body is delivered in the chunks the
/// URL loading system hands out (a per-request `URLSessionDataDelegate`), not byte by byte.
///
/// `bearerToken`, when given, is sent as `Authorization: Bearer …` ONLY to `https://huggingface.co`; a redirect
/// to any other host (CDN) drops the header. The closure is read once per `fetch`; the token is never logged.
public struct URLSessionTransport: BlobTransport {
    /// The only host that receives the bearer token.
    public static let tokenHost = "huggingface.co"

    private let session: URLSession
    private let bearerToken: (@Sendable () -> String?)?

    public init(session: URLSession = .shared, bearerToken: (@Sendable () -> String?)? = nil) {
        self.session = session
        self.bearerToken = bearerToken
    }

    static func mayCarryToken(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https" else { return false }
        return url.host?.lowercased() == tokenHost
    }

    public func fetch(_ url: URL, from offset: Int64) async throws -> TransportResponse {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        if Self.mayCarryToken(url), let token = bearerToken?(), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let task = session.dataTask(with: request)
        let delegate = ChunkDelegate(body: continuation, task: task)
        task.delegate = delegate
        continuation.onTermination = { @Sendable _ in task.cancel() }

        let response: URLResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<URLResponse, Error>) in
                delegate.setResponseContinuation(c)
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            task.cancel()
        }
        guard let http = response as? HTTPURLResponse else { task.cancel(); throw StoreError.http(-1) }
        let start: Int64
        var total: Int64?
        switch http.statusCode {
        case 206:
            start = offset
            // Content-Range: bytes <a>-<b>/<total>
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/"), let t = Int64(range[range.index(after: slash)...]) {
                total = t
            }
        case 200:
            start = 0
            if http.expectedContentLength >= 0 { total = http.expectedContentLength }
        default:
            task.cancel()
            throw StoreError.http(http.statusCode)
        }
        return TransportResponse(startOffset: start, totalLength: total, body: Self.paced(stream, delegate: delegate))
    }

    /// Re-exposes the delegate's stream, reporting every consumed chunk so the delegate can resume a task it
    /// suspended for back-pressure. Dropping or cancelling the consumer ends the inner stream, which cancels the task.
    private static func paced(_ inner: AsyncThrowingStream<Data, Error>, delegate: ChunkDelegate) -> AsyncThrowingStream<Data, Error> {
        let box = IteratorBox(inner.makeAsyncIterator())
        return AsyncThrowingStream<Data, Error>(unfolding: {
            guard let chunk = try await box.next() else { return nil }
            delegate.consumed(chunk.count)
            return chunk
        })
    }
}

/// The unfolding closure is only ever called by the stream's single consumer, one call at a time.
private final class IteratorBox: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<Data, Error>.AsyncIterator
    init(_ iterator: AsyncThrowingStream<Data, Error>.AsyncIterator) { self.iterator = iterator }
    func next() async throws -> Data? { try await iterator.next() }
}

/// Per-request delegate: resolves the response, forwards every received `Data` chunk to the body stream and
/// strips the `Authorization` header from redirects to hosts other than `URLSessionTransport.tokenHost`.
private final class ChunkDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let body: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<URLResponse, Error>?
    private weak var task: URLSessionDataTask?
    /// Bytes received but not yet consumed. Above `highWater` the task is suspended until the consumer
    /// drains below `lowWater`, so a slow disk never makes the network buffer grow without bound.
    private var buffered = 0
    private var suspended = false
    static let highWater = 64 * 1024 * 1024
    static let lowWater = 16 * 1024 * 1024

    init(body: AsyncThrowingStream<Data, Error>.Continuation, task: URLSessionDataTask) {
        self.body = body
        self.task = task
    }

    func consumed(_ count: Int) {
        lock.lock()
        buffered -= count
        if suspended && buffered <= Self.lowWater { suspended = false; task?.resume() }
        lock.unlock()
    }

    func setResponseContinuation(_ c: CheckedContinuation<URLResponse, Error>) {
        lock.lock(); responseContinuation = c; lock.unlock()
    }

    private func takeResponseContinuation() -> CheckedContinuation<URLResponse, Error>? {
        lock.lock(); defer { lock.unlock() }
        let c = responseContinuation; responseContinuation = nil; return c
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        takeResponseContinuation()?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        buffered += data.count
        // Suspend before yielding, under the lock: the consumer can only resume after this chunk is consumed.
        if !suspended && buffered >= Self.highWater { suspended = true; dataTask.suspend() }
        lock.unlock()
        body.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let c = takeResponseContinuation() {
            c.resume(throwing: error ?? StoreError.http(-1))   // finished without a response
        }
        if let error {
            body.finish(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error)
        } else {
            body.finish()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        var next = request
        if !URLSessionTransport.mayCarryToken(next.url) { next.setValue(nil, forHTTPHeaderField: "Authorization") }
        completionHandler(next)
    }
}

/// Download URLs of Hugging Face repositories (spec §2.2): `https://huggingface.co/{repo}/resolve/{revision}/{path}`.
public enum HuggingFaceURL {
    private static let segmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/")
        return set
    }()

    private static func encode(_ segment: Substring) -> String {
        String(segment).addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? String(segment)
    }

    public static func resolve(repo: String, revision: String, path: String) throws -> URL {
        let repoPart = repo.split(separator: "/", omittingEmptySubsequences: false).map(encode).joined(separator: "/")
        let pathPart = path.split(separator: "/", omittingEmptySubsequences: false).map(encode).joined(separator: "/")
        let string = "https://huggingface.co/\(repoPart)/resolve/\(encode(Substring(revision)))/\(pathPart)"
        guard let url = URL(string: string) else { throw StoreError.manifestMismatch("unbuildable URL \(string)") }
        return url
    }

    /// `https://huggingface.co/datasets/{repo}/resolve/{revision}/{path}` (dataset repositories).
    public static func resolveDataset(repo: String, revision: String, path: String) throws -> URL {
        let repoPart = repo.split(separator: "/", omittingEmptySubsequences: false).map(encode).joined(separator: "/")
        let pathPart = path.split(separator: "/", omittingEmptySubsequences: false).map(encode).joined(separator: "/")
        let string = "https://huggingface.co/datasets/\(repoPart)/resolve/\(encode(Substring(revision)))/\(pathPart)"
        guard let url = URL(string: string) else { throw StoreError.manifestMismatch("unbuildable URL \(string)") }
        return url
    }

    /// URL of a catalogue manifest reference, by its `repoType` (absent = `model`). An unknown value is refused.
    public static func resolve(manifest ref: ManifestReference) throws -> URL {
        switch ref.repoType {
        case nil, "model"?: return try resolve(repo: ref.repo, revision: ref.revision, path: ref.path)
        case "dataset"?: return try resolveDataset(repo: ref.repo, revision: ref.revision, path: ref.path)
        case let other?: throw StoreError.manifestMismatch("unknown repoType \(other)")
        }
    }
}
