import Foundation
import QuantumStore

/// Why a model cannot be handed to a job.
public enum ModelAcquireError: Error, LocalizedError, Equatable {
    case notInstalled(String)
    public var errorDescription: String? {
        switch self {
        case .notInstalled(let t): return "\(t) is not installed. Install it from Models… in the toolbar."
        }
    }
}

/// Resolved model files of one job step, under store leases that hold until `release()`. A lease keeps the store's
/// garbage collection (and another app's removal of the model) from deleting the blobs while the engine reads them.
public final class ModelLease: @unchecked Sendable {
    private let store: ModelStore
    private let lock = NSLock()
    private var held: [ModelKey: ResolvedModel] = [:]
    private var released = false

    init(store: ModelStore) { self.store = store }

    /// Number of models still under lease.
    public var heldCount: Int { lock.withLock { held.count } }

    func add(_ key: ModelKey, _ r: ResolvedModel) { lock.withLock { held[key] = r } }

    /// The resolved model under this lease; throws `notInstalled` when it was not acquired.
    public func resolved(_ modelId: String, _ variant: Variant) throws -> ResolvedModel {
        guard let r = lock.withLock({ held[ModelKey(modelId: modelId, variant: variant)] }) else {
            throw ModelAcquireError.notInstalled(modelId)
        }
        return r
    }

    public func url(_ modelId: String, _ variant: Variant, _ path: String) throws -> URL {
        try resolved(modelId, variant).url(for: path)
    }

    /// Releases every lease taken for this job. Safe to call twice.
    public func release() async {
        let items: [ResolvedModel] = lock.withLock {
            if released { return [] }
            released = true
            let all = Array(held.values); held = [:]; return all
        }
        for r in items { try? await store.release(r) }
    }
}
