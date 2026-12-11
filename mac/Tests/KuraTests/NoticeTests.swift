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
    private func model(wait: Duration = .milliseconds(60)) -> LibraryModel {
        let model = LibraryModel(snapshots: nil)
        model.startupWait = wait
        return model
    }

    @Test func aNoticeLastsTwoSecondsFourForErrorsAndUndoAndProgressStays() {
        #expect(Notice(text: "Copied a").seconds == 2)
        #expect(Notice(text: "Couldn't copy a", kind: .error).seconds == 4)
        #expect(Notice(text: "Removed x", actionTitle: "Undo").seconds == 4)
        #expect(Notice(text: "Adding 3…", kind: .progress).seconds == nil)
    }

    @Test func copyWaitsForTheServerThenSaysItIsStarting() async {
        let model = model()
        let started = ContinuousClock.now
        #expect(await model.copy(image("a")) == false)
        #expect(ContinuousClock.now - started >= .milliseconds(50))
        #expect(model.notice?.text == "Kura is still starting")
        #expect(model.notice?.kind == .error)
    }

    @Test func addAndDeleteWaitForTheServerToo() async {
        let model = model()
        await model.add([.data(Data([1]), fileName: "a.png")])
        #expect(model.notice?.text == "Kura is still starting")
        #expect(model.pendingAdds == 0)
        model.dismissNotice()
        #expect(model.notice == nil)
        await model.delete(image("a"))
        #expect(model.notice?.text == "Kura is still starting")
    }

    @Test func aServerThatArrivesInTimeIsUsed() async {
        let model = model(wait: .seconds(5))
        let copy = Task { await model.copy(image("a")) }
        try? await Task.sleep(for: .milliseconds(120))
        model.attach(KuraClient(baseURL: URL(string: "http://127.0.0.1:1")!))
        #expect(await copy.value == false)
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
