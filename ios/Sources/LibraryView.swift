import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(LibraryModel.self) private var library
    @State private var picked: [PhotosPickerItem] = []
    @State private var showingSettings = false
    @State private var shapes = AspectRatios()
    @AppStorage("libraryColumns") private var chosenColumns = 0
    @State private var width: CGFloat = 0
    @State private var editing: String?
    @State private var detent = PresentationDetent.large
    @State private var pinch: Pinch?
    @State private var position = ScrollPosition()
    @State private var probe = ScrollProbe()

    var body: some View {
        @Bindable var library = library
        NavigationStack {
            ScrollView {
                Masonry(images: library.visibleImages, shapes: shapes, columns: liveColumns) { image in
                    GridCell(image: image, ratio: shapes[image.hash]) { editing = image.hash } measured: { ratio in
                        shapes.record(ratio, for: image.hash)
                    }
                }
                .equatable()
                .padding(.horizontal, 8)
                .animation(.snappy(duration: 0.3), value: liveColumns)
                .scaleEffect(pinchScale, anchor: pinchAnchor)
            }
            .scrollPosition($position)
            .refreshable { await library.refresh() }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .onScrollGeometryChange(for: ScrollSnapshot.self) { geometry in
                ScrollSnapshot(
                    offset: geometry.contentOffset.y + geometry.contentInsets.top,
                    content: geometry.contentSize.height, viewport: geometry.visibleRect.height)
            } action: { old, new in
                probe.snapshot = new
                // Keep the point under the fingers in place while the column count changes the height.
                guard probe.holding, old.content != new.content, new.viewport > 0 else { return }
                let y = probe.fraction * new.content - probe.anchorY
                position.scrollTo(y: min(max(y, 0), max(new.content - new.viewport, 0)))
            }
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        if pinch == nil {
                            let shot = probe.snapshot
                            probe.anchorY = value.startAnchor.y * shot.viewport
                            probe.fraction = (shot.offset + probe.anchorY) / max(shot.content, 1)
                            pinch = Pinch(base: columns, magnification: value.magnification, anchor: value.startAnchor)
                        } else {
                            pinch?.magnification = value.magnification
                        }
                    }
                    .onEnded { _ in
                        let final = liveColumns
                        withAnimation(.spring(duration: 0.4, bounce: 0.15)) {
                            chosenColumns = final
                            pinch = nil
                        }
                        Task {
                            try? await Task.sleep(for: .milliseconds(600))
                            if pinch == nil { probe.holding = false }
                        }
                    }
            )
            .onChange(of: liveColumns) { if pinch != nil { probe.holding = true } }
            .overlay { status }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let message = library.searchError {
                    HStack {
                        Text(message).lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Try Again") { library.retrySearch() }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                }
            }
            .notice(library.notice, at: .bottom) { library.dismissNotice() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: Binding(get: { editing.map(EditedImage.init) }, set: { editing = $0?.id })) { edited in
                ImageEditor(hash: edited.id)
                    .presentationDetents([.medium, .large], selection: $detent)
                    .presentationDragIndicator(.visible)
            }
            .onChange(of: editing) { detent = .large }
            .searchable(text: $library.searchText, prompt: "Search")
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
                ToolbarSpacer(.fixed, placement: .bottomBar)
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.fixed, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    PhotosPicker(selection: $picked, matching: .any(of: [.images, .videos])) {
                        Label("Add", systemImage: "plus")
                    }
                    .disabled(library.client == nil)
                }
            }
            .onChange(of: picked) { add() }
            .sheet(isPresented: $showingSettings) { SettingsView() }
        }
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
            ContentUnavailableView(
                "No Images Yet", systemImage: "photo.on.rectangle.angled",
                description: Text("Tap + or share to Kura. Tap an image to copy it."))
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

extension LibraryView {
    private var columns: Int {
        chosenColumns > 0 ? chosenColumns : max(2, Int(width / 180))
    }

    /// The column count while the fingers are down: it follows the pinch from 2 to 6, more than a step at a time.
    private var liveColumns: Int {
        guard let pinch else { return columns }
        return min(max(Int((Double(pinch.base) / pinch.magnification).rounded()), 2), 6)
    }

    /// What is left of the pinch after the columns changed, so the tiles grow with the fingers.
    private var pinchScale: CGFloat {
        guard let pinch else { return 1 }
        return min(max(pinch.magnification * CGFloat(liveColumns) / CGFloat(pinch.base), 0.6), 1.6)
    }

    private var pinchAnchor: UnitPoint {
        guard let pinch else { return .center }
        return UnitPoint(x: pinch.anchor.x, y: probe.fraction)
    }
}

private struct Pinch {
    let base: Int
    var magnification: CGFloat
    let anchor: UnitPoint
}

private struct ScrollSnapshot: Equatable {
    var offset: CGFloat = 0
    var content: CGFloat = 1
    var viewport: CGFloat = 0
}

/// What the pinch needs from the scroll view without redrawing the grid on every scroll.
private final class ScrollProbe {
    var snapshot = ScrollSnapshot()
    var fraction: CGFloat = 0.5
    var anchorY: CGFloat = 0
    var holding = false
}

struct AspectRatios: Equatable {
    private var widthOverHeightByHash: [String: CGFloat] = [:]

    subscript(hash: String) -> CGFloat {
        widthOverHeightByHash[hash] ?? 1
    }

    mutating func record(_ widthOverHeight: CGFloat, for hash: String) {
        if widthOverHeightByHash[hash] != widthOverHeight { widthOverHeightByHash[hash] = widthOverHeight }
    }
}

private struct Masonry<Cell: View>: View, Equatable {
    let images: [KuraImage]
    let shapes: AspectRatios
    let columns: Int
    @ViewBuilder let cell: (KuraImage) -> Cell

    private let spacing: CGFloat = 8

    nonisolated static func == (a: Masonry, b: Masonry) -> Bool {
        a.images == b.images && a.shapes == b.shapes && a.columns == b.columns
    }

    var body: some View {
        LazyVStack(spacing: spacing) {
            ForEach(MasonryLayout(images: images, shapes: shapes, columns: columns).bands) { band in
                switch band.content {
                case .wide(let image):
                    cell(image)
                case .columns(let columns):
                    HStack(alignment: .top, spacing: spacing) {
                        ForEach(columns.indices, id: \.self) { column in
                            LazyVStack(spacing: spacing) {
                                ForEach(columns[column]) { cell($0) }
                            }
                        }
                    }
                }
            }
        }
    }
}

struct MasonryLayout {
    struct Band: Identifiable {
        enum Content {
            case columns([[KuraImage]])
            case wide(KuraImage)
        }
        let id: String
        let content: Content
    }

    static let wideFrom: CGFloat = 1.5
    static let levelEnough: CGFloat = 0.35

    private(set) var bands: [Band] = []

    init(images: [KuraImage], shapes: AspectRatios, columns count: Int) {
        let spans = count > 1
        var columns = Array(repeating: [KuraImage](), count: count)
        var heights = Array(repeating: CGFloat.zero, count: count)
        var waitingWide: [KuraImage] = []

        func flush() {
            if columns.contains(where: { !$0.isEmpty }), let first = columns.lazy.compactMap(\.first).first {
                bands.append(Band(id: "columns-\(first.hash)", content: .columns(columns)))
            }
            columns = Array(repeating: [], count: count)
            heights = Array(repeating: 0, count: count)
            for image in waitingWide { bands.append(Band(id: image.hash, content: .wide(image))) }
            waitingWide = []
        }

        for image in images {
            let ratio = shapes[image.hash]
            if spans, ratio >= Self.wideFrom {
                waitingWide.append(image)
            } else {
                let shortest = heights.indices.min { heights[$0] < heights[$1] } ?? 0
                columns[shortest].append(image)
                heights[shortest] += 1 / max(ratio, 0.4)
            }
            let level = (heights.max() ?? 0) - (heights.min() ?? 0) < Self.levelEnough
            if !waitingWide.isEmpty, level { flush() }
        }
        flush()
    }
}

private struct Tile: View {
    let source: ThumbnailSource?
    let ratio: CGFloat
    let measured: (CGFloat) -> Void
    let pixels: Int
    @State private var image: UIImage?

    init(source: ThumbnailSource?, ratio: CGFloat, pixels: Int, measured: @escaping (CGFloat) -> Void) {
        self.source = source
        self.ratio = ratio
        self.pixels = pixels
        self.measured = measured
        // A tile made again by a new column count starts with its picture, so nothing flashes.
        _image = State(initialValue: source.flatMap { ThumbnailLoader.cached($0, maxPixel: pixels) }.map { UIImage(cgImage: $0) })
    }

    var body: some View {
        Color.secondary.opacity(0.12)
            .aspectRatio(max(ratio, 0.4), contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipShape(.rect(cornerRadius: 12))
            .contentShape(.rect(cornerRadius: 12))
            .task(id: source) {
                guard let source else { return }
                var loaded = ThumbnailLoader.cached(source, maxPixel: pixels)
                if loaded == nil { loaded = await ThumbnailLoader.load(source, maxPixel: pixels) }
                guard let loaded else { return }
                image = UIImage(cgImage: loaded)
                if loaded.height > 0 { measured(CGFloat(loaded.width) / CGFloat(loaded.height)) }
            }
    }
}

private struct EditedImage: Identifiable {
    let id: String
}

private struct GridCell: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    let ratio: CGFloat
    let edit: () -> Void
    let measured: (CGFloat) -> Void
    @Environment(\.displayScale) private var scale
    @State private var copies = 0
    @State private var deleting = false

    var body: some View {
        CopyPlaying(image) { playing in
            AnimatedImage(
                image, client: library.client, maxPixel: Int(scale * 200), playing: playing, fill: true, badgeInset: 6
            ) {
                Tile(source: library.thumbnail(image, size: .grid), ratio: ratio, pixels: Int(scale * 200), measured: measured)
            }
        }
            .clipShape(.rect(cornerRadius: 12))
            .copyBurst(copies)
            .onTapGesture { copy() }
            .onDrag { library.dragItem(image) }
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") { copy() }
                Button("Edit", systemImage: "pencil") { edit() }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = true }
            } preview: {
                FullImage(client: library.client, image: image, source: library.thumbnail(image, size: .preview), ratio: ratio)
            }
            .confirmationDialog("Delete \(image.name)?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { Task { await library.delete(image) } }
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
