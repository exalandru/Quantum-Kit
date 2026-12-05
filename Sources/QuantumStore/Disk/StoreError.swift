import Foundation

/// Typed errors of the on-disk layer.
public enum StoreError: Error, Equatable, Sendable {
    /// Size or SHA-256 of a file does not match what was expected.
    case integrity(String)
    /// A POSIX call failed.
    case io(errno: Int32, path: String)
    /// A metadata file exists but cannot be decoded.
    case corrupt(path: String)
    /// A blob digest is not 64 lowercase hex characters.
    case invalidDigest(String)
}

extension StoreError {
    static func last(_ path: String) -> StoreError { .io(errno: errno, path: path) }
}
