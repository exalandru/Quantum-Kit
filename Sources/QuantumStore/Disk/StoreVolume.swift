import Foundation

/// Free space and name of the volume that holds the blobs (K-I7): always the LIVE blob root (`layout.blobRoot`), never the
/// metadata root, which stays on the internal disk when the blobs are moved to another volume.
public enum StoreVolume {
    /// Bytes available for important usage on the volume holding `url` (the nearest existing ancestor); nil when unknown.
    public static func availableBytes(at url: URL) -> Int64? {
        let values = try? existingAncestor(url).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Name of the volume holding `url` (the nearest existing ancestor); nil when unknown.
    public static func volumeName(at url: URL) -> String? {
        (try? existingAncestor(url).resourceValues(forKeys: [.volumeNameKey]))?.volumeName
    }

    public static func existingAncestor(_ u: URL) -> URL {
        var c = u
        while !FileManager.default.fileExists(atPath: c.path), c.pathComponents.count > 1 { c.deleteLastPathComponent() }
        return c
    }

    /// Free bytes of the volume of `layout.blobRoot`: `freeSpace` is asked about the blob root and about nothing else.
    public static func freeBytes(layout: StoreLayout, freeSpace: (URL) -> Int64?) -> Int64? { freeSpace(layout.blobRoot) }

    /// Volume name of `layout.blobRoot`: `volumeName` is asked about the blob root and about nothing else.
    public static func name(layout: StoreLayout, volumeName: (URL) -> String? = { StoreVolume.volumeName(at: $0) }) -> String? {
        volumeName(layout.blobRoot)
    }

    /// Bytes still to write for an install: the missing blobs minus what their `.part` files already hold.
    /// `partBytes` is the size of the part of a digest (nil: none). A part never counts for more than its blob.
    static func missingBytes(blobs: [(sha256: String, bytes: Int64)], contains: (String) -> Bool, partBytes: (String) -> Int64?) -> Int64 {
        blobs.reduce(into: Int64(0)) { sum, b in
            guard !contains(b.sha256) else { return }
            sum += b.bytes - min(b.bytes, max(0, partBytes(b.sha256) ?? 0))
        }
    }
}
