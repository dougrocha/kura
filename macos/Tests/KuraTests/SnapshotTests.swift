import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import Kura

@MainActor
struct SnapshotTests {
    private func store() -> SnapshotStore {
        SnapshotStore(url: FileManager.default.temporaryDirectory.appending(path: "kura-\(UUID())/library.json"))
    }

    private func image(_ index: Int) -> KuraImage {
        KuraImage(
            hash: String(repeating: String(index), count: 64), name: "cat \(index)", mimeType: "image/png",
            createdAt: "2026-01-01T00:00:00Z", tags: ["a"], fileUrl: "/images/\(index)/file",
            thumbnailUrl: "/images/\(index)/thumbnail",
            caption: KuraCaption(text: "hello", source: "ocr", engine: nil))
    }

    @Test func aSnapshotReadsBackAsWritten() throws {
        let store = store()
        let snapshot = LibrarySnapshot(images: [image(1), image(2)], thumbnails: URL(filePath: "/tmp/cache"))
        try store.write(snapshot)
        #expect(store.read() == snapshot)
    }

    @Test func aMissingOrBrokenSnapshotReadsAsNothing() throws {
        let store = store()
        #expect(store.read() == nil)
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: store.url)
        #expect(store.read() == nil)
    }

    @Test func aModelWithASnapshotHasImagesBeforeTheServerStarts() throws {
        let store = store()
        try store.write(LibrarySnapshot(images: [image(1), image(2)], thumbnails: nil))
        let model = LibraryModel(snapshots: store)
        #expect(model.client == nil)
        #expect(model.visibleImages.map(\.name) == ["cat 1", "cat 2"])
        #expect(model.image(hash: image(2).hash) != nil)
        #expect(model.isStarting)
        #expect(!model.isOpening)
    }

    @Test func aModelWithoutASnapshotWaitsForTheServer() {
        let model = LibraryModel(snapshots: store())
        #expect(model.visibleImages.isEmpty)
        #expect(model.isOpening)
    }

    @Test func aLibraryIsOpeningUntilItsImagesArriveAndOnlyThenEmpty() async throws {
        let server = FileManager.default.temporaryDirectory.appending(path: "kura-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: server, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: server) }
        let model = LibraryModel(snapshots: store())
        let launcher = ImagesPage(library: model)
        #expect(launcher.emptyTitle == "Opening library…")

        model.attach(KuraClient(baseURL: server))
        #expect(model.isOpening && !model.cantOpen)
        #expect(launcher.emptyTitle == "Opening library…")

        await model.load()
        #expect(model.cantOpen && !model.isOpening)
        #expect(launcher.emptyTitle == "Can't Open Library")

        try Data("[]".utf8).write(to: server.appending(path: "images"))
        await model.retry()
        #expect(!model.cantOpen && !model.isOpening)
        #expect(launcher.emptyTitle == "No Images Yet")
    }

    @Test func aThumbnailReadsFromDiskAtTheSizeAsked() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "kura-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let hash = String(repeating: "ab", count: 32)
        let file = folder.appending(path: "\(hash)-256.png")
        let context = CGContext(
            data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))

        let source = try #require(ThumbnailSource(hash: hash, size: .grid, folder: folder, remote: nil))
        let loaded = try #require(await ThumbnailLoader.load(source, maxPixel: 50))
        #expect(max(loaded.width, loaded.height) == 50)
    }

    @Test func aThumbnailNeedsAFolderOrAServer() {
        #expect(ThumbnailSource(hash: "ab", size: .grid, folder: nil, remote: nil) == nil)
        #expect(ThumbnailSource(hash: "../x", size: .grid, folder: URL(filePath: "/c"), remote: nil) == nil)
    }
}
