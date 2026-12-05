import Darwin
import Dispatch
import Foundation

/// Cross-process exclusive lock: `flock(LOCK_EX)` on a fresh descriptor per acquisition. BSD `flock` is
/// per open file description, so two acquisitions inside one process exclude each other too.
/// The blocking call runs on a private serial queue, never on the cooperative pool.
public final class FileLock: Sendable {
    public let url: URL
    private let queue = DispatchQueue(label: "quantumkit.filelock")

    public init(url: URL) { self.url = url }

    /// Runs `body` while holding the exclusive lock. `body` runs on the caller's isolation.
    public func withExclusiveLock<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () throws -> T
    ) async throws -> T {
        let fd = try await acquire()
        let result: T
        do {
            result = try body()
        } catch {
            release(fd)
            throw error
        }
        release(fd)
        return result
    }

    private func acquire() async throws -> Int32 {
        let path = url.path
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
            queue.async {
                let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
                if fd < 0 { cont.resume(throwing: StoreError.last(path)); return }
                while flock(fd, LOCK_EX) != 0 {
                    if errno == EINTR { continue }
                    let e = StoreError.last(path)
                    close(fd)
                    cont.resume(throwing: e)
                    return
                }
                cont.resume(returning: fd)
            }
        }
    }

    private func release(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }
}
