import Foundation

/// A rewriter input that cannot be used (a missing job file, a malformed tokenizer config, a header that contradicts the job).
/// Each engine maps it to its own weights error at the one place it loads a rewriter.
public struct RewriterError: Error, LocalizedError, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}
