import SwiftUI

struct ContentView: View {
    @Environment(LibraryModel.self) private var library
    @FocusState private var searchFocused: Bool
    @State private var choosingFiles = false
    @State private var dropTargeted = false
    @State private var deleting: KuraImage?

    var body: some View {
        @Bindable var library = library
        NavigationSplitView {
            List(library.visibleImages, selection: $library.selection) { image in
                ImageRow(image: image)
                    .onDrag { library.dragItem(image) }
            }
            // Act on the rows SwiftUI passes: a right-clicked row needn't be selected.
            .contextMenu(forSelectionType: KuraImage.ID.self) { ids in
                let image = library.image(in: ids)
                Button("Copy") { Task { await library.copy(image) } }
                Divider()
                Button("Rename") {
                    library.selection = image?.id
                    library.requestRename()
                }
                .disabled(image == nil)
                Button("Delete…", role: .destructive) { deleting = image }
                    .disabled(image == nil)
            } primaryAction: { ids in
                Task { await library.pick(library.image(in: ids)) }
            }
            // The copy downloads the file, so it can't hand SwiftUI providers
            // synchronously. SwiftUI may clear the clipboard for the empty
            // answer, so a failed copy restores what was there.
            .onCopyCommand {
                let snapshot = Pasteboard.snapshot()
                Task { await library.copy(restoring: snapshot) }
                return []
            }
            .onPasteCommand(of: NewImage.acceptedTypes) { providers in
                add(providers)
            }
            .overlay {
                if !library.searchText.isEmpty && library.visibleImages.isEmpty {
                    ContentUnavailableView.search(text: library.searchText)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let message = library.searchError {
                    SearchFallbackLine(message: message) { library.retrySearch() }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
            }
            .onKeyPress("/") {
                library.focusSearch()
                return .handled
            }
            // An even 8 pt under the search field instead of the sidebar's default gap.
            .background(TightListTop())
            .searchable(text: $library.searchText, placement: .sidebar, prompt: "Search")
            .searchFocused($searchFocused)
            .onSubmit(of: .search) { Task { await library.pickBestMatch() } }
            .onChange(of: library.searchRequests) { searchFocused = true }
            .onChange(of: searchFocused) { library.isSearching = searchFocused }
            .navigationSplitViewColumnWidth(min: 220, ideal: 280)
        } detail: {
            ZStack {
                if let image = library.selected {
                    ImageDetail(image: image)
                } else if !library.cantOpen && !library.isOpening {
                    if library.images.isEmpty {
                        ContentUnavailableView {
                            Text("No Images Yet")
                        } actions: {
                            Button("Add Images…") { choosingFiles = true }
                        }
                    } else {
                        Text("No Image Selected").foregroundStyle(.secondary)
                    }
                }
            }
            .overlay { status }
            .notice(library.notice, at: .top) { library.dismissNotice() }
        }
        .onDrop(of: NewImage.acceptedTypes, isTargeted: $dropTargeted) { providers in
            add(providers)
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .background(Color.accentColor.opacity(0.08), in: .rect(cornerRadius: 14))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await library.add(urls.map(NewImage.file)) }
        }
        .onChange(of: library.addRequests) { choosingFiles = true }
        .onChange(of: library.deleteRequests) {
            if deleting == nil { deleting = library.selected }
        }
        .confirmationDialog(
            "Delete “\(deleting?.name ?? "")”?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { image in
            Button("Delete", role: .destructive) { Task { await library.delete(image) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes the image and its tags from your library. This can't be undone.")
        }
        .overlay(alignment: .bottomTrailing) { UpdatePill() }
        .navigationTitle("Kura")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    choosingFiles = true
                } label: {
                    Label("Add Images", systemImage: "plus")
                }
                .help("Add images (⌘O). You can also drop or paste them.")
                .disabled(library.client == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await library.copy() }
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .help("Copy the image (⌘C). Return copies and hides Kura.")
                .disabled(library.selected == nil)
            }
        }
    }

    private func add(_ providers: [NSItemProvider]) {
        Task { await library.add(await NewImage.load(providers)) }
    }

    private var subtitle: String {
        if library.isStarting { return "Starting…" }
        if library.pendingAdds > 0 { return "Adding \(library.pendingAdds)…" }
        if let progress = library.captions.progress {
            return "Scanning text \(progress.done + 1) of \(progress.total)…"
        }
        let total = library.images.count
        let shown = library.visibleImages.count
        return library.searchText.isEmpty ? "\(total.formatted()) images" : "\(shown.formatted()) of \(total.formatted())"
    }

    @ViewBuilder private var status: some View {
        if library.cantOpen, let error = library.error {
            ContentUnavailableView {
                Label("Can't Open Library", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { Task { await library.retry() } }
                    .buttonStyle(.borderedProminent)
            }
            .background(.background)
        } else if library.isOpening {
            ProgressView("Opening library…")
        }
    }
}

struct ImageRow: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let image: KuraImage
    @State private var hovering = false
    @State private var hoverPlays = false

    var body: some View {
        HStack(spacing: 10) {
            CopyPlaying(image) { copied in
                AnimatedImage(
                    image, client: library.client, maxPixel: 128,
                    playing: copied || (!reduceMotion && hoverPlays), fill: true, badgeInset: 3, compactBadge: true
                ) {
                    Thumbnail(source: library.thumbnail(image, size: .grid), cornerRadius: 8)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(.rect(cornerRadius: 8))
            .burstOnCopy(image, cornerRadius: 8)

            // A row with no tags centres its name beside the thumbnail; the row keeps its height.
            VStack(alignment: .leading, spacing: 1) {
                Text(image.name).lineLimit(1)
                if let subtitle {
                    subtitle
                        .font(.subheadline)
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: 40)
        .accessibilityLabel(image.showsGIFBadge ? "\(image.name), GIF" : image.name)
        .onHover { hovering = $0 }
        .task(id: hovering) {
            guard hovering else { return hoverPlays = false }
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { hoverPlays = true }
        }
    }
}

extension ImageRow {
    private var subtitle: Text? {
        image.subtitle(library.snippets[image.id]).map { Text($0) }
    }
}

struct Thumbnail: View {
    let source: ThumbnailSource?
    let cornerRadius: CGFloat
    @State private var loaded: CGImage?

    var body: some View {
        Color.secondary.opacity(0.15)
            .overlay {
                if let loaded {
                    Image(decorative: loaded, scale: 2).resizable().scaledToFill()
                }
            }
            .clipShape(.rect(cornerRadius: cornerRadius))
            .task(id: source) {
                guard let source else { return }
                loaded = ThumbnailLoader.cached(source, maxPixel: 128)
                if loaded == nil { loaded = await ThumbnailLoader.load(source, maxPixel: 128) }
            }
    }
}

struct PreviewImage: View {
    let source: ThumbnailSource?
    @State private var loaded: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let loaded {
                Image(decorative: loaded, scale: 2).resizable().scaledToFit()
            } else if failed {
                ContentUnavailableView("Can't Load Preview", systemImage: "exclamationmark.triangle")
            } else {
                ProgressView()
            }
        }
        .task(id: source) {
            guard let source else { return }
            loaded = await ThumbnailLoader.load(source, maxPixel: source.pixels)
            failed = loaded == nil
        }
    }
}

struct ImageDetail: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var duration: Double?
    @State private var pixels: CGSize?
    @State private var renaming: String?

    init(image: KuraImage, renaming: Bool = false) {
        self.image = image
        _renaming = State(initialValue: renaming ? image.hash : nil)
    }

    /// "PNG, 1200 × 800" or "GIF, 4 s, 480 × 270".
    private var info: String {
        let kind = image.showsGIFBadge ? "GIF" : image.mimeType?.split(separator: "/").last.map { $0.uppercased() } ?? "Image"
        var parts = [kind]
        if image.showsGIFBadge, let duration { parts.append("\(max(1, Int(duration.rounded()))) s") }
        if let pixels { parts.append("\(Int(pixels.width)) × \(Int(pixels.height))") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        // One centred column: the picture, its name, one quiet line saying what it is, then the pills.
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            AnimatedImage(
                image, client: library.client, maxPixel: 1000, playing: true, badgeInset: 10, togglable: true,
                loaded: { duration = $0.duration }
            ) {
                PreviewImage(source: library.thumbnail(image, size: .preview))
            }
            // Shaped like the picture once its size is known, so the badge sits on its corner
            // and the name right under it.
            .aspectRatio(pixels.map { $0.width / max($0.height, 1) }, contentMode: .fit)
            .clipShape(.rect(cornerRadius: pixels == nil ? 0 : 10))
            // On the picture itself, before it is centred in the full width.
            .burstOnCopy(image, cornerRadius: pixels == nil ? 0 : 10)
            .frame(maxWidth: .infinity, maxHeight: pixels == nil ? .infinity : nil)
            .layoutPriority(1)
            .padding(.bottom, 16)
            NameField(image: image, editing: Binding(
                get: { renaming == image.hash },
                set: { renaming = $0 ? image.hash : nil }
            ))
            .id(image.hash)
            Text(info)
                .font(.subheadline)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .padding(.top, 2)
                .padding(.bottom, 16)
            DetailPills(image: image).id(image.hash)
                .frame(maxWidth: 560)
            Spacer(minLength: 0)
        }
        // Room under the pills as well as over the picture, so the name and pills never press on the edge.
        .padding(.horizontal, 32)
        .padding(.top, 28)
        .padding(.bottom, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: image.hash) { duration = nil }
        .onChange(of: library.renameRequests) { renaming = library.selected?.hash }
        .task(id: image.hash) { pixels = await PixelSize.load(image, client: library.client) }
    }
}

private struct BurstOnCopy: ViewModifier {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    let cornerRadius: CGFloat
    @State private var copies = 0

    func body(content: Content) -> some View {
        content
            .copyBurst(copies, in: .rect(cornerRadius: cornerRadius))
            .onChange(of: library.lastCopy) { _, copy in
                if copy?.hash == image.hash { copies += 1 }
            }
    }
}

extension View {
    /// The burst on a picture, in the picture's own rounded shape.
    func burstOnCopy(_ image: KuraImage, cornerRadius: CGFloat) -> some View {
        modifier(BurstOnCopy(image: image, cornerRadius: cornerRadius))
    }
}

/// Pulls the list up so its first row sits 8 pt under the search field: the sidebar list otherwise
/// starts its rows 10 pt below its own top, on top of the search field's margin.
private struct TightListTop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let table = Self.table(near: view) else { return }
            table.enclosingScrollView?.additionalSafeAreaInsets.top = -10
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    private static func table(near view: NSView) -> NSTableView? {
        var ancestor = view.superview
        while let current = ancestor {
            if let table = current.firstSubview(of: NSTableView.self) { return table }
            ancestor = current.superview
        }
        return nil
    }
}

private extension NSView {
    func firstSubview<T: NSView>(of type: T.Type) -> T? {
        for subview in subviews {
            if let match = subview as? T ?? subview.firstSubview(of: type) { return match }
        }
        return nil
    }
}
