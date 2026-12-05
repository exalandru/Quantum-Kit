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

/// Production transport over `URLSession` (`Range: bytes=<offset>-`). Compiled but never exercised by tests.
public struct URLSessionTransport: BlobTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    public func fetch(_ url: URL, from offset: Int64) async throws -> TransportResponse {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw StoreError.http(-1) }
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
            throw StoreError.http(http.statusCode)
        }
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    var buffer = Data()
                    for try await byte in bytes {
                        buffer.append(byte)
                        if buffer.count >= 64 * 1024 { continuation.yield(buffer); buffer = Data() }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return TransportResponse(startOffset: start, totalLength: total, body: body)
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
}
