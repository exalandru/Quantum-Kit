import Foundation

/// One HTTP exchange; injected so tests need no network.
public protocol UpdateHTTP: Sendable {
    func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionUpdateHTTP: UpdateHTTP {
    public init() {}
    public func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// What a `releases` answer means. Same installability rule as the Portal's `ReleaseParser`: a draft is no release, and a release
/// needs a version tag and a disk image (what the Portal can install), so app and Portal agree on which releases exist.
public enum ReleaseAnswer: Sendable, Equatable {
    /// `stable`: the newest final release; `newest`: the newest release of any kind (a test version when it is newer than `stable`).
    case releases(stable: AvailableUpdate?, newest: AvailableUpdate?)
    /// Network error, rate limit, server error, unreadable body: says nothing about the releases.
    case unknown

    public static func parse(status: Int, body: Data) -> ReleaseAnswer {
        switch status {
        case 404: return .releases(stable: nil, newest: nil)
        case 200: break
        default: return .unknown
        }
        guard let any = try? JSONSerialization.jsonObject(with: body), let list = any as? [[String: Any]] else { return .unknown }
        var stable: AvailableUpdate?, newest: AvailableUpdate?
        for o in list {
            if (o["draft"] as? Bool) == true { continue }
            guard let tag = o["tag_name"] as? String, let version = SemanticVersion(tag) else { continue }
            let assets = (o["assets"] as? [[String: Any]]) ?? []
            guard assets.contains(where: { (($0["name"] as? String) ?? "").lowercased().hasSuffix(".dmg") }) else { continue }
            let candidate = AvailableUpdate(version: version, tag: tag)
            if newest == nil || version > newest!.version { newest = candidate }
            let isTest = (o["prerelease"] as? Bool) == true || version.isPreRelease
            if !isTest, stable == nil || version > stable!.version { stable = candidate }
        }
        return .releases(stable: stable, newest: newest)
    }
}

/// Test and screenshot seam (`QUANTUM_UPDATE_FAKE_LATEST=9.9.9`): answers every request with a release of that tag, offline.
/// A tag with a pre-release part (`9.9.9-rc.1`) is served as a GitHub pre-release.
public struct FakeLatestHTTP: UpdateHTTP {
    public let tag: String
    public init(tag: String) { self.tag = tag }
    public func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let pre = SemanticVersion(tag)?.isPreRelease == true
        let body = #"[{"tag_name":"\#(tag)","draft":false,"prerelease":\#(pre),"assets":[{"name":"fake.dmg"}]}]"#
        let response = HTTPURLResponse(url: request.url ?? UpdateApp.qis.releasesURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}
