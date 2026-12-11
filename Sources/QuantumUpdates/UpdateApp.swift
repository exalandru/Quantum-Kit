import Foundation

/// One suite app as the update check sees it: where its releases are and which page downloads it.
public struct UpdateApp: Sendable, Hashable {
    /// `qis qu qmc qme`, the `appId` of the Portal's `apps.json`.
    public let id: String
    /// The GitHub repository of the app (`apps.json` `githubRepo`), whose `releases/latest` the Portal reads too.
    public let repo: String
    /// The app's page on exalandru.com (`apps.json` `website`).
    public let downloadPage: URL

    public static let owner = "exalandru"

    public init(id: String, repo: String, downloadPage: URL) { self.id = id; self.repo = repo; self.downloadPage = downloadPage }

    /// The releases, newest first (`releases/latest` hides pre-releases, which the test-versions channel needs).
    public var releasesURL: URL { URL(string: "https://api.github.com/repos/\(Self.owner)/\(repo)/releases?per_page=30")! }

    public static let qis = UpdateApp(id: "qis", repo: "Quantum-Image-Studio", downloadPage: URL(string: "https://www.exalandru.com/quantum-image-studio")!)
    public static let qu = UpdateApp(id: "qu", repo: "Quantum-Upscaler", downloadPage: URL(string: "https://www.exalandru.com/quantum-upscaler")!)
    public static let qmc = UpdateApp(id: "qmc", repo: "Quantum-Music-Composer", downloadPage: URL(string: "https://www.exalandru.com/quantum-music-composer")!)
    public static let qme = UpdateApp(id: "qme", repo: "Quantum-Media-Encoder", downloadPage: URL(string: "https://www.exalandru.com/quantum-media-encoder")!)
    public static let all: [UpdateApp] = [.qis, .qu, .qmc, .qme]
}

/// A release newer than the running build.
public struct AvailableUpdate: Sendable, Hashable {
    public let version: SemanticVersion
    public let tag: String
    public init(version: SemanticVersion, tag: String) { self.version = version; self.tag = tag }
}

/// Where the notice sends the user: Quantum Portal when it is installed, else the app's download page.
public enum UpdateDestination: Sendable, Hashable {
    case portal
    case downloadPage(URL)

    public static func choose(app: UpdateApp, portal: PortalDetector) -> UpdateDestination {
        portal.isInstalled() ? .portal : .downloadPage(app.downloadPage)
    }
}
