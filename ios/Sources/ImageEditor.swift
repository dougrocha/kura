import SwiftUI

struct ImageEditor: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    let hash: String

    @State private var data: Data?
    @State private var loadFailed = false
    @State private var name = ""
    @State private var newTag = ""
    @State private var text = ""
    @State private var failure: EditFailure?
    @State private var deleting = false
    @State private var replacing = false
    @State private var finished = false
    @FocusState private var focused: Field?

    private enum Field { case name, tag, text }

    var body: some View {
        NavigationStack {
            Group {
                if let image = library.image(hash: hash) {
                    form(image)
                } else {
                    ContentUnavailableView("Image Deleted", systemImage: "trash")
                }
            }
            .navigationTitle("Edit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commitAll()
                        finished = true
                        dismiss()
                    }
                }
            }
            .notice(library.notice, at: .bottom) { library.dismissNotice() }
        }
        .onDisappear { if !finished { commitAll() } }
    }

    private func form(_ image: KuraImage) -> some View {
        Form {
            Section {
                preview(image)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            Section {
                actions(image)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            Section("Name") {
                TextField("Name", text: $name)
                    .focused($focused, equals: .name)
                    .submitLabel(.done)
                    .onSubmit { commitName(image) }
                    .onAppear { name = image.name }
                    .onChange(of: image.name) { if focused != .name { name = image.name } }
            }
            Section("Tags") {
                if !image.tags.isEmpty {
                    FlowLayout(spacing: 8) {
                        ForEach(image.tags, id: \.self) { tag in
                            chip(tag, image)
                        }
                    }
                    .padding(.vertical, 4)
                }
                TextField("Add tag", text: $newTag)
                    .focused($focused, equals: .tag)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { addTag(image) }
            }
            Section("Text in Image") {
                if library.captions.isScanning(image.hash) {
                    HStack {
                        ProgressView()
                        Text("Scanning for text…").foregroundStyle(.secondary)
                    }
                } else {
                    TextField("No text", text: $text, axis: .vertical)
                        .focused($focused, equals: .text)
                        .lineLimit(1...8)
                        .onAppear { text = image.caption?.text ?? "" }
                        .onChange(of: image.caption?.text) { if focused != .text { text = image.caption?.text ?? "" } }
                    if let outcome = library.captions.outcomes[image.hash] {
                        Text(outcome.words).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button(scanTitle(image), systemImage: "text.viewfinder") {
                    if image.caption?.isManual == true, hasText(image) {
                        replacing = true
                    } else {
                        Task { failure = await library.scanForText(image) }
                    }
                }
                .disabled(library.captions.isScanning(image.hash))
                if hasText(image) {
                    Button("Remove Text", systemImage: "xmark", role: .destructive) {
                        Task { failure = await library.removeText(image) }
                    }
                }
            }
            if let failure {
                Section {
                    Text(failure.message(for: name)).font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .onChange(of: focused) { old, _ in
            switch old {
            case .name: commitName(image)
            case .tag: addTag(image)
            case .text: commitText(image)
            case nil: break
            }
        }
        .confirmationDialog("Delete \(image.name)?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    await library.delete(image)
                    finished = true
                    dismiss()
                }
            }
        }
        .confirmationDialog("Replace your text?", isPresented: $replacing, titleVisibility: .visible) {
            Button("Replace", role: .destructive) { Task { failure = await library.scanForText(image) } }
        } message: {
            Text("Scanning replaces the text you wrote.")
        }
        .task(id: hash) { await load(image) }
    }

    private func hasText(_ image: KuraImage) -> Bool { image.caption?.text.isEmpty == false }

    private func scanTitle(_ image: KuraImage) -> String {
        guard hasText(image) else { return "Scan for Text" }
        return image.caption?.isManual == true ? "Replace with Scan" : "Scan Again"
    }

    private func actions(_ image: KuraImage) -> some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button("Copy", systemImage: "doc.on.doc") { Task { _ = await library.copy(image) } }
                if let data {
                    ShareLink(item: ImageFile(data: data, name: image.name), preview: SharePreview(image.name)) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Button("Share", systemImage: "square.and.arrow.up") {}.disabled(true)
                }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = true }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .labelStyle(.titleAndIcon)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func preview(_ image: KuraImage) -> some View {
        if loadFailed {
            ContentUnavailableView("Can't Load Image", systemImage: "exclamationmark.triangle")
        } else {
            AnimatedImage(image, client: library.client, maxPixel: 800, playing: true, togglable: true) {
                StillImage(source: library.thumbnail(image, size: .preview))
            }
        }
    }

    private func chip(_ tag: String, _ image: KuraImage) -> some View {
        HStack(spacing: 6) {
            Text(tag).font(.subheadline)
            Button {
                Task {
                    failure = await library.removeTag(image, tag)
                    if failure == nil {
                        library.show("Removed \(tag)", actionTitle: "Undo") {
                            Task { _ = await library.addTag(image, tag) }
                        }
                    }
                }
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
    }

    private func load(_ image: KuraImage) async {
        guard data == nil, let client = library.client else { return }
        do {
            data = try await client.file(image)
        } catch {
            loadFailed = true
        }
    }

    /// Saves what was typed and not yet entered: on blur, Done and swipe-down.
    private func commitAll() {
        guard let image = library.image(hash: hash) else { return }
        commitName(image)
        addTag(image)
        commitText(image)
    }

    private func commitText(_ image: KuraImage) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != (image.caption?.text ?? "") else { return }
        Task { failure = await library.setCaption(image, to: trimmed) }
    }

    private func commitName(_ image: KuraImage) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != image.name else {
            name = image.name
            return
        }
        Task {
            failure = await library.rename(image, to: trimmed)
            if failure != nil { return }
            name = library.image(hash: hash)?.name ?? trimmed
        }
    }

    private func addTag(_ image: KuraImage) {
        let tag = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return }
        newTag = ""
        Task { failure = await library.addTag(image, tag) }
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(bounds.width, subviews)
        for (subview, point) in zip(subviews, result.points) {
            subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var points: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), points)
    }
}

private struct ImageFile: Transferable {
    let data: Data
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .image) { file in
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: file.name)
            try file.data.write(to: url)
            return SentTransferredFile(url, allowAccessingOriginalFile: false)
        }
    }
}
