import Foundation
import Observation

protocol CaptionBackend: Sendable {
    func file(_ image: KuraImage) async throws -> Data
    func setCaption(_ hash: String, source: CaptionSource, text: String, engine: String?) async throws -> KuraImage
}

extension KuraClient: CaptionBackend {}

@MainActor
@Observable
final class CaptionQueue {
    struct Progress: Equatable {
        var done: Int
        var total: Int
    }

    /// How the last scan of an image ended, when it found nothing or failed.
    enum Outcome: Equatable {
        case noText
        case failed

        var words: String { self == .noText ? "No text found" : "Couldn't read text" }
    }

    private(set) var progress: Progress?
    private(set) var outcomes: [String: Outcome] = [:]

    @ObservationIgnored var onWrite: ((KuraImage) -> Void)?

    static let maxAttempts = 3

    @ObservationIgnored private let read: @Sendable (Data) async throws -> String
    @ObservationIgnored private let engine: String
    @ObservationIgnored private var latest: [KuraImage] = []
    @ObservationIgnored private var backend: (any CaptionBackend)?
    @ObservationIgnored private var attempts: [String: Int] = [:]
    private var requested: Set<String> = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var run = 0

    init(
        engine: String = Captioner.engine,
        read: @escaping @Sendable (Data) async throws -> String = { try await Captioner().read($0) }
    ) {
        self.engine = engine
        self.read = read
    }

    func reconcile(_ images: [KuraImage], backend: (any CaptionBackend)?) {
        latest = images
        self.backend = backend
        guard backend != nil else {
            cancel()
            return
        }
        startIfNeeded()
    }

    func scan(_ hash: String) {
        requested.insert(hash)
        attempts[hash] = nil
        outcomes[hash] = nil
        startIfNeeded()
    }

    func isScanning(_ hash: String) -> Bool {
        requested.contains(hash) && progress != nil
    }

    private func startIfNeeded() {
        guard worker == nil, backend != nil, !candidates(skipping: []).isEmpty else { return }
        run += 1
        let id = run
        worker = Task(priority: .utility) { await drain(id) }
    }

    func cancel() {
        run += 1
        worker?.cancel()
        worker = nil
        progress = nil
    }

    func idle() async {
        await worker?.value
    }

    private func candidates(skipping skip: Set<String>) -> [KuraImage] {
        latest.filter {
            requested.contains($0.hash) && attempts[$0.hash, default: 0] < Self.maxAttempts
                && !skip.contains($0.hash)
        }
    }

    private func drain(_ id: Int) async {
        var skip: Set<String> = []
        var done = 0
        defer {
            if run == id {
                progress = nil
                worker = nil
            }
        }
        while !Task.isCancelled, run == id, let backend {
            let todo = candidates(skipping: skip)
            guard let image = todo.first else { return }
            progress = Progress(done: done, total: done + todo.count)
            skip.insert(image.hash)
            done += 1
            do {
                let text = try await read(try await backend.file(image))
                let updated = try await backend.setCaption(image.hash, source: .ocr, text: text, engine: engine)
                requested.remove(image.hash)
                outcomes[image.hash] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .noText : nil
                if let index = latest.firstIndex(where: { $0.hash == updated.hash }) { latest[index] = updated }
                onWrite?(updated)
            } catch {
                if Task.isCancelled { return }
                switch EditFailure(error) {
                case .gone:
                    requested.remove(image.hash)
                    continue
                case .unavailable where error is URLError:
                    return
                default:
                    attempts[image.hash, default: 0] += 1
                    if attempts[image.hash, default: 0] >= Self.maxAttempts { outcomes[image.hash] = .failed }
                }
            }
        }
    }
}
