import Darwin
import Dispatch
import Foundation

/// Cross-process change propagation for the shared store (spec §4.4).
///
/// **Writers** call `post(root:)` after every mutation that readers can see (`installs.json`, garbage collection, a
/// blob relocation, the start and end of a download). `ModelStore` does it itself; apps never post.
/// The post goes to the in-process `NotificationCenter` and to the `DistributedNotificationCenter` (other processes).
///
/// **Readers** call `observe(root:)`. It listens to both centres AND watches the store root and `downloads/` with
/// `DispatchSource` file-system objects, so a change is seen even when the writer is an older build that never posts,
/// a sandbox drops the distributed notification, or the app was not running yet. Everything is coalesced: a burst of
/// notifications and file events calls the handler once, `debounce` seconds after the last one, on the main actor.
public enum StoreChanges {
    /// Name of the notification. Distributed: its `object` is the store root path (symlinks resolved); in-process: `userInfo["root"]`.
    public static let notificationName = Notification.Name("com.exalandru.common.storeChanged")

    static func key(_ root: URL) -> String { root.resolvingSymlinksInPath().standardizedFileURL.path }

    /// Announces that the store at `root` changed.
    public static func post(root: URL) {
        let k = key(root)
        // The local centre matches `object` by identity, so the root travels in userInfo here.
        NotificationCenter.default.post(name: notificationName, object: nil, userInfo: ["root": k])
        DistributedNotificationCenter.default().postNotificationName(
            notificationName, object: k, userInfo: ["pid": Int(getpid())], deliverImmediately: true)
    }

    /// Calls `onChange` on the main actor, once per burst of changes to the store at `root`, until the returned
    /// observer is cancelled or released.
    public static func observe(root: URL, debounce: TimeInterval = 0.3,
                               onChange: @escaping @MainActor @Sendable () -> Void) -> StoreChangeObserver {
        StoreChangeObserver(root: root, debounce: debounce, onChange: onChange)
    }
}

public final class StoreChangeObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "quantumkit.storechanges")
    private let debounce: TimeInterval
    private let onChange: @MainActor @Sendable () -> Void
    private var pending: DispatchWorkItem?
    private var sources: [DispatchSourceFileSystemObject] = []
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var distributedTokens: [NSObjectProtocol] = []
    private var cancelled = false
    private let state = NSLock()

    init(root: URL, debounce: TimeInterval, onChange: @escaping @MainActor @Sendable () -> Void) {
        self.debounce = debounce
        self.onChange = onChange
        let key = StoreChanges.key(root)
        let local = NotificationCenter.default.addObserver(forName: StoreChanges.notificationName, object: nil, queue: nil) { [weak self] n in
            if n.userInfo?["root"] as? String == key { self?.trigger() }
        }
        tokens.append((NotificationCenter.default, local))
        let dist = DistributedNotificationCenter.default().addObserver(forName: StoreChanges.notificationName, object: key,
                                                                       queue: nil) { [weak self] _ in self?.trigger() }
        distributedTokens.append(dist)
        let layout = StoreLayout(root: root)
        // Create first, watch after: creating `downloads/` must not fire the watcher of the root.
        for dir in [layout.root, layout.downloadsDir] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        for dir in [layout.root, layout.downloadsDir] { watch(dir) }
    }

    private func watch(_ dir: URL) {
        let fd = open(dir.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .link, .extend], queue: queue)
        source.setEventHandler { [weak self] in self?.trigger() }
        source.setCancelHandler { close(fd) }
        source.resume()
        sources.append(source)
    }

    /// Coalesces: every trigger restarts the debounce timer. State sits behind a lock, never `queue.sync`: the last release
    /// of an observer can happen on `queue` itself (inside a trigger), where a `sync` would deadlock.
    private func trigger() {
        let handler = onChange
        let item = DispatchWorkItem { DispatchQueue.main.async { MainActor.assumeIsolated { handler() } } }
        state.lock()
        if cancelled { state.unlock(); return }
        pending?.cancel()
        pending = item
        state.unlock()
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }

    public func cancel() {
        state.lock()
        cancelled = true
        pending?.cancel(); pending = nil
        let toCancel = sources, local = tokens, dist = distributedTokens
        sources = []; tokens = []; distributedTokens = []
        state.unlock()
        for (center, t) in local { center.removeObserver(t) }
        for t in dist { DistributedNotificationCenter.default().removeObserver(t) }
        for s in toCancel { s.cancel() }
    }

    deinit { cancel() }
}
