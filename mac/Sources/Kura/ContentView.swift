import SwiftUI

struct ContentView: View {
    @Environment(LibraryModel.self) private var library
    @FocusState private var searchFocused: Bool
    @State private var choosingFiles = false
    @State private var dropTargeted = false
    @State private var deleting: KuraImage?

    static let sidebarWidth: CGFloat = 260
    static let detailMinimumWidth: CGFloat = 440
    static let sidebarRange: ClosedRange<CGFloat> = 220...(minimum.width - detailMinimumWidth)
    static let minimum = CGSize(width: 760, height: 480)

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
                Group {
                    Button("Rename") {
                        library.selection = image?.id
                        library.requestRename()
                    }
                    Button("Add Tag") {
                        library.selection = image?.id
                        library.request(.addTag)
                    }
                    Button(image?.scanTitle ?? "Scan for Text") {
                        library.selection = image?.id
                        library.request(.scan)
                    }
                    Divider()
                    Button("Delete…", role: .destructive) { deleting = image }
                }
                .disabled(image == nil)
            } primaryAction: { ids in
                Task { await library.pick(library.image(in: ids)) }
            }
            // onCopyCommand must answer synchronously, but the copy needs the file downloaded, and SwiftUI
            // may clear the clipboard for the empty answer, so a failed copy puts back what was there.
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
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                }
            }
            .onKeyPress("/") {
                library.focusSearch()
                return .handled
            }
            .searchable(text: $library.searchText, placement: .sidebar, prompt: "Search")
            .searchFocused($searchFocused)
            .onSubmit(of: .search) { Task { await library.pickBestMatch() } }
            .onChange(of: library.searchRequests) { searchFocused = true }
            .onChange(of: searchFocused) { library.isSearching = searchFocused }
            .sidebarStaysOpen(width: Self.sidebarWidth, in: Self.sidebarRange)
        } detail: {
            ZStack {
                if let image = library.selected {
                    ImageDetail(image: image)
                } else if !library.cantOpen && !library.isOpening {
                    if library.images.isEmpty {
                        ContentUnavailableView {
                            Label("No Images Yet", systemImage: "photo.on.rectangle")
                        } description: {
                            Text("Drop, paste or choose images to add them.")
                        } actions: {
                            Button("Add Images…") { choosingFiles = true }
                                .buttonStyle(.borderedProminent)
                        }
                    } else {
                        ContentUnavailableView("No Image Selected", systemImage: "photo")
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
        .navigationTitle(subtitle)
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
        if library.cantOpen, library.error != nil {
            ContentUnavailableView {
                Label(Problem.library.title, systemImage: Problem.library.symbol)
            } description: {
                Text(Problem.library.detail)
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
    @AppStorage(GIFPlayback.key) private var playback = GIFPlayback.selected
    let image: KuraImage
    @State private var hovering = false
    @State private var hoverPlays = false

    private var rowPlays: Bool {
        switch playback {
        case .always: true
        case .selected: hoverPlays
        case .never: false
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            CopyPlaying(image) { copied in
                AnimatedImage(
                    image, client: library.client, maxPixel: 128,
                    playing: copied || (!reduceMotion && rowPlays), fill: true, badgeInset: 3, compactBadge: true
                ) {
                    Thumbnail(source: library.thumbnail(image, size: .grid), cornerRadius: 8)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(.rect(cornerRadius: 8))
            .burstOnCopy(image, cornerRadius: 8)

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
    @AppStorage(GIFPlayback.key) private var playback = GIFPlayback.selected
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var renaming: String?

    private var facts: ImageFacts? { library.facts[image.hash] }
    private var pixels: CGSize? { facts?.size }

    private var info: String {
        var parts = image.showsGIFBadge ? [] : [image.mimeType?.split(separator: "/").last.map { $0.uppercased() } ?? "Image"]
        if image.showsGIFBadge, let duration = facts?.duration { parts.append("\(max(1, Int(duration.rounded()))) s") }
        if let pixels { parts.append("\(Int(pixels.width)) × \(Int(pixels.height))") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            AnimatedImage(
                image, client: library.client, maxPixel: 1000, playing: true, badgeInset: 10, togglable: true,
                autoplay: playback != .never
            ) {
                PreviewImage(source: library.thumbnail(image, size: .preview))
            }
            .aspectRatio(pixels.map { $0.width / max($0.height, 1) }, contentMode: .fit)
            .clipShape(.rect(cornerRadius: pixels == nil ? 0 : 10))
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
        .padding(.horizontal, 32)
        .padding(.top, 28)
        .padding(.bottom, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: library.renameRequests) { renaming = library.selected?.hash }
        .task(id: image.hash) { _ = await library.facts(for: image) }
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
    func burstOnCopy(_ image: KuraImage, cornerRadius: CGFloat) -> some View {
        modifier(BurstOnCopy(image: image, cornerRadius: cornerRadius))
    }
}
