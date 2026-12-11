import AppKit
import Observation

@MainActor
@Observable
final class ImagesPage: LauncherPage {
    static let limit = 60
    static let copyShortcut = LauncherShortcut.command("c")
    /// Not ⌘O, which is Add Images in the app.
    static let showShortcut = LauncherShortcut.command("o", shift: true)
    /// Every key Quick Pick answers to over its images.
    static let shortcuts: [LauncherShortcut] = [.primary, .secondary, .actions, copyShortcut, showShortcut]

    let title = "Images"
    let placeholder = "Search Images"
    let layout = LauncherLayout.grid(columns: 5)
    var emptyTitle: String { query.isEmpty ? "No Images Yet" : "No Matches" }

    var query = "" {
        didSet { refresh() }
    }
    private var hits: [String]?
    private var snippets: [String: Snippet] = [:]

    @ObservationIgnored let library: LibraryModel
    @ObservationIgnored private lazy var searches = SearchRunner { [weak self] result in
        guard let self, case .success(let response) = result else { return }
        hits = response.hits.map(\.hash)
        snippets = response.snippets
    }

    init(library: LibraryModel) {
        self.library = library
    }

    var items: [LauncherItem] {
        let images = hits.map { Array($0.lazy.compactMap(library.image(hash:)).prefix(Self.limit)) }
            ?? Array(Usage.ordered(library.images, by: library.usage.entries).prefix(Self.limit))
        return images.map { image in
            LauncherItem(
                id: image.hash, title: image.name, subtitle: image.subtitle(snippets[image.id]),
                image: library.thumbnail(image, size: .grid), animated: image.showsGIFBadge)
        }
    }

    func reset() {
        query = ""
    }

    private func refresh() {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            searches.cancel()
            hits = nil
            snippets = [:]
        } else if let client = library.client {
            searches.start(query) { try await client.search($0) }
        }
    }

    func actions(for item: LauncherItem) -> [LauncherAction] {
        guard let image = library.image(hash: item.id) else { return [] }
        return [
            LauncherAction(title: "Paste", systemImage: "doc.on.clipboard") {
                try await self.copy(image)
                return .close(then: { Paster.paste() })
            },
            LauncherAction(title: "Copy", systemImage: "doc.on.doc", shortcut: Self.copyShortcut) {
                try await self.copy(image)
                return .close()
            },
            LauncherAction(title: "Show in Kura", systemImage: "macwindow", shortcut: Self.showShortcut) {
                self.library.searchText = ""
                self.library.selection = image.id
                NSApp.activate()
                NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                return .close()
            },
        ]
    }

    private func copy(_ image: KuraImage) async throws {
        guard await library.copy(image) else {
            throw KuraError(code: "copy_failed", message: "Couldn't copy \(image.name)")
        }
    }
}
