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
    // Resets when the fingers lift or the scroll view cancels the pinch, and springs the scale back.
    @GestureState(resetTransaction: Transaction(animation: LibraryView.settle)) private var pinch: Pinch?
    @State private var position = ScrollPosition()
    @State private var probe = ScrollProbe()
    @FocusState private var searchFocused: Bool
    @State private var scrollStep = 0

    var body: some View {
        @Bindable var library = library
        NavigationStack {
            ScrollView {
                Masonry(layout: layout, window: window) { image in
                    GridCell(image: image, ratio: shapes[image.hash]) { editing = image.hash } measured: { ratio in
                        shapes.record(ratio, for: image.hash)
                    }
                }
                .equatable()
                .padding(.horizontal, Self.margin)
                .frame(maxWidth: .infinity, alignment: .leading)
                // While the fingers are down the grid only scales, around the point under them;
                // the columns change once, on release.
                .scaleEffect(pinchScale, anchor: pinchAnchor)
            }
            .scrollPosition($position)
            .refreshable { await library.refresh() }
            .onScrollGeometryChange(for: CGFloat.self, of: \.containerSize.width) { width = $1 }
            .onScrollGeometryChange(for: ScrollSnapshot.self) { geometry in
                ScrollSnapshot(
                    offset: geometry.contentOffset.y + geometry.contentInsets.top,
                    content: geometry.contentSize.height, viewport: geometry.visibleRect.height,
                    inset: geometry.contentInsets.top)
            } action: { old, new in
                probe.snapshot = new
                if let y = probe.pendingY, old.content != new.content {
                    probe.pendingY = nil
                    withAnimation(Self.settle) { position.scrollTo(y: y) }
                }
                // Only redraw the grid when the scroll crosses a step, so tiles near the screen exist.
                let step = Int(new.offset / Self.step)
                if step != scrollStep { scrollStep = step }
            }
            .simultaneousGesture(
                MagnifyGesture()
                    .updating($pinch) { value, pinch, _ in
                        if pinch == nil {
                            let shot = probe.snapshot
                            probe.anchorX = value.startAnchor.x
                            probe.anchorY = value.startAnchor.y * shot.viewport
                            probe.fraction = (shot.offset + probe.anchorY) / max(shot.content, 1)
                            probe.base = columns
                            probe.pick(
                                at: CGPoint(
                                    x: value.startLocation.x - Self.margin,
                                    y: value.startLocation.y + shot.offset - shot.inset),
                                in: layout)
                        }
                        probe.magnification = value.magnification
                        pinch = Pinch(base: probe.base, magnification: value.magnification, anchor: value.startAnchor)
                    }
            )
            .onChange(of: pinch == nil) { _, ended in
                guard ended else { return }
                let final = min(max(Int((Double(probe.base) / probe.magnification).rounded()), 2), 6)
                let shot = probe.snapshot
                let after = MasonryFrames(
                    images: library.visibleImages, shapes: shapes, columns: final, width: width - 2 * Self.margin)
                // The new column count, the grid back to its size and the picture that was under the
                // fingers kept under them, all on one spring. Tiles keep their identity, so they move
                // to their new frames and nothing reloads; tiles new to the screen fade in.
                withAnimation(Self.settle) {
                    chosenColumns = final
                    if let anchor = probe.anchor, let frame = after.frames[anchor] {
                        let y = frame.minY + probe.within.y * frame.height - probe.anchorY + shot.inset
                        let target = min(max(y, 0), max(after.height - shot.viewport + shot.inset, 0))
                        // A grid that grows can only scroll there once it is tall enough: then it waits.
                        if after.height > shot.content { probe.pendingY = target } else { position.scrollTo(y: target) }
                    }
                }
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
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .scrollDismissesKeyboard(.immediately)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: Binding(get: { editing.map(EditedImage.init) }, set: { editing = $0?.id })) { edited in
                ImageEditor(hash: edited.id)
                    .presentationDetents([.medium, .large], selection: $detent)
                    .presentationDragIndicator(.visible)
            }
            .onChange(of: editing) { detent = .large }
            .onChange(of: picked) { add() }
            .sheet(isPresented: $showingSettings) { SettingsView() }
        }
    }

    nonisolated private static let margin: CGFloat = 8
    nonisolated private static let step: CGFloat = 300
    nonisolated static let settle = SwiftUI.Animation.spring(response: 0.35, dampingFraction: 0.85)

    /// Settings, search and add, as three pieces of glass floating over the grid.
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

    nonisolated static let barHeight: CGFloat = 48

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
            } actions: {
                PhotosPicker("Add Images", selection: $picked, matching: .any(of: [.images, .videos]))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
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

extension LibraryView {
    private var columns: Int {
        chosenColumns > 0 ? chosenColumns : max(2, Int(width / 180))
    }

    private var layout: MasonryFrames {
        MasonryFrames(images: library.visibleImages, shapes: shapes, columns: columns, width: width - 2 * Self.margin)
    }

    /// The stretch of the grid that has tiles: the screen and a screen either side, and more while a
    /// pinch shrinks the grid and shows what was off screen.
    private var window: ClosedRange<CGFloat> {
        let top = CGFloat(scrollStep) * Self.step
        let screen = max(probe.snapshot.viewport, 800)
        let reach = pinch == nil ? screen : screen * 2
        return (top - reach)...(top + screen + reach)
    }

    /// The pinch itself, so the tiles grow and shrink with the fingers.
    private var pinchScale: CGFloat {
        guard let pinch else { return 1 }
        return min(max(pinch.magnification, 0.7), 2.2)
    }

    /// Where the pinch started, kept after it ends so the spring back scales around the same point.
    private var pinchAnchor: UnitPoint {
        UnitPoint(x: probe.anchorX, y: probe.fraction)
    }
}

private extension Image {
    func barIcon() -> some View {
        font(.title3)
            .foregroundStyle(.tint)
            .frame(width: LibraryView.barHeight, height: LibraryView.barHeight)
            .contentShape(.circle)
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
    var inset: CGFloat = 0
}

/// What the pinch needs from the scroll view without redrawing the grid on every scroll.
private final class ScrollProbe {
    var snapshot = ScrollSnapshot()
    var fraction: CGFloat = 0.5
    var anchorX: CGFloat = 0.5
    var anchorY: CGFloat = 0
    var base = 2
    var magnification: CGFloat = 1
    /// The picture the pinch started on, and where on it the fingers were, from 0 to 1.
    var anchor: String?
    var pendingY: CGFloat?
    var within = CGPoint(x: 0.5, y: 0.5)

    func pick(at point: CGPoint, in layout: MasonryFrames) {
        let nearest = layout.frames.first { $0.value.contains(point) }
            ?? layout.frames.min { $0.value.center.distance(to: point) < $1.value.center.distance(to: point) }
        anchor = nearest?.key
        if let frame = nearest?.value {
            within = CGPoint(
                x: min(max((point.x - frame.minX) / max(frame.width, 1), 0), 1),
                y: min(max((point.y - frame.minY) / max(frame.height, 1), 0), 1))
        }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

private extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat { hypot(x - other.x, y - other.y) }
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

/// The grid: every tile placed by hand from `MasonryFrames`, so a new column count moves each tile
/// from its old frame to its new one in one animation and no tile is rebuilt. Only the tiles in
/// `window` exist, which keeps a big library cheap.
private struct Masonry<Cell: View>: View, Equatable {
    let layout: MasonryFrames
    let window: ClosedRange<CGFloat>
    @ViewBuilder let cell: (KuraImage) -> Cell

    nonisolated static func == (a: Masonry, b: Masonry) -> Bool {
        a.layout == b.layout && a.window == b.window
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(layout.images.filter { image in
                layout.frames[image.hash].map { $0.maxY >= window.lowerBound && $0.minY <= window.upperBound } ?? false
            }) { image in
                let frame = layout.frames[image.hash] ?? .zero
                cell(image)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .transition(.opacity)
            }
        }
        .frame(width: layout.width, height: layout.height, alignment: .topLeading)
    }
}

/// Where every tile goes for a column count and width: `MasonryLayout`'s bands turned into frames.
struct MasonryFrames: Equatable {
    static let spacing: CGFloat = 8

    let images: [KuraImage]
    let width: CGFloat
    private(set) var frames: [String: CGRect] = [:]
    private(set) var height: CGFloat = 0

    init(images: [KuraImage], shapes: AspectRatios, columns: Int, width: CGFloat) {
        self.images = images
        self.width = max(width, 0)
        let spacing = Self.spacing
        let columnWidth = max((self.width - CGFloat(columns - 1) * spacing) / CGFloat(max(columns, 1)), 1)
        var y: CGFloat = 0
        for band in MasonryLayout(images: images, shapes: shapes, columns: columns).bands {
            if y > 0 { y += spacing }
            switch band.content {
            case .wide(let image):
                let h = self.width / max(shapes[image.hash], 0.1)
                frames[image.hash] = CGRect(x: 0, y: y, width: self.width, height: h)
                y += h
            case .columns(let stacks):
                var tallest: CGFloat = 0
                for (column, stack) in stacks.enumerated() {
                    var cy = y
                    let x = CGFloat(column) * (columnWidth + spacing)
                    for (index, image) in stack.enumerated() {
                        if index > 0 { cy += spacing }
                        let h = columnWidth / max(shapes[image.hash], 0.4)
                        frames[image.hash] = CGRect(x: x, y: cy, width: columnWidth, height: h)
                        cy += h
                    }
                    tallest = max(tallest, cy - y)
                }
                y += tallest
            }
        }
        height = y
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
