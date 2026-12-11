#if os(macOS)
import AppKit
#endif
import Foundation
import UniformTypeIdentifiers
import Observation

@MainActor
@Observable
final class LibraryModel {
    private(set) var client: KuraClient?
    private(set) var images: [KuraImage] = []
    private(set) var error: String?
    private(set) var isLive = false
    var selection: KuraImage.ID?
    var searchText = "" {
        didSet { refreshVisible() }
    }
    private(set) var visibleImages: [KuraImage] = []
    private(set) var snippets: [KuraImage.ID: Snippet] = [:]
    private(set) var searchError: String?
    var isSearching = false
    private(set) var searchRequests = 0
    private(set) var addRequests = 0
    private(set) var renameRequests = 0
    private(set) var deleteRequests = 0
    let captions = CaptionQueue()
    private(set) var pendingAdds = 0
    private(set) var notice: String?
    private(set) var config: KuraConfig?
    private(set) var configError: String?
    private(set) var serverStartedAt: Date?
    private(set) var sync = SyncStatus.unknown
    private(set) var isRefreshing = false

    #if os(macOS)
    @ObservationIgnored private let server = ServerProcess()
    #else
    @ObservationIgnored private let server = EmbeddedServer()
    #endif
    @ObservationIgnored private var copyGeneration = 0
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var hitOrder: [String]?
    @ObservationIgnored private var index: [String: Int] = [:]
    @ObservationIgnored let usage = Usage()
    @ObservationIgnored private lazy var searches = SearchRunner { [weak self] result in
        self?.finishSearch(result)
    }
    @ObservationIgnored private lazy var reloader = Coalescer { [weak self] in
        await self?.load()
    }

    init() {
        captions.onWrite = { [weak self] image in self?.patch(image, search: false) }
        #if os(macOS)
        server.onUnexpectedExit = { [weak self] message in
            self?.client = nil
            self?.serverStartedAt = nil
            self?.sync = .unknown
            self?.isLive = false
            self?.error = message
        }
        #endif
    }

    var selected: KuraImage? {
        visibleImages.first { $0.id == selection }
    }

    func image(hash: String) -> KuraImage? {
        index[hash].map { images[$0] }
    }

    func image(in ids: Set<KuraImage.ID>) -> KuraImage? {
        visibleImages.first { ids.contains($0.id) }
    }

    private func refreshVisible() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            searches.cancel()
            hitOrder = nil
            snippets = [:]
            searchError = nil
        } else if let client {
            searches.start(query) { try await client.search($0) }
        }
        rebuildVisible()
    }

    private func finishSearch(_ result: Result<SearchResponse, Error>) {
        switch result {
        case .success(let response):
            hitOrder = response.hits.map(\.hash)
            snippets = response.snippets
            searchError = nil
            rebuildVisible()
        case .failure(let error):
            searchError = (error as? KuraError)?.code == "no_route"
                ? "This server is too old to search. Update Kura." : error.localizedDescription
        }
    }

    private func rebuildVisible() {
        if let hitOrder {
            visibleImages = hitOrder.compactMap(image(hash:))
        } else {
            visibleImages = images
        }
        selection = Self.selection(keeping: selection, in: visibleImages)
    }

    nonisolated static func selection(keeping id: KuraImage.ID?, in visible: [KuraImage]) -> KuraImage.ID? {
        if let id, visible.contains(where: { $0.id == id }) { return id }
        return visible.first?.id
    }

    nonisolated static func neighbor(of id: KuraImage.ID, in visible: [KuraImage]) -> KuraImage.ID? {
        guard let position = visible.firstIndex(where: { $0.id == id }) else { return nil }
        if visible.indices.contains(position + 1) { return visible[position + 1].id }
        return position > 0 ? visible[position - 1].id : nil
    }

    func focusSearch() {
        searchRequests += 1
    }

    @discardableResult
    func copy(_ image: KuraImage? = nil) async -> Bool {
        await copy(image, failed: {})
    }

    #if os(macOS)
    @discardableResult
    func copy(_ image: KuraImage? = nil, restoring snapshot: Pasteboard.Snapshot) async -> Bool {
        await copy(image) { Pasteboard.restore(snapshot) }
    }
    #endif

    private func copy(_ image: KuraImage?, failed: () -> Void) async -> Bool {
        guard let client, let image = image ?? selected else { return false }
        copyGeneration += 1
        let generation = copyGeneration
        do {
            let data = try await client.file(image)
            guard generation == copyGeneration else { return false }
            try Pasteboard.write(data, of: image)
            usage.record(image.hash)
            show("Copied \(image.name)")
            return true
        } catch {
            failed()
            if generation == copyGeneration { show("Couldn't copy: \(error.localizedDescription)") }
            return false
        }
    }

    func requestAdd() {
        addRequests += 1
    }

    func requestRename() {
        renameRequests += 1
    }

    func requestDelete() {
        deleteRequests += 1
    }

    func rename(_ image: KuraImage, to name: String) async -> EditFailure? {
        await edit { try await $0.rename(image.hash, to: name) }
    }

    func addTag(_ image: KuraImage, _ tag: String) async -> EditFailure? {
        await edit { try await $0.addTag(image.hash, tag) }
    }

    func removeTag(_ image: KuraImage, _ tag: String) async -> EditFailure? {
        await edit { try await $0.removeTag(image.hash, tag) }
    }

    func setCaption(_ image: KuraImage, to text: String) async -> EditFailure? {
        await edit { try await $0.setCaption(image.hash, source: .manual, text: text) }
    }

    func dragItem(_ image: KuraImage) -> NSItemProvider {
        let type = image.mimeType.flatMap { UTType(mimeType: $0) } ?? .image
        let provider = NSItemProvider()
        provider.suggestedName = type.preferredFilenameExtension.map { "\(image.name).\($0)" } ?? image.name
        let client = client
        provider.registerDataRepresentation(for: type, visibility: .all) { done in
            nonisolated(unsafe) let done = done
            Task {
                guard let client else { return done(nil, URLError(.cannotConnectToHost)) }
                do { done(try await client.file(image), nil) } catch { done(nil, error) }
            }
            return nil
        }
        return provider
    }

    func scanForText(_ image: KuraImage) async -> EditFailure? {
        if image.caption?.isManual == true,
            let failure = await edit({ try await $0.clearCaption(image.hash, source: .manual) })
        {
            return failure
        }
        captions.scan(image.hash)
        return nil
    }

    func removeText(_ image: KuraImage) async -> EditFailure? {
        await setCaption(image, to: "")
    }

    private func edit(_ operation: (KuraClient) async throws -> KuraImage) async -> EditFailure? {
        guard let client else { return .unavailable("Kura isn't connected.") }
        do {
            patch(try await operation(client))
            return nil
        } catch {
            let failure = EditFailure(error)
            guard failure != .gone else {
                await imageGone()
                return nil
            }
            return failure
        }
    }

    private func imageGone() async {
        show("That image was already deleted")
        await load()
    }

    private func patch(_ image: KuraImage, search: Bool = true) {
        guard let position = index[image.hash] else { return }
        images[position] = image
        if search { refreshVisible() } else { rebuildVisible() }
    }

    func delete(_ image: KuraImage) async {
        guard let client else { return }
        let wasSelected = selection == image.id
        if wasSelected { selection = Self.neighbor(of: image.id, in: visibleImages) }
        do {
            try await client.delete(image.hash)
            show("Deleted \(image.name)")
        } catch {
            let failure = EditFailure(error)
            guard failure == .gone else {
                if wasSelected { selection = image.id }
                show("Couldn't delete \(image.name): \(failure.message())")
                return
            }
            show("\(image.name) was already deleted")
        }
        replaceImages(images.filter { $0.hash != image.hash })
        rebuildVisible()
    }

    func pickBestMatch() async {
        await searches.settled()
        if let first = visibleImages.first { selection = first.id }
        await pick()
    }

    func add(_ items: [NewImage]) async {
        guard let client, !items.isEmpty else { return }
        pendingAdds += items.count
        var summary = AddSummary()
        var last: KuraImage?
        for item in items {
            do {
                let added = try await client.add(item)
                if added.created {
                    summary.added.append(added.image.name)
                } else {
                    summary.existing.append(added.image.name)
                }
                last = added.image
            } catch {
                summary.failed.append((item.label, error.localizedDescription))
            }
            pendingAdds -= 1
        }
        await load()
        await searches.settled()
        if let last {
            if !visibleImages.contains(where: { $0.id == last.id }) { searchText = "" }
            selection = last.id
        }
        show(summary.message)
    }

    func pick(_ image: KuraImage? = nil) async {
        #if os(macOS)
        if await copy(image), config?.closeAfterCopy ?? true {
            NSApp.hide(nil)
        }
        #else
        await copy(image)
        #endif
    }

    private func show(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { notice = nil }
        }
    }

    var isStarting: Bool { client == nil && error == nil }

    func run() async {
        await connect()
        await follow()
    }

    func retry() async {
        error = nil
        if client == nil { await connect() } else { await load() }
    }

    func shutdown() {
        #if os(macOS)
        server.stop()
        #endif
    }

    private func connect() async {
        let environment = ProcessInfo.processInfo.environment
        do {
            if let raw = environment["KURA_URL"], let url = URL(string: raw) {
                client = KuraClient(baseURL: url)
                sync = .off("Kura is connected to a server it didn't start.")
            } else {
                let library = environment["KURA_LIBRARY"].flatMap { $0.isEmpty ? nil : $0 }
                let started = try await server.start(library: library, sync: true)
                client = KuraClient(baseURL: started.url)
                serverStartedAt = .now
                sync = started.sync
            }
            await load()
            await refreshConfig()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func refresh() async {
        guard case .control(let address) = sync, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await Task { _ = try? await SyncControl(address: address).syncNow() }.value
    }

    func refreshConfig() async {
        guard let client, serverStartedAt != nil else { return }
        config = try? await client.config()
    }

    func setConfig(_ key: String, to value: String?) async {
        guard let client else { return }
        do {
            config = try await client.setConfig(key, to: value)
            configError = nil
            if key == "library" { await restartServer() }
        } catch {
            configError = error.localizedDescription
        }
    }

    func restartServer() async {
        guard serverStartedAt != nil || error != nil else { return }
        #if os(macOS)
        server.stop()
        #endif
        client = nil
        serverStartedAt = nil
        sync = .unknown
        isLive = false
        error = nil
        replaceImages([])
        captions.cancel()
        refreshVisible()
        await connect()
    }

    private func replaceImages(_ new: [KuraImage]) {
        images = new
        index = Dictionary(new.enumerated().map { ($1.hash, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func load() async {
        guard let client else { return }
        do {
            replaceImages(try await client.images())
            error = nil
            refreshVisible()
            captions.reconcile(images, backend: client)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func follow() async {
        while !Task.isCancelled {
            if let client {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(from: client.url("/events"))
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw URLError(.badServerResponse)
                    }
                    isLive = true
                    await load()
                    for try await line in bytes.lines where line.hasPrefix("event:") {
                        reloader.poke()
                    }
                } catch {
                }
                isLive = false
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
