import Foundation
import Testing

@testable import Kura

@MainActor
struct ImageActionTests {
    private func image(_ index: Int, caption: KuraCaption? = nil) -> KuraImage {
        KuraImage(
            hash: String(repeating: String(index), count: 64), name: "cat \(index)", mimeType: "image/png",
            createdAt: "2026-01-01T00:00:00Z", tags: [], fileUrl: "/images/\(index)/file",
            thumbnailUrl: "/images/\(index)/thumbnail", caption: caption)
    }

    private func model() throws -> LibraryModel {
        let store = SnapshotStore(url: FileManager.default.temporaryDirectory.appending(path: "kura-\(UUID())/library.json"))
        try store.write(LibrarySnapshot(images: [image(1), image(2)], thumbnails: nil))
        return LibraryModel(snapshots: store)
    }

    @Test func aMenuCommandGoesToTheSelectedImageOnce() throws {
        let library = try model()
        library.selection = image(2).id
        library.request(.addTag)
        var performed: [String] = []
        library.fulfillRequest(.addTag, for: image(1)) { performed.append("other image") }
        library.fulfillRequest(.scan, for: image(2)) { performed.append("other kind") }
        #expect(performed.isEmpty && library.pendingAction != nil, "a mismatch must leave the request waiting")
        library.fulfillRequest(.addTag, for: image(2)) { performed.append("add tag") }
        library.fulfillRequest(.addTag, for: image(2)) { performed.append("add tag again") }
        #expect(performed == ["add tag"])
        #expect(library.pendingAction == nil)
    }

    @Test func aNewerMenuCommandReplacesAnUnfulfilledOne() throws {
        let library = try model()
        library.selection = image(1).id
        library.request(.addTag)
        library.selection = image(2).id
        library.request(.scan)
        var performed: [String] = []
        library.fulfillRequest(.addTag, for: image(1)) { performed.append("stale") }
        library.fulfillRequest(.scan, for: image(2)) { performed.append("scan") }
        #expect(performed == ["scan"])
    }

    @Test func aMenuCommandWithNothingSelectedDoesNothing() throws {
        let library = try model()
        library.selection = nil
        library.request(.scan)
        #expect(library.pendingAction == nil)
    }

    @Test func scanSaysWhatItWillDoToTheText() {
        #expect(image(1).scanTitle == "Scan for Text")
        #expect(image(1, caption: KuraCaption(text: "hi", source: "ocr", engine: nil)).scanTitle == "Scan Again")
        #expect(image(1, caption: KuraCaption(text: "hi", source: "manual", engine: nil)).scanTitle == "Replace with Scan…")
    }
}
