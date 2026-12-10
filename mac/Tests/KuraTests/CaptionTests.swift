import AppKit
import Foundation
import ImageIO
import Synchronization
import Testing

@testable import Kura

private func image(_ hash: String, caption: KuraCaption? = nil) -> KuraImage {
    KuraImage(
        hash: hash, name: hash, mimeType: "image/png", createdAt: "", tags: [], fileUrl: "/\(hash)",
        thumbnailUrl: "", caption: caption)
}

private func ocr(_ text: String = "x", engine: String = Captioner.engine) -> KuraCaption {
    KuraCaption(text: text, source: "ocr", engine: engine)
}

private func manual(_ text: String = "x") -> KuraCaption {
    KuraCaption(text: text, source: "manual", engine: nil)
}

struct NeedsReadingTests {
    @Test func truthTable() {
        let engine = "vision:2"
        func needs(_ caption: KuraCaption?) -> Bool {
            CaptionQueue.needsReading(image("a", caption: caption), engine: engine)
        }
        #expect(needs(nil))
        #expect(needs(ocr("text", engine: "vision:0")))
        #expect(needs(ocr("", engine: "vision:0")))
        #expect(!needs(ocr("text", engine: engine)))
        #expect(!needs(ocr("", engine: engine)))
        #expect(!needs(manual("text")))
        #expect(!needs(manual("")))
    }
}

private actor FakeBackend: CaptionBackend {
    struct Write: Equatable {
        let hash: String
        let source: CaptionSource
        let text: String
        let engine: String?
    }

    private(set) var writes: [Write] = []
    private(set) var fileCalls: [String] = []
    var unreachable: Set<String> = []
    var forgetful = false

    func set(unreachable: Set<String> = [], forgetful: Bool = false) {
        self.unreachable = unreachable
        self.forgetful = forgetful
    }

    func file(_ image: KuraImage) async throws -> Data {
        fileCalls.append(image.hash)
        if unreachable.contains(image.hash) { throw URLError(.cannotConnectToHost) }
        return Data(image.hash.utf8)
    }

    func setCaption(_ hash: String, source: CaptionSource, text: String, engine: String?) async throws -> KuraImage {
        writes.append(Write(hash: hash, source: source, text: text, engine: engine))
        return image(hash, caption: forgetful ? nil : KuraCaption(text: text, source: source.rawValue, engine: engine))
    }
}

@MainActor
struct CaptionQueueTests {
    private func queue() -> CaptionQueue {
        CaptionQueue(read: { data in "text of \(String(decoding: data, as: UTF8.self))" })
    }

    @Test func anUnreachableServerStopsThePassAndTheNextReloadResumes() async {
        let backend = FakeBackend()
        await backend.set(unreachable: ["a"])
        let queue = queue()
        let images = [image("a"), image("b")]
        queue.reconcile(images, backend: backend)
        await queue.idle()
        #expect(await backend.writes.isEmpty)
        #expect(await backend.fileCalls == ["a"])
        await backend.set()
        queue.reconcile(images, backend: backend)
        await queue.idle()
        #expect(await backend.writes.map(\.hash) == ["a", "b"])
    }

    @Test func aServerThatForgetsWhatWasWrittenDoesNotLoopForever() async {
        let backend = FakeBackend()
        await backend.set(forgetful: true)
        let queue = queue()
        for _ in 0..<6 {
            queue.reconcile([image("a")], backend: backend)
            await queue.idle()
        }
        #expect(await backend.writes.count == CaptionQueue.maxAttempts)
    }
}

struct CaptionerTests {
    private func line(_ text: String, x: Double, y: Double) -> Captioner.Line {
        Captioner.Line(text: text, box: CGRect(x: x, y: y, width: 0.2, height: 0.1))
    }

    @Test func linesReadTopToBottomThenLeftToRight() {
        let lines = [
            line("C", x: 0.3, y: 0.5), line("B", x: 0.6, y: 0.81), line("D", x: 0.3, y: 0.1), line("A", x: 0.1, y: 0.8),
        ]
        #expect(Captioner.ordered(lines) == ["A", "B", "C", "D"])
        #expect(Captioner.ordered([]) == [])
    }

    @MainActor
    private static func png(width: Int, height: Int, text: String?) -> Data {
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            if let text {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 110, weight: .heavy), .foregroundColor: NSColor.black,
                ]
                NSAttributedString(string: text, attributes: attributes).draw(at: NSPoint(x: 30, y: 40))
            }
            return true
        }
        let tiff = image.tiffRepresentation!
        return NSBitmapImageRep(data: tiff)!.representation(using: .png, properties: [:])!
    }

    /// A recognizer that answers each frame in turn from `answers`, so Kura's frame
    /// and dedup logic runs without loading Vision's model.
    private static func fake(_ answers: [[String]]) -> Captioner {
        let next = Mutex(0)
        return Captioner { _ in
            let index = next.withLock { n in defer { n += 1 }; return n }
            return index < answers.count ? answers[index] : []
        }
    }

    @MainActor static func gif(_ frames: [String?]) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, frames.count, nil)!
        for text in frames {
            let png = png(width: 900, height: 220, text: text)
            let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(png as CFData, nil)!, 0, nil)!
            CGImageDestinationAddImage(destination, image, nil)
        }
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    @Test @MainActor func animationsAreReadAtTheirFirstMiddleAndLastFrames() async throws {
        let five = try await Self.fake([["one"], ["two"], ["three"], ["four"]]).read(Self.gif([nil, nil, nil, nil, nil]))
        #expect(five == "one\ntwo\nthree")
        let still = try await Self.fake([["one"], ["two"]]).read(Self.png(width: 300, height: 100, text: nil))
        #expect(still == "one")
    }
}
