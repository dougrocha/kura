import CryptoKit
import Foundation
import ImageIO

/// What the app shows before its server answers: the last image list, and where
/// the server keeps its thumbnails.
struct LibrarySnapshot: Codable, Equatable, Sendable {
    var images: [KuraImage]
    var thumbnails: URL?
}

struct SnapshotStore: Sendable {
    let url: URL

    /// One file per library the app can be pointed at. `nil` when the app talks to a
    /// server it didn't start, whose library it can't know.
    static var standard: SnapshotStore? {
        let environment = ProcessInfo.processInfo.environment
        guard environment["KURA_URL"] == nil else { return nil }
        var name = "library"
        if let library = environment["KURA_LIBRARY"], !library.isEmpty {
            let digest = SHA256.hash(data: Data(library.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
            name += "-" + digest
        }
        let folder = URL.cachesDirectory.appending(path: Bundle.main.bundleIdentifier ?? "kura", directoryHint: .isDirectory)
        return SnapshotStore(url: folder.appending(path: name + ".json"))
    }

    func read() -> LibrarySnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LibrarySnapshot.self, from: data)
    }

    func write(_ snapshot: LibrarySnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }
}

/// Writes one snapshot at a time, in the order they were asked for.
actor SnapshotWriter {
    func write(_ snapshot: LibrarySnapshot, to store: SnapshotStore) {
        try? store.write(snapshot)
    }
}

enum ThumbnailSize: String, Sendable {
    case grid, preview

    /// The longest side the server makes it, in pixels.
    var pixels: Int { self == .grid ? 256 : 1000 }
}

/// Where a picture's thumbnail can come from: the server's cache folder when the
/// file is already there, else the server.
struct ThumbnailSource: Hashable, Sendable {
    let hash: String
    let files: [URL]
    let remote: URL?
    let pixels: Int

    init?(hash: String, size: ThumbnailSize, folder: URL?, remote: URL?) {
        let onDisk = folder.map { folder in
            hash.allSatisfy(\.isHexDigit)
                ? ["png", "jpg"].map { folder.appending(path: "\(hash)-\(size.pixels).\($0)") } : []
        } ?? []
        guard !onDisk.isEmpty || remote != nil else { return nil }
        self.hash = hash
        files = onDisk
        self.remote = remote
        pixels = size.pixels
    }
}

enum ThumbnailLoader {
    nonisolated(unsafe) private static let memory: NSCache<NSString, CGImageBox> = {
        let cache = NSCache<NSString, CGImageBox>()
        cache.totalCostLimit = 128 << 20
        return cache
    }()

    private final class CGImageBox {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    static func cached(_ source: ThumbnailSource, maxPixel: Int) -> CGImage? {
        memory.object(forKey: key(source, maxPixel))?.image
    }

    /// Reads the file off the calling actor and decodes it at the size it is shown.
    static func load(_ source: ThumbnailSource, maxPixel: Int) async -> CGImage? {
        if let hit = cached(source, maxPixel: maxPixel) { return hit }
        let image: CGImage? = await Task.detached(priority: .userInitiated) {
            for file in source.files {
                if let decoded = Self.decode(CGImageSourceCreateWithURL(file as CFURL, nil), maxPixel: maxPixel) {
                    return decoded
                }
            }
            return nil
        }.value
        let result: CGImage?
        if let image {
            result = image
        } else if let remote = source.remote, let (data, _) = try? await URLSession.shared.data(from: remote) {
            result = await Task.detached { Self.decode(CGImageSourceCreateWithData(data as CFData, nil), maxPixel: maxPixel) }.value
        } else {
            result = nil
        }
        if let result {
            memory.setObject(CGImageBox(result), forKey: key(source, maxPixel), cost: result.bytesPerRow * result.height)
        }
        return result
    }

    private static func key(_ source: ThumbnailSource, _ maxPixel: Int) -> NSString {
        "\(source.hash)@\(maxPixel)" as NSString
    }

    private nonisolated static func decode(_ source: CGImageSource?, maxPixel: Int) -> CGImage? {
        guard let source else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
