import SwiftUI

struct ImageEditor: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    let hash: String
    let ratio: CGFloat

    @State private var data: Data?
    @State private var loadFailed = false
    @State private var name = ""
    @State private var newTag = ""
    @State private var text = ""
    @State private var failure: EditFailure?
    @State private var deleting = false
    @State private var replacing = false
    @State private var copies = 0
    @FocusState private var focused: Field?

    private enum Field { case name, tag, text }

    var body: some View {
        NavigationStack {
            if let image = library.image(hash: hash) {
                form(image)
            } else {
                ContentUnavailableView("Image Deleted", systemImage: "trash")
            }
        }
        .presentationDragIndicator(.visible)
        .onDisappear { commitAll() }
    }

    private func form(_ image: KuraImage) -> some View {
        Form {
            Section {
                preview(image)
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            Section {
                LabeledContent("Name") {
                    TextField("Name", text: $name)
                        .multilineTextAlignment(.trailing)
                        .focused($focused, equals: .name)
                        .submitLabel(.done)
                        .onAppear { name = image.name }
                        .onChange(of: image.name) { if focused != .name { name = image.name } }
                }
                LabeledContent("Tags") { tags(image) }
                LabeledContent("Text") { recognizedText(image) }
            } footer: {
                if let failure { Text(failure.message(for: name)).foregroundStyle(.red) }
            }
            Section {
                LabeledContent("Kind", value: kind(image))
                if let size = facts?.size { LabeledContent("Dimensions", value: "\(Int(size.width)) × \(Int(size.height))") }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .notice(library.notice, at: .bottom) { library.dismissNotice() }
        .toolbarVisibility(.hidden, for: .navigationBar)
        .toolbar { toolbar(image) }
        .onChange(of: focused) { old, _ in
            switch old {
            case .name: commitName(image)
            case .tag: addTag(image)
            case .text: commitText(image)
            case nil: break
            }
        }
        .task(id: hash) {
            async let facts = library.facts(for: image)
            await load(image)
            _ = await facts
        }
    }

    @ViewBuilder private func preview(_ image: KuraImage) -> some View {
        if loadFailed {
            ContentUnavailableView("Can't Load Image", systemImage: "exclamationmark.triangle")
        } else {
            let ratio = max(facts.map { $0.size.width / max($0.size.height, 1) } ?? ratio, 0.1)
            AnimatedImage(image, client: library.client, maxPixel: 1100, playing: true, togglable: true) {
                StillImage(source: library.thumbnail(image, size: .preview))
            }
            .aspectRatio(ratio, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 26))
            .copyBurst(copies, in: .rect(cornerRadius: 26))
            .frame(maxHeight: 320)
        }
    }

    private func tags(_ image: KuraImage) -> some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(image.tags, id: \.self) { tag in
                    Menu(tag) {
                        Button("Remove Tag", systemImage: "trash", role: .destructive) { remove(tag, from: image) }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(.primary)
                }
                TextField("Add Tag", text: $newTag)
                    .focused($focused, equals: .tag)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .fixedSize()
            }
            .animation(.default, value: image.tags)
        }
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.trailing)
    }

    private func recognizedText(_ image: KuraImage) -> some View {
        HStack {
            TextField("Text", text: $text, prompt: Text(library.captions.outcomes[image.hash]?.words ?? "None"), axis: .vertical)
                .multilineTextAlignment(.trailing)
                .focused($focused, equals: .text)
                .lineLimit(1...4)
                .onAppear { text = image.caption?.text ?? "" }
                .onChange(of: image.caption?.text) { if focused != .text { text = image.caption?.text ?? "" } }
            if library.captions.isScanning(image.hash) {
                ProgressView()
            } else {
                Button("Scan for Text", systemImage: "text.viewfinder") { scan(image) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .confirmationDialog("Replace your text?", isPresented: $replacing, titleVisibility: .visible) {
                        Button("Replace", role: .destructive) { Task { failure = await library.scanForText(image) } }
                    }
            }
        }
    }

    @ToolbarContentBuilder private func toolbar(_ image: KuraImage) -> some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            if let data {
                ShareLink(item: ImageFile(data: data, name: image.name), preview: SharePreview(image.name))
            } else {
                Button("Share", systemImage: "square.and.arrow.up") {}.disabled(true)
            }
        }
        ToolbarSpacer(.fixed, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Delete Image", systemImage: "trash") { deleting = true }
                .confirmationDialog("Delete “\(image.name)”?", isPresented: $deleting, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        Task {
                            await library.delete(image)
                            dismiss()
                        }
                    }
                }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Copy") { copy(image) }.buttonStyle(.glassProminent)
        }
    }

    private var facts: ImageFacts? { library.facts[hash] }

    private func hasText(_ image: KuraImage) -> Bool { image.caption?.text.isEmpty == false }

    private func kind(_ image: KuraImage) -> String {
        let format = image.mimeType?.split(separator: "/").last.map { $0.uppercased() } ?? "Image"
        guard let duration = facts?.duration else { return format }
        return "\(format), \(max(1, Int(duration.rounded()))) s"
    }

    private func copy(_ image: KuraImage) {
        Task { if await library.copy(image) { copies += 1 } }
    }

    private func scan(_ image: KuraImage) {
        if image.caption?.isManual == true, hasText(image) {
            replacing = true
        } else {
            Task { failure = await library.scanForText(image) }
        }
    }

    private func remove(_ tag: String, from image: KuraImage) {
        Task {
            failure = await library.removeTag(image, tag)
            if failure == nil {
                library.show("Removed \(tag)", actionTitle: "Undo") {
                    Task { _ = await library.addTag(image, tag) }
                }
            }
        }
    }

    private func load(_ image: KuraImage) async {
        guard data == nil, let client = library.client else { return }
        do {
            data = try await client.file(image)
        } catch {
            loadFailed = true
        }
    }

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
