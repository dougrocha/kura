import UIKit
import UniformTypeIdentifiers

@MainActor
enum Pasteboard {
    static func write(_ data: Data, of image: KuraImage) throws {
        let type = image.mimeType.flatMap { UTType(mimeType: $0) } ?? .image
        UIPasteboard.general.setData(data, forPasteboardType: type.identifier)
    }

    static func copy(_ text: String) {
        UIPasteboard.general.string = text
    }
}
