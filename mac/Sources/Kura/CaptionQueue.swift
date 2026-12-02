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

    private(set) var progress: Progress?

    @ObservationIgnored var onWrite: ((KuraImage) -> Void)?

    static let maxAttempts = 3

    @ObservationIgnored private let read: @Sendable (Data) async throws -> String
    @ObservationIgnored private let engine: String
    @ObservationIgnored private var latest: [KuraImage] = []
    @ObservationIgnored private var backend: (any CaptionBackend)?
    @ObservationIgnored private var attempts: [String: Int] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var run = 0

    init(
        engine: String = Captioner.engine,
        read: @escaping @Sendable (Data) async throws -> String = { try await Captioner().read($0) }
    ) {
        self.engine = engine
        self.read = read
    }

    nonisolated static func needsReading(_ image: KuraImage, engine: String = Captioner.engine) -> Bool {
        guard let caption = image.caption else { return true }
        return caption.source == CaptionSource.ocr.rawValue && caption.engine != engine
    }

    func reconcile(_ images: [KuraImage], backend: (any CaptionBackend)?) {
        latest = images
        self.backend = backend
        guard backend != nil else {
            cancel()
            return
        }
        if worker == nil {
            guard !candidates(skipping: []).isEmpty else { return }
            run += 1
            let id = run
            worker = Task(priority: .utility) { await drain(id) }
        }
    }

    func forget(_ hash: String) {
        attempts[hash] = nil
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
            Self.needsReading($0, engine: engine) && attempts[$0.hash, default: 0] < Self.maxAttempts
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
                if Self.needsReading(updated, engine: engine) { attempts[image.hash, default: 0] += 1 }
                if let index = latest.firstIndex(where: { $0.hash == updated.hash }) { latest[index] = updated }
                onWrite?(updated)
            } catch {
                if Task.isCancelled { return }
                switch EditFailure(error) {
                case .gone:
                    continue
                case .unavailable where error is URLError:
                    return
                default:
                    attempts[image.hash, default: 0] += 1
                }
            }
        }
    }
}
