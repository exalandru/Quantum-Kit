import Foundation

/// Where the suite's shared model store lives.
public enum StoreLocation {
    /// Environment variable that overrides the store root.
    public static let environmentKey = "QP_STORE_ROOT"
    /// Per-user default root, relative to the home directory.
    public static let defaultRelativePath = "Library/Application Support/com.exalandru.common"

    /// The store root every suite process uses: `QP_STORE_ROOT` when set and non-empty, otherwise
    /// `<home>/Library/Application Support/com.exalandru.common`. Pure: creates nothing on disk and never
    /// touches the App Group (opening the store creates the directory).
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment,
                               home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let path = environment[environmentKey], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return home.appendingPathComponent(defaultRelativePath, isDirectory: true)
    }

    /// Production store root: the App Group container (ADR 0001). Tests must never call this (it creates
    /// the container in the user's Library); `ModelStore` takes an injected root.
    public static func appGroup(_ groupID: String) throws -> URL {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            throw StoreError.noAppGroup(groupID)
        }
        return url
    }
}
