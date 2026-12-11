import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(LibraryModel.self) private var library
    @State private var picked: [PhotosPickerItem] = []
    @State private var showingSettings = false
    @State private var ratios: [String: CGFloat] = [:]
    @AppStorage("libraryLayout") private var layout = GridLayout.large
    @State private var viewport = CGSize.zero
    @State private var editing: String?
    /// One delete confirmation for the whole grid, not one per tile.
    @State private var deleting: KuraImage?
    @State private var position = ScrollPosition()
    @State private var scroll = ScrollOffset()
    @State private var step = 0
    @FocusState private var searchFocused: Bool

    var body: some View {
        let masonry = masonry(layout)
        return NavigationStack {
            ScrollView {
                ZStack(alignment: .topLeading) {
                    ForEach(masonry.tiles(in: window), id: \.image.hash) { tile in
                        GridCell(image: tile.image, ratio: ratio(tile.image)) { editing = tile.image.hash } delete: {
                            deleting = tile.image
                        } measured: { ratio in
                            if ratios[tile.image.hash] != ratio { ratios[tile.image.hash] = ratio }
                        }
                        .equatable()
                        .frame(width: tile.frame.width, height: tile.frame.height)
                        .offset(x: tile.frame.minX, y: tile.frame.minY)
                    }
                }
                // The grid takes the width it is given and never asks for its own: a fixed width here
                // would hold the scroll view at the old width after the phone turns.
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: masonry.height, maxHeight: masonry.height, alignment: .topLeading)
                .padding(.horizontal, Self.margin)
            }
            .scrollPosition($position)
            .refreshable { await library.refresh() }
            .onScrollGeometryChange(for: CGSize.self, of: \.containerSize) { viewport = $1 }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, offset in
                scroll.offset = offset
                // The grid is drawn again only when the scroll crosses a step, not on every frame.
                let crossed = Int(offset / Self.step)
                if crossed != step { step = crossed }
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
            // A bar, not an inset: the last row scrolls clear of it, and the grid fades to plain
            // background under it, so the glass never takes on the colours of the tiles.
            .safeAreaBar(edge: .bottom, spacing: 8) { bottomBar }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .scrollDismissesKeyboard(.immediately)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: Binding(get: { editing.map(EditedImage.init) }, set: { editing = $0?.id })) { edited in
                ImageEditor(hash: edited.id)
            }
            .confirmationDialog(
                "Delete \(deleting?.name ?? "")?",
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible, presenting: deleting
            ) { image in
                Button("Delete", role: .destructive) { Task { await library.delete(image) } }
            }
            .onChange(of: picked) { add() }
            .sheet(isPresented: $showingSettings) { SettingsView() }
        }
    }

    private static let margin: CGFloat = 8
    private static let step: CGFloat = 100
    nonisolated static let barHeight: CGFloat = 48

    private func ratio(_ image: KuraImage) -> CGFloat { ratios[image.hash] ?? 1 }

    private func masonry(_ layout: GridLayout) -> Masonry {
        Masonry(images: library.visibleImages, ratio: ratio, columns: layout.columns, width: viewport.width - 2 * Self.margin)
    }

    /// The stretch of the grid that has tiles: the screen and half a screen either side.
    private var window: ClosedRange<CGFloat> {
        let top = CGFloat(step) * Self.step
        return (top - viewport.height / 2)...(top + viewport.height * 1.5 + Self.step)
    }

    /// Switches layout with the picture at the top of the screen held where it is.
    private func toggleLayout() {
        let next = layout.other
        let offset = scroll.offset
        var target: CGFloat = 0
        if offset > 0, let top = masonry(layout).tiles(in: offset...offset + 100).min(by: { $0.frame.minY < $1.frame.minY }),
           let moved = masonry(next).tiles.first(where: { $0.image.hash == top.image.hash }) {
            target = max(moved.frame.minY - (top.frame.minY - offset), 0)
        }
        withAnimation(.spring(duration: 0.4, bounce: 0.15)) {
            layout = next
            // The tiles of where the scroll lands, from the first frame.
            step = Int(target / Self.step)
            position.scrollTo(y: target)
        }
    }

    /// Settings, layout, search and add, as pieces of glass floating over the grid.
    private var bottomBar: some View {
        @Bindable var library = library
        return GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button { showingSettings = true } label: {
                    Image(systemName: "gearshape").barIcon()
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Settings")

                Button(action: toggleLayout) {
                    Image(systemName: layout.other.symbol).barIcon()
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(layout.other.name)

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $library.searchText)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !library.searchText.isEmpty {
                        Button { library.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear Search")
                    }
                }
                .font(.body)
                .padding(.horizontal, 16)
                .frame(height: Self.barHeight)
                .glassEffect(.regular.interactive(), in: .capsule)
                .onTapGesture { searchFocused = true }

                PhotosPicker(selection: $picked, matching: .any(of: [.images, .videos])) {
                    Image(systemName: "plus").barIcon()
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(library.client == nil)
                .accessibilityLabel("Add")
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 4)
    }

    @ViewBuilder private var status: some View {
        if library.cantOpen, let error = library.error {
            ContentUnavailableView {
                Label("Can't Open Library", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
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
                Text("Tap + or share images to Kura.")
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

/// Large tiles in two columns, or small ones in four.
private enum GridLayout: String {
    case large, small

    var columns: Int { self == .large ? 2 : 4 }
    var other: GridLayout { self == .large ? .small : .large }
    /// The bar button shows the layout it switches to.
    var symbol: String { self == .large ? "square.grid.2x2" : "square.grid.3x3" }
    var name: String { self == .large ? "Large Tiles" : "Small Tiles" }
}

/// Where the grid is scrolled to, kept without drawing anything again.
private final class ScrollOffset {
    var offset: CGFloat = 0
}

private extension Image {
    func barIcon() -> some View {
        font(.title3)
            .foregroundStyle(.tint)
            .frame(width: LibraryView.barHeight, height: LibraryView.barHeight)
            .contentShape(.circle)
    }
}

/// Where every tile goes for a column count and width. Each picture goes at the foot of the shortest
/// column. In two columns a wide one waits until the columns are about level, then spans both; in
/// more it would dwarf its neighbours, so it takes a column like the rest.
private struct Masonry {
    struct Placed {
        let image: KuraImage
        let frame: CGRect
    }

    let width: CGFloat
    private(set) var tiles: [Placed] = []
    private(set) var height: CGFloat = 0

    init(images: [KuraImage], ratio: (KuraImage) -> CGFloat, columns: Int, width: CGFloat) {
        let spacing: CGFloat = 8
        self.width = max(width, 0)
        guard width > 0 else { return }
        tiles.reserveCapacity(images.count)
        let columnWidth = (width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        var feet = Array(repeating: CGFloat.zero, count: columns)
        var waiting: [KuraImage] = []

        func placeWaiting() {
            var y = feet.max() ?? 0
            for image in waiting {
                let height = width / ratio(image)
                tiles.append(Placed(image: image, frame: CGRect(x: 0, y: y, width: width, height: height)))
                y += height + spacing
            }
            waiting = []
            feet = Array(repeating: y, count: columns)
        }

        for image in images {
            let ratio = ratio(image)
            if columns == 2, ratio >= 1.5 {
                waiting.append(image)
            } else {
                let column = feet.indices.min { feet[$0] < feet[$1] } ?? 0
                let height = columnWidth / max(ratio, 0.4)
                let x = CGFloat(column) * (columnWidth + spacing)
                tiles.append(Placed(image: image, frame: CGRect(x: x, y: feet[column], width: columnWidth, height: height)))
                feet[column] += height + spacing
            }
            if !waiting.isEmpty, (feet.max() ?? 0) - (feet.min() ?? 0) < columnWidth * 0.35 { placeWaiting() }
        }
        if !waiting.isEmpty { placeWaiting() }
        height = max((feet.max() ?? 0) - spacing, 0)
    }

    func tiles(in range: ClosedRange<CGFloat>) -> [Placed] {
        tiles.filter { $0.frame.maxY >= range.lowerBound && $0.frame.minY <= range.upperBound }
    }
}

/// A picture's grid thumbnail, filling the tile.
private struct Tile: View {
    let source: ThumbnailSource?
    let measured: (CGFloat) -> Void
    @State private var image: UIImage?

    init(source: ThumbnailSource?, measured: @escaping (CGFloat) -> Void) {
        self.source = source
        self.measured = measured
        // A tile that scrolls back into the grid starts with its picture, so nothing flashes.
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

/// Equal when it shows the same picture at the same shape, so scrolling and moving a tile never redraw its insides.
private struct GridCell: View, Equatable {
    nonisolated static func == (a: GridCell, b: GridCell) -> Bool { a.image == b.image && a.ratio == b.ratio }

    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    let ratio: CGFloat
    let edit: () -> Void
    let delete: () -> Void
    let measured: (CGFloat) -> Void
    @Environment(\.displayScale) private var scale
    @State private var copies = 0

    var body: some View {
        CopyPlaying(image) { playing in
            AnimatedImage(
                image, client: library.client, maxPixel: Int(scale * 200), playing: playing, fill: true, badgeInset: 6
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
                Button("Copy", systemImage: "doc.on.doc") { copy() }
                ShareLink(item: SharedImage(client: library.client, image: image), preview: SharePreview(image.name)) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                Button("Edit", systemImage: "pencil") { edit() }
                Section {
                    Button("Delete", systemImage: "trash", role: .destructive) { delete() }
                }
            } preview: {
                FullImage(client: library.client, image: image, source: library.thumbnail(image, size: .preview), ratio: ratio)
            }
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
    }
}

/// A picture's thumbnail, fitted to the space it has.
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

/// The picture as a file, fetched only when the share sheet asks for it.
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
