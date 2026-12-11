import PhotosUI
import SwiftUI

struct LibraryView: View {
    @Environment(LibraryModel.self) private var library
    @State private var picked: [PhotosPickerItem] = []
    @State private var showingSettings = false
    @State private var shapes = AspectRatios()
    @AppStorage("libraryColumns") private var chosenColumns = 0
    @State private var width: CGFloat = 0
    @State private var editing: String?

    var body: some View {
        @Bindable var library = library
        NavigationStack {
            ScrollView {
                Masonry(images: library.visibleImages, shapes: shapes, columns: columns) { image in
                    GridCell(image: image, ratio: shapes[image.hash]) { editing = image.hash } measured: { ratio in
                        shapes.record(ratio, for: image.hash)
                    }
                }
                .padding(.horizontal, 8)
                .animation(.snappy, value: columns)
            }
            .refreshable { await library.refresh() }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .simultaneousGesture(
                MagnifyGesture().onEnded { pinch in
                    if pinch.magnification > 1.2 { chosenColumns = max(columns - 1, 1) }
                    if pinch.magnification < 0.83 { chosenColumns = min(columns + 1, 6) }
                }
            )
            .overlay { status }
            .overlay(alignment: .bottom) {
                if let notice = library.notice {
                    Text(notice)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .padding(12)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: Binding(get: { editing.map(EditedImage.init) }, set: { editing = $0?.id })) { edited in
                ImageEditor(hash: edited.id)
            }
            .searchable(text: $library.searchText, prompt: "Name, tags, text in image, #tag")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
                if library.isRefreshing {
                    ToolbarItem(placement: .topBarLeading) { ProgressView() }
                }
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.fixed, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    PhotosPicker(selection: $picked, matching: .images) {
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
        if let error = library.error {
            ContentUnavailableView {
                Label("Kura Isn't Running", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { Task { await library.retry() } }
            }
        } else if library.isStarting {
            ProgressView()
        } else if let message = library.searchError {
            ContentUnavailableView("Can't Search", systemImage: "exclamationmark.triangle", description: Text(message))
        } else if !library.searchText.isEmpty && library.visibleImages.isEmpty {
            ContentUnavailableView.search(text: library.searchText)
        } else if library.images.isEmpty {
            ContentUnavailableView(
                "No Images", systemImage: "photo.on.rectangle.angled",
                description: Text("Add some from Photos with +."))
        }
    }

    private func add() {
        let items = picked
        guard !items.isEmpty else { return }
        picked = []
        Task {
            var images: [NewImage] = []
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    images.append(.data(data, fileName: nil))
                }
            }
            await library.add(images)
        }
    }
}

extension LibraryView {
    private var columns: Int {
        chosenColumns > 0 ? chosenColumns : max(2, Int(width / 180))
    }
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

private struct Masonry<Cell: View>: View {
    let images: [KuraImage]
    let shapes: AspectRatios
    let columns: Int
    @ViewBuilder let cell: (KuraImage) -> Cell

    private let spacing: CGFloat = 8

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
    let url: URL?
    let ratio: CGFloat
    let measured: (CGFloat) -> Void
    @State private var image: UIImage?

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
            .task(id: url) { await load() }
    }

    private func load() async {
        guard let url else { return }
        if let cached = Thumbnails.shared.object(forKey: url as NSURL) {
            show(cached)
            return
        }
        guard let (data, _) = try? await URLSession.shared.data(from: url), let loaded = UIImage(data: data) else { return }
        Thumbnails.shared.setObject(loaded, forKey: url as NSURL)
        show(loaded)
    }

    private func show(_ loaded: UIImage) {
        image = loaded
        if loaded.size.height > 0 { measured(loaded.size.width / loaded.size.height) }
    }
}

private enum Thumbnails {
    nonisolated(unsafe) static let shared = NSCache<NSURL, UIImage>()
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
    @State private var copies = 0
    @State private var deleting = false

    var body: some View {
        Tile(url: library.client?.thumbnailURL(image, size: "grid"), ratio: ratio, measured: measured)
            .copyBurst(copies)
            .onTapGesture { copy() }
            .onDrag { library.dragItem(image) }
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") { copy() }
                Button("Edit", systemImage: "pencil") { edit() }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = true }
            } preview: {
                FullImage(client: library.client, image: image, ratio: ratio)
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
    let ratio: CGFloat
    @State private var data: Data?

    var body: some View {
        Group {
            if let data {
                AnimatedImage(data: data)
            } else {
                Color.secondary.opacity(0.12).overlay { ProgressView() }
            }
        }
        .frame(width: 320, height: 320 / max(ratio, 0.4))
        .task { data = try? await client?.file(image) }
    }
}
