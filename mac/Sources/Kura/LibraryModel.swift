#if os(macOS)
import AppKit
#endif
import Foundation
import UniformTypeIdentifiers
import Observation

struct CopyStamp: Equatable, Hashable {
    let hash: String
    let at: Date
}

struct ImageAction: Equatable {
    enum Kind { case addTag, scan }

    let hash: String
    let kind: Kind
    let id = UUID()
}

@MainActor
@Observable
final class LibraryModel {
    private(set) var client: KuraClient?
    private(set) var images: [KuraImage] = []
    private(set) var error: String?
    var selection: KuraImage.ID?
    var searchText = "" {
        didSet { refreshVisible() }
    }
    private(set) var visibleImages: [KuraImage] = []
    private(set) var snippets: [KuraImage.ID: Snippet] = [:]
    private(set) var searchError: String?
    var isSearching = false
    var isEditing = false
    private(set) var searchRequests = 0
    private(set) var addRequests = 0
    private(set) var renameRequests = 0
    private(set) var deleteRequests = 0
    private(set) var pendingAction: ImageAction?
    let captions = CaptionQueue()
    private(set) var pendingAdds = 0
    private var posted: Notice?
    private(set) var config: KuraConfig?
    private(set) var configError: String?
    var serverStartedAt: Date?
    private(set) var sync = SyncStatus.unknown
    private(set) var isRefreshing = false
    private(set) var thumbnailFolder: URL?
    private(set) var facts: [String: ImageFacts] = [:]
    private(set) var unreadable: Set<String> = []
    @ObservationIgnored private var learning: Task<Void, Never>?
    private(set) var hasLibrary = false
    private(set) var lastCopy: CopyStamp?

    #if os(macOS)
    @ObservationIgnored private let server = ServerProcess()
    #else
    @ObservationIgnored private let server = EmbeddedServer()
    #endif
    @ObservationIgnored private var copyGeneration = 0
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var noticeCount = 0
    @ObservationIgnored var startupWait = Duration.seconds(5)
    @ObservationIgnored private var hitOrder: [String]?
    @ObservationIgnored private var index: [String: Int] = [:]
    @ObservationIgnored let usage = Usage()
    @ObservationIgnored private let snapshots: SnapshotStore?
    @ObservationIgnored private let snapshotWriter = SnapshotWriter()
    @ObservationIgnored private var started = false
    @ObservationIgnored private lazy var searches = SearchRunner { [weak self] result in
        self?.finishSearch(result)
    }
    @ObservationIgnored private lazy var reloader = Coalescer { [weak self] in
        await self?.load()
    }

    init(snapshots: SnapshotStore? = .standard) {
        self.snapshots = snapshots
        if let saved = snapshots?.read() {
            replaceImages(saved.images)
            visibleImages = saved.images
            selection = saved.images.first?.id
            thumbnailFolder = saved.thumbnails
            facts = saved.facts ?? [:]
            hasLibrary = true
        }
        captions.onWrite = { [weak self] image in self?.patch(image, search: false) }
        #if os(macOS)
        server.onUnexpectedExit = { [weak self] message in
            self?.client = nil
            self?.serverStartedAt = nil
            self?.sync = .unknown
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

    func retrySearch() { refreshVisible() }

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
            hitOrder = nil
            snippets = [:]
            rebuildVisible()
        }
    }

    private func rebuildVisible() {
        if let hitOrder {
            visibleImages = hitOrder.compactMap(image(hash:))
        } else if client == nil || searchError != nil, !searchText.isEmpty {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            visibleImages = images.filter { image in
                image.name.localizedStandardContains(query) || image.tags.contains { $0.localizedStandardContains(query) }
            }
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
        guard let image = image ?? selected else { return false }
        guard let client = await ready() else {
            failed()
            return false
        }
        copyGeneration += 1
        let generation = copyGeneration
        do {
            let data = try await client.file(image)
            guard generation == copyGeneration else { return false }
            try Pasteboard.write(data, of: image)
            usage.record(image.hash)
            show("Copied \(image.name)")
            lastCopy = CopyStamp(hash: image.hash, at: Date())
            return true
        } catch {
            failed()
            if generation == copyGeneration { show("Couldn't copy \(image.name)", .error) }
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

    func request(_ kind: ImageAction.Kind) {
        pendingAction = selected.map { ImageAction(hash: $0.hash, kind: kind) }
    }

    func fulfillRequest(_ kind: ImageAction.Kind, for image: KuraImage, perform action: () -> Void) {
        guard let pendingAction, pendingAction.hash == image.hash, pendingAction.kind == kind else { return }
        self.pendingAction = nil
        action()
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
        guard let client = await ready() else { return }
        let wasSelected = selection == image.id
        if wasSelected { selection = Self.neighbor(of: image.id, in: visibleImages) }
        do {
            try await client.delete(image.hash)
            show("Deleted \(image.name)")
        } catch {
            let failure = EditFailure(error)
            guard failure == .gone else {
                if wasSelected { selection = image.id }
                show("Couldn't delete \(image.name)", .error)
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
        guard !items.isEmpty, let client = await ready() else { return }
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
        show(summary.message, summary.failed.isEmpty ? .done : .error)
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

    var notice: Notice? {
        if pendingAdds > 0 { return Notice(text: "Adding \(pendingAdds)…", kind: .progress) }
        if let posted { return posted }
        guard error != nil, !images.isEmpty else { return nil }
        return Notice(text: "Can't reach Kura", kind: .error, actionTitle: "Try Again") { [weak self] in
            Task { await self?.retry() }
        }
    }

    func show(
        _ text: String, _ kind: Notice.Kind = .done, actionTitle: String? = nil, action: (@MainActor () -> Void)? = nil
    ) {
        noticeCount += 1
        let notice = Notice(text: text, kind: kind, stamp: noticeCount, actionTitle: actionTitle, action: action)
        posted = notice
        noticeTask?.cancel()
        guard let seconds = notice.seconds else { return }
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { posted = nil }
        }
    }

    func dismissNotice() {
        noticeTask?.cancel()
        posted = nil
    }

    func ready() async -> KuraClient? {
        let deadline = ContinuousClock.now + startupWait
        while client == nil, error == nil, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let client { return client }
        if error == nil {
            show("Kura is still starting", .error)
        } else {
            show("Can't reach Kura", .error, actionTitle: "Try Again") { [weak self] in Task { await self?.retry() } }
        }
        return nil
    }

    func attach(_ client: KuraClient) {
        self.client = client
    }

    var cantOpen: Bool { error != nil && images.isEmpty }

    var isStarting: Bool { client == nil && error == nil }

    var isOpening: Bool { isStarting && !hasLibrary }

    func thumbnail(_ image: KuraImage, size: ThumbnailSize) -> ThumbnailSource? {
        ThumbnailSource(
            hash: image.hash, size: size, folder: thumbnailFolder,
            remote: client?.thumbnailURL(image, size: size.rawValue))
    }

    func run() async {
        guard !started else { return }
        started = true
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
                attach(KuraClient(baseURL: url))
                sync = .off("Kura is connected to a server it didn't start.")
            } else {
                let library = environment["KURA_LIBRARY"].flatMap { $0.isEmpty ? nil : $0 }
                let started = try await server.start(library: library, sync: true)
                attach(KuraClient(baseURL: started.url))
                serverStartedAt = .now
                sync = started.sync
            }
            refreshVisible()
            Task {
                try? await Task.sleep(for: .seconds(1))
                await refreshConfig()
            }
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
        if let config {
            let folder = URL(filePath: config.thumbnailFolder, directoryHint: .isDirectory)
            if folder != thumbnailFolder {
                thumbnailFolder = folder
                saveSnapshot()
            }
        }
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
        error = nil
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
            hasLibrary = true
            refreshVisible()
            saveSnapshot()
            captions.reconcile(images, backend: client)
            learnFacts()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func facts(for image: KuraImage) async -> ImageFacts? {
        if let known = facts[image.hash] { return known }
        guard let client, let data = try? await client.file(image) else { return nil }
        guard let found = await Task.detached(priority: .userInitiated, operation: { ImageFacts.read(data) }).value else { return nil }
        facts[image.hash] = found
        return found
    }

    func shape(of image: KuraImage) -> CGFloat? {
        if let size = facts[image.hash]?.size { return size.width / max(size.height, 1) }
        return unreadable.contains(image.hash) ? 1 : nil
    }

    private func learnFacts() {
        learning?.cancel()
        let missing = images.filter { facts[$0.hash] == nil }
        guard !missing.isEmpty, let client else { return }
        learning = Task { [weak self] in
            for start in stride(from: 0, to: missing.count, by: 8) {
                let found = await withTaskGroup(of: (String, ImageFacts?).self) { group in
                    for image in missing[start..<min(start + 8, missing.count)] {
                        group.addTask { (image.hash, (try? await client.file(image)).flatMap(ImageFacts.read)) }
                    }
                    var found: [(hash: String, facts: ImageFacts?)] = []
                    for await one in group { found.append(one) }
                    return found
                }
                guard let self, !Task.isCancelled else { return }
                for (hash, facts) in found {
                    if let facts { self.facts[hash] = facts } else { unreadable.insert(hash) }
                }
            }
            self?.saveSnapshot()
        }
    }

    private func saveSnapshot() {
        guard let snapshots else { return }
        let hashes = Set(images.map(\.hash))
        let snapshot = LibrarySnapshot(images: images, thumbnails: thumbnailFolder, facts: facts.filter { hashes.contains($0.key) })
        let writer = snapshotWriter
        Task.detached(priority: .utility) { await writer.write(snapshot, to: snapshots) }
    }

    private func follow() async {
        while !Task.isCancelled {
            if let client {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(from: client.url("/events"))
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw URLError(.badServerResponse)
                    }
                    await load()
                    for try await line in bytes.lines where line.hasPrefix("event:") {
                        reloader.poke()
                    }
                } catch {
                }
            }
            try? await Task.sleep(for: client == nil && error == nil ? .milliseconds(200) : .seconds(2))
        }
    }
}
