import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(LibraryModel.self) private var library
    @State private var picked: [PhotosPickerItem] = []
    @State private var showingSettings = false
    @State private var measured: [String: CGFloat] = [:]
    @AppStorage(GridLayout.key) private var layout = GridLayout.large
    @State private var editing: String?
    @State private var position = ScrollPosition()
    @State private var scroll = ScrollOffset()
    @State private var step = 0
    @State private var viewport = Viewport()
    @State private var width: CGFloat = 0
    @State private var arranger = Arranger()
    @State private var imageToOpenAtLaunch: String?
    @FocusState private var searchFocused: Bool
    @Namespace private var zoom

    init(launch: LaunchConfiguration = LaunchConfiguration()) {
        _imageToOpenAtLaunch = State(initialValue: launch.openImage)
    }

    var body: some View {
        @Bindable var library = library
        let masonry = arranger.masonry(of: library.visibleImages, facts: library.facts, measured: measured, columns: layout.columns(in: width), width: width)
        return NavigationStack {
            ScrollView {
                tiles(of: masonry)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: masonry.height, maxHeight: masonry.height, alignment: .topLeading)
                    .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
                    .padding(.horizontal, Masonry.spacing)
            }
            .scrollPosition($position)
            .onScrollGeometryChange(for: Viewport.self, of: { Viewport(height: $0.containerSize.height, covered: $0.contentInsets.top + $0.contentInsets.bottom) }) {
                viewport = $1
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, offset in
                scroll.offset = offset
                let crossed = Int(offset / Self.step)
                if crossed != step { step = crossed }
            }
            .onChange(of: Shown(masonry: masonry, search: library.searchText)) { old, new in
                if old.search == new.search {
                    keepPlace(from: old.masonry, to: new.masonry)
                } else {
                    step = 0
                    position.scrollTo(edge: .top)
                }
            }
            .refreshable {
                if searchFocused { searchFocused = false } else { await library.refresh() }
            }
            .overlay { status }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let message = library.searchError {
                    SearchFallbackLine(message: message) { library.retrySearch() }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
            }
            .notice(library.notice, at: .bottom) { library.dismissNotice() }
            .scrollDismissesKeyboard(.interactively)
            .toolbarVisibility(.hidden, for: .navigationBar)
            .toolbar { toolbar }
            .searchable(text: $library.searchText, prompt: prompt)
            .searchFocused($searchFocused)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .sheet(item: editedImage) { edited in
                ImageEditor(hash: edited.id, ratio: measured[edited.id] ?? 1)
                    .navigationTransition(.zoom(sourceID: edited.id, in: zoom))
            }
            .onChange(of: picked) { add() }
            .onChange(of: library.images.count, initial: true) { openLaunchImage() }
            .sheet(isPresented: $showingSettings) { SettingsView() }
        }
    }

    private func tiles(of masonry: Masonry) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(masonry.tiles(in: nearScreen(of: masonry)), id: \.image.hash) { tile in
                GridCell(image: tile.image, ratio: tile.shape, compact: layout == .small) { editing = tile.image.hash } measured: { shape in
                    if measured[tile.image.hash] != shape { measured[tile.image.hash] = shape }
                }
                    .equatable()
                    .frame(width: tile.frame.width, height: tile.frame.height)
                    .matchedTransitionSource(id: tile.image.hash, in: zoom) { $0.clipShape(.rect(cornerRadius: 12)) }
                    .offset(x: tile.frame.minX, y: tile.frame.minY)
            }
        }
    }

    private func nearScreen(of masonry: Masonry) -> ClosedRange<CGFloat> {
        let top = min(CGFloat(step) * Self.step, viewport.lowestOffset(in: masonry))
        return (top - viewport.height / 2)...(top + viewport.height * 1.5 + Self.step)
    }

    private func keepPlace(from old: Masonry, to new: Masonry) {
        let offset = scroll.offset
        guard offset > 0 else { return }
        let nearestTheTop = old.tiles(in: offset...(offset + viewport.height)).sorted { abs($0.frame.minY - offset) < abs($1.frame.minY - offset) }
        for tile in nearestTheTop {
            guard let moved = new.tiles.first(where: { $0.image.hash == tile.image.hash }) else { continue }
            guard moved.frame != tile.frame else { return }
            let target = min(max(moved.frame.minY + offset - tile.frame.minY, 0), viewport.lowestOffset(in: new))
            step = Int(target / Self.step)
            position.scrollTo(y: target)
            return
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            Button("Settings", systemImage: "gearshape") { showingSettings = true }
        }
        ToolbarSpacer(.fixed, placement: .bottomBar)
        DefaultToolbarItem(kind: .search, placement: .bottomBar)
        ToolbarSpacer(.fixed, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            PhotosPicker(selection: $picked, matching: .any(of: [.images, .videos])) {
                Label("Add Images", systemImage: "plus")
            }
            .disabled(library.client == nil)
        }
    }

    private var editedImage: Binding<EditedImage?> {
        Binding(get: { editing.map(EditedImage.init) }, set: { editing = $0?.id })
    }

    private func openLaunchImage() {
        guard let name = imageToOpenAtLaunch, let image = library.images.first(where: { $0.name == name }) else { return }
        imageToOpenAtLaunch = nil
        editing = image.hash
    }

    private static let step: CGFloat = 100

    private var prompt: String {
        library.images.isEmpty ? "Search" : "Search \(library.images.count.formatted()) images"
    }

    @ViewBuilder private var status: some View {
        if library.cantOpen, library.error != nil {
            ContentUnavailableView {
                Label(Problem.library.title, systemImage: Problem.library.symbol)
            } description: {
                Text(Problem.library.detail)
            } actions: {
                Button("Try Again") { Task { await library.retry() } }
            }
        } else if library.isOpening {
            ProgressView("Opening library…")
        } else if !library.searchText.isEmpty && library.visibleImages.isEmpty {
            ContentUnavailableView.search(text: library.searchText)
        } else if library.images.isEmpty {
            ContentUnavailableView {
                Text("No Images Yet")
            } description: {
                Text("Tap + to add images, or share them to Kura from another app.")
            }
        }
    }

    private func add() {
        let items = picked
        guard !items.isEmpty else { return }
        picked = []
        Task {
            var images: [NewImage] = []
            var movies: [URL] = []
            for item in items {
                if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                        movies.append(movie.file)
                        images.append(.file(movie.file))
                    }
                } else if let data = try? await item.loadTransferable(type: Data.self) {
                    images.append(.data(data, fileName: nil))
                }
            }
            await library.add(images)
            for movie in movies { try? FileManager.default.removeItem(at: movie.deletingLastPathComponent()) }
        }
    }
}

enum GridLayout: String, CaseIterable, Identifiable {
    case large, small

    static let key = "libraryLayout"

    var id: Self { self }
    var title: String { self == .large ? "Large" : "Small" }

    func columns(in width: CGFloat) -> Int {
        let narrowest: CGFloat = self == .large ? 160 : 80
        return max(Int((width + Masonry.spacing) / (narrowest + Masonry.spacing)), 1)
    }
}

private struct Viewport: Equatable {
    var height: CGFloat = 0
    var covered: CGFloat = 0

    func lowestOffset(in masonry: Masonry) -> CGFloat { max(masonry.height + covered - height, 0) }
}

private final class ScrollOffset {
    var offset: CGFloat = 0
}

private struct Shown: Equatable {
    let masonry: Masonry
    let search: String
}

private struct Masonry: Equatable {
    struct Tile: Equatable {
        let image: KuraImage
        let shape: CGFloat
        let frame: CGRect
    }

    static let spacing: CGFloat = 8
    private static let shapes: ClosedRange<CGFloat> = 0.45...2.5

    private(set) var tiles: [Tile] = []
    private(set) var height: CGFloat = 0

    init() {}

    init(_ images: [KuraImage], columns: Int, width: CGFloat, shape: (KuraImage) -> CGFloat) {
        guard width > 0 else { return }
        let columnWidth = (width - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns)
        var feet = Array(repeating: CGFloat.zero, count: columns)
        tiles.reserveCapacity(images.count)
        for image in images {
            let shape = shape(image)
            let column = feet.indices.min { feet[$0] < feet[$1] } ?? 0
            let height = (columnWidth / min(max(shape, Self.shapes.lowerBound), Self.shapes.upperBound)).rounded()
            let x = CGFloat(column) * (columnWidth + Self.spacing)
            tiles.append(Tile(image: image, shape: shape, frame: CGRect(x: x, y: feet[column], width: columnWidth, height: height)))
            feet[column] += height + Self.spacing
        }
        height = max((feet.max() ?? 0) - Self.spacing, 0)
    }

    func tiles(in range: ClosedRange<CGFloat>) -> [Tile] {
        tiles.filter { $0.frame.maxY >= range.lowerBound && $0.frame.minY <= range.upperBound }
    }
}

@MainActor private final class Arranger {
    private struct Input: Equatable {
        let images: [KuraImage]
        let facts: [String: ImageFacts]
        let measured: [String: CGFloat]
        let columns: Int
        let width: CGFloat
    }

    private var input: Input?
    private var made = Masonry()

    func masonry(of images: [KuraImage], facts: [String: ImageFacts], measured: [String: CGFloat], columns: Int, width: CGFloat) -> Masonry {
        let now = Input(images: images, facts: facts, measured: measured, columns: columns, width: width)
        if now != input {
            input = now
            made = Masonry(images, columns: columns, width: width) { image in
                facts[image.hash].map { $0.size.width / max($0.size.height, 1) } ?? measured[image.hash] ?? 1
            }
        }
        return made
    }
}

private struct Tile: View {
    let source: ThumbnailSource?
    let measured: (CGFloat) -> Void
    @State private var image: UIImage?

    init(source: ThumbnailSource?, measured: @escaping (CGFloat) -> Void) {
        self.source = source
        self.measured = measured
        _image = State(initialValue: source.flatMap { ThumbnailLoader.cached($0, maxPixel: $0.pixels) }.map { UIImage(cgImage: $0) })
    }

    var body: some View {
        Color.secondary.opacity(0.12)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .task(id: source) {
                guard let source, let loaded = await ThumbnailLoader.load(source, maxPixel: source.pixels) else { return }
                image = UIImage(cgImage: loaded)
                if loaded.height > 0 { measured(CGFloat(loaded.width) / CGFloat(loaded.height)) }
            }
    }
}

private struct EditedImage: Identifiable {
    let id: String
}

private struct GridCell: View, Equatable {
    nonisolated static func == (a: GridCell, b: GridCell) -> Bool { a.image == b.image && a.ratio == b.ratio && a.compact == b.compact }

    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    let ratio: CGFloat
    let compact: Bool
    let edit: () -> Void
    let measured: (CGFloat) -> Void
    @Environment(\.displayScale) private var scale
    @State private var copies = 0
    @State private var deleting = false

    var body: some View {
        CopyPlaying(image) { playing in
            AnimatedImage(
                image, client: library.client, maxPixel: Int(scale * 200), playing: playing, fill: true,
                badgeInset: compact ? 4 : 6, compactBadge: compact
            ) {
                Tile(source: library.thumbnail(image, size: .grid), measured: measured)
            }
        }
            .clipShape(.rect(cornerRadius: 12))
            .contentShape(.contextMenuPreview, .rect(cornerRadius: 12))
            .contentShape(.dragPreview, .rect(cornerRadius: 12))
            .copyBurst(copies, in: .rect(cornerRadius: 12))
            .onTapGesture { copy() }
            .onDrag { library.dragItem(image) }
            .contextMenu {
                Button("Copy", systemImage: "document.on.document") { copy() }
                ShareLink(item: SharedImage(client: library.client, image: image), preview: SharePreview(image.name)) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                Button("Edit", systemImage: "pencil") { edit() }
                Section {
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = true }
                }
            } preview: {
                FullImage(client: library.client, image: image, source: library.thumbnail(image, size: .preview), ratio: ratio)
            }
            .confirmationDialog("Delete “\(image.name)”?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { Task { await library.delete(image) } }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("tile-\(image.hash)")
            .accessibilityLabel(image.name)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Copies the image. Touch and hold for more.")
    }

    private func copy() {
        Task {
            if await library.copy(image) { copies += 1 }
        }
    }
}

/// The press-and-hold preview. UIKit renders it outside the grid's view
/// tree, so it takes the client as a value: an environment read would trap.
private struct FullImage: View {
    let client: KuraClient?
    let image: KuraImage
    let source: ThumbnailSource?
    let ratio: CGFloat

    var body: some View {
        AnimatedImage(image, client: client, maxPixel: 640, playing: true) {
            StillImage(source: source)
        }
        .frame(width: 320, height: min(320 / max(ratio, 0.4), 520))
        .overlay(alignment: .bottomLeading) {
            if image.showsGIFBadge { GIFBadge().padding(10) }
        }
    }
}

struct StillImage: View {
    let source: ThumbnailSource?
    @State private var loaded: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let loaded {
                Image(decorative: loaded, scale: 1).resizable().scaledToFit()
            } else if failed {
                Label("Can't Load Image", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                Color.secondary.opacity(0.12).overlay { ProgressView() }
            }
        }
        .task(id: source) {
            guard let source else { return }
            loaded = await ThumbnailLoader.load(source, maxPixel: source.pixels)
            failed = loaded == nil
        }
    }
}

private struct SharedImage: Transferable {
    let client: KuraClient?
    let image: KuraImage

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .image) { shared in
            guard let client = shared.client else { throw URLError(.cannotConnectToHost) }
            let data = try await client.file(shared.image)
            let type = shared.image.mimeType.flatMap { UTType(mimeType: $0) } ?? .image
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: type.preferredFilenameExtension.map { "\(shared.image.name).\($0)" } ?? shared.image.name)
            try data.write(to: url)
            return SentTransferredFile(url, allowAccessingOriginalFile: false)
        }
    }
}

private struct PickedMovie: Transferable {
    let file: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: file)
            return PickedMovie(file: file)
        }
    }
}
