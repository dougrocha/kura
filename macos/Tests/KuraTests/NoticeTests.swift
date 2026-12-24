import Foundation
import Testing

@testable import Kura

private func image(_ hash: String) -> KuraImage {
    KuraImage(hash: hash, name: hash, mimeType: "image/png", createdAt: "", tags: [], fileUrl: "/\(hash)", thumbnailUrl: "")
}

private struct Backend: CaptionBackend {
    func file(_ image: KuraImage) async throws -> Data { Data() }
    func setCaption(_ hash: String, source: CaptionSource, text: String, engine: String?) async throws -> KuraImage {
        image(hash)
    }
}

private struct Unreadable: Error {}

@MainActor
struct NoticeTests {
    private func model(wait: Duration) -> LibraryModel {
        let model = LibraryModel(snapshots: nil)
        model.startupWait = wait
        return model
    }

    @Test func copyAddAndDeleteBeforeTheServerStartsSayItIsStarting() async {
        let model = model(wait: .zero)
        #expect(await model.copy(image("a")) == false)
        #expect(model.notice?.text == "Kura is still starting" && model.notice?.kind == .error)
        model.dismissNotice()
        await model.add([.data(Data([1]), fileName: "a.png")])
        #expect(model.notice?.text == "Kura is still starting" && model.pendingAdds == 0)
        model.dismissNotice()
        await model.delete(image("a"))
        #expect(model.notice?.text == "Kura is still starting")
    }

    @Test func aServerThatArrivesWhileACopyWaitsIsUsed() async {
        let model = model(wait: .seconds(5))
        Task { model.attach(KuraClient(baseURL: URL(string: "http://127.0.0.1:1")!)) }
        #expect(await model.copy(image("a")) == false)
        #expect(model.notice?.text == "Couldn't copy a")
    }

    @Test func aScanThatFindsNothingSaysSo() async {
        let queue = CaptionQueue(read: { _ in "  " })
        queue.reconcile([image("a")], backend: Backend())
        queue.scan("a")
        await queue.idle()
        #expect(queue.outcomes["a"]?.words == "No text found")
        queue.scan("a")
        #expect(queue.outcomes["a"] == nil)
    }

    @Test func aScanThatKeepsFailingSaysSoAfterTheLastTry() async {
        let queue = CaptionQueue(read: { _ in throw Unreadable() })
        queue.reconcile([image("a")], backend: Backend())
        queue.scan("a")
        for _ in 0..<CaptionQueue.maxAttempts {
            #expect(queue.outcomes["a"] == nil)
            await queue.idle()
            queue.reconcile([image("a")], backend: Backend())
        }
        await queue.idle()
        #expect(queue.outcomes["a"]?.words == "Couldn't read text")
    }
}
