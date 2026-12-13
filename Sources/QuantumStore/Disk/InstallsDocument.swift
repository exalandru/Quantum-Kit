import Foundation

/// `installs.json` as read from disk: the typed view this client works with, plus the raw JSON it came from, so a rewrite
/// keeps what this client does not understand (K-I5): unknown top-level fields, unknown fields of a known entry, and whole
/// entries it cannot decode. Identity of an entry is its natural key: (app, modelId, variant) for a requirement,
/// (modelId, variant, release) for an installed model. No merging: a typed entry replaces the raw entry of the same key
/// at the keys this client owns, and a key this client removed is removed.
struct InstallsDocument {
    /// What this client understands. Entries it cannot decode are not here.
    var installs: Installs
    private var top: [String: JSONValue]
    private var requirements: [EntryDecoding.Known<InstallRequirement>]
    private var installed: [EntryDecoding.Known<InstalledModel>]
    /// Entries this client cannot decode, with their position in the original array.
    private(set) var foreignRequirements: [EntryDecoding.Foreign]
    private(set) var foreignInstalled: [EntryDecoding.Foreign]

    /// Parses the bytes of `installs.json`. A higher schema major is `StoreError.updateRequired`; anything else that is not
    /// a document of this shape is `StoreError.corrupt(path:)`.
    static func parse(_ data: Data, path: String) throws -> InstallsDocument {
        let tree: JSONValue
        do { tree = try JSONValue(jsonData: data) } catch { throw StoreError.corrupt(path: path) }
        do { try Installs.checkSchema(in: tree) } catch let e as StoreError { throw e } catch { throw StoreError.corrupt(path: path) }
        guard case .object(let object) = tree, let schema = tree["schema"]?.stringValue,
              case .array(let rawRequirements)? = object["requirements"],
              case .array(let rawInstalled)? = object["installed"] else { throw StoreError.corrupt(path: path) }
        let r: (known: [EntryDecoding.Known<InstallRequirement>], foreign: [EntryDecoding.Foreign]) = EntryDecoding.split(rawRequirements)
        let i: (known: [EntryDecoding.Known<InstalledModel>], foreign: [EntryDecoding.Foreign]) = EntryDecoding.split(rawInstalled)
        return InstallsDocument(
            installs: Installs(schema: schema, requirements: r.known.map(\.value), installed: i.known.map(\.value)),
            top: object, requirements: r.known, installed: i.known, foreignRequirements: r.foreign, foreignInstalled: i.foreign)
    }

    static func read(_ url: URL) throws -> InstallsDocument {
        let data: Data
        do { data = try Data(contentsOf: url) } catch let e as NSError {
            throw StoreError.io(errno: e.domain == NSPOSIXErrorDomain ? Int32(e.code) : ENOENT, path: url.path)
        }
        return try parse(data, path: url.path)
    }

    /// Canonical bytes of `installs.json` after the caller changed the typed view: raw content this client does not own is
    /// carried over unchanged.
    func encoded(_ new: Installs) throws -> Data {
        var object = top
        object["requirements"] = try Self.merged(
            new.requirements, original: requirements, foreign: foreignRequirements,
            key: { "\($0.app)\u{0}\($0.modelId)\u{0}\($0.variant.rawValue)" })
        object["installed"] = try Self.merged(
            new.installed, original: installed, foreign: foreignInstalled,
            key: { "\($0.modelId)\u{0}\($0.variant.rawValue)\u{0}\($0.release)" })
        return CanonicalJSON.encode(.object(object))
    }

    private static func merged<T: Codable>(
        _ entries: [T], original: [EntryDecoding.Known<T>], foreign: [EntryDecoding.Foreign], key: (T) -> String
    ) throws -> JSONValue {
        var pool = original
        var out: [JSONValue] = []
        for entry in entries {
            let encoded = try ownedFields(entry)
            var object: [String: JSONValue] = [:]
            if let i = pool.firstIndex(where: { key($0.value) == key(entry) }) {
                let old = pool.remove(at: i)
                if case .object(let raw) = old.raw {
                    object = raw
                    // Fields the typed value had when it was read and no longer has: this client removed them.
                    let before = try ownedFields(old.value)
                    for name in before.keys where encoded[name] == nil && object[name] != .null { object[name] = nil }
                }
            }
            for (name, value) in encoded { object[name] = value }
            out.append(.object(object))
        }
        for f in foreign.sorted(by: { $0.index < $1.index }) { out.insert(f.raw, at: min(f.index, out.count)) }
        return .array(out)
    }

    private static func ownedFields<T: Encodable>(_ value: T) throws -> [String: JSONValue] {
        guard case .object(let o) = try JSONValue(jsonData: JSONEncoder().encode(value)) else { return [:] }
        return o
    }

    // MARK: Raw view of the entries this client cannot decode (garbage collection, K-I6)

    /// The manifest file and blob digests of an installed entry this client cannot decode, read from the raw JSON
    /// (`files[].sha256` of every component, `files.*.sha256`). Throws `corrupt` when that is impossible.
    static func foreignManifest(_ entry: JSONValue, layout: StoreLayout, installsPath: String) throws -> (url: URL, digests: [String]) {
        guard let modelId = entry["modelId"]?.stringValue, isValidModelId(modelId),
              let variant = entry["variant"]?.stringValue, isSafePathComponent(variant),
              case .int(let release)? = entry["release"], release >= 1 else { throw StoreError.corrupt(path: installsPath) }
        let url = layout.manifestsDir.appendingPathComponent(modelId, isDirectory: true)
            .appendingPathComponent(variant, isDirectory: true).appendingPathComponent("\(release).json")
        guard let bytes = try? Data(contentsOf: url) else { throw StoreError.corrupt(path: url.path) }
        if let expected = entry["manifestSha256"]?.stringValue, CanonicalJSON.sha256Hex(bytes) != expected {
            throw StoreError.corrupt(path: url.path)
        }
        return (url, try rawDigests(ofManifest: bytes, path: url.path))
    }

    /// The blob digests a manifest references, from its raw JSON, without typed decoding.
    static func rawDigests(ofManifest bytes: Data, path: String) throws -> [String] {
        guard let tree = try? JSONValue(jsonData: bytes), case .object = tree else { throw StoreError.corrupt(path: path) }
        var digests: [String] = []
        var found = false
        func take(_ file: JSONValue?) throws {
            guard let sha = file?["sha256"]?.stringValue, BlobStore.isValidDigest(sha) else { throw StoreError.corrupt(path: path) }
            digests.append(sha)
        }
        if case .object(let components)? = tree["components"] {
            found = true
            for component in components.values {
                guard case .array(let files)? = component["files"] else { throw StoreError.corrupt(path: path) }
                for f in files { try take(f) }
            }
        }
        if case .object(let files)? = tree["files"] {
            found = true
            for f in files.values { try take(f) }
        }
        guard found else { throw StoreError.corrupt(path: path) }
        return digests
    }

    private static func isSafePathComponent(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 32 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D }
    }
}
