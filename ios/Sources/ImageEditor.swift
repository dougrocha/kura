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
    @State private var markedTag: String?
    @State private var failure: EditFailure?
    @State private var deleting = false
    @State private var replacing = false
    @State private var copies = 0
    @State private var width: CGFloat = 350
    @FocusState private var focused: Field?

    private enum Field { case name, tag, text }

    private static let spring = SwiftUI.Animation.spring(duration: 0.45, bounce: 0.14)

    var body: some View {
        BottomCard {
            if let image = library.image(hash: hash) {
                card(image)
            } else {
                ContentUnavailableView("Image Deleted", systemImage: "trash")
            }
        }
        .notice(library.notice, at: .top) { library.dismissNotice() }
        .onDisappear { commitAll() }
    }

    private func card(_ image: KuraImage) -> some View {
        VStack(spacing: CardMetrics.gap) {
            preview(image)
            title(image)
            VStack(spacing: CardMetrics.small) {
                tags(image)
                textBox(image)
            }
            if let failure {
                Text(failure.message(for: name))
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, CardMetrics.textInset)
            }
            actions(image)
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background { Color.clear.contentShape(.rect).onTapGesture { focused = nil } }
        .animation(Self.spring, value: focused)
        .onChange(of: focused) { old, _ in
            switch old {
            case .name: commitName(image)
            case .tag: addTag(image)
            case .text: commitText(image)
            case nil: break
            }
        }
        .confirmationDialog("Delete “\(image.name)”?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    await library.delete(image)
                    dismiss()
                }
            }
        }
        .confirmationDialog("Replace your text?", isPresented: $replacing, titleVisibility: .visible) {
            Button("Replace", role: .destructive) { Task { failure = await library.scanForText(image) } }
        } message: {
            Text("Scanning replaces the text you wrote.")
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
            let shape = RoundedRectangle(cornerRadius: focused == nil ? CardMetrics.corner : 20, style: .continuous)
            let ratio = max(facts.map { $0.size.width / max($0.size.height, 1) } ?? ratio, 0.1)
            let height = min(width / ratio, focused == nil ? 400 : 120)
            AnimatedImage(image, client: library.client, maxPixel: 1100, playing: true, togglable: true) {
                StillImage(source: library.thumbnail(image, size: .preview))
            }
            .frame(width: height * ratio, height: height)
            .clipShape(shape)
            .copyBurst(copies, in: shape)
        }
    }

    private func title(_ image: KuraImage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Name", text: $name)
                .font(.title2.bold())
                .focused($focused, equals: .name)
                .submitLabel(.done)
                .onAppear { name = image.name }
                .onChange(of: image.name) { if focused != .name { name = image.name } }
            Text(info(image)).font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.horizontal, CardMetrics.textInset)
    }

    private func tags(_ image: KuraImage) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: CardMetrics.small) {
                ForEach(image.tags, id: \.self) { tag in
                    chip(tag, image).transition(.scale(scale: 0.7).combined(with: .opacity))
                }
                TextField("Add Tag", text: $newTag)
                    .focused($focused, equals: .tag)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .padding(.leading, image.tags.isEmpty ? CardMetrics.textInset - CardMetrics.small : CardMetrics.small)
                    .frame(minWidth: 120, minHeight: 40)
            }
            .padding(CardMetrics.small)
            .animation(.snappy(duration: 0.25), value: image.tags)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .cardBox()
        .clipShape(.rect(cornerRadius: CardMetrics.corner))
    }

    private func chip(_ tag: String, _ image: KuraImage) -> some View {
        let marked = markedTag == tag
        return Button {
            if marked { remove(tag, from: image) }
            withAnimation(.snappy(duration: 0.25)) { markedTag = marked ? nil : tag }
        } label: {
            Text(marked ? "Remove" : tag)
                .fontWeight(.medium)
                .lineLimit(1)
                .foregroundStyle(marked ? Color(.systemBackground) : Color.primary)
                .padding(.horizontal, 14)
                .frame(minHeight: 40)
                .background(marked ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(.tertiarySystemBackground)), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(marked ? "Remove tag \(tag)" : tag)
    }

    private func textBox(_ image: KuraImage) -> some View {
        HStack(spacing: 0) {
            Button { scan(image) } label: {
                Image(systemName: "text.viewfinder")
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
                    .frame(width: 52, height: CardMetrics.row)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(hasText(image) ? "Scan Again" : "Scan for Text")
            if library.captions.isScanning(image.hash) {
                Text("Scanning").foregroundStyle(.secondary)
            } else if !hasText(image), library.captions.outcomes[image.hash] == nil, image.caption == nil {
                Button("Scan for Text") { scan(image) }
                    .buttonStyle(.plain)
                    .fontWeight(.medium)
                    .accessibilityHidden(true)
            } else {
                TextField("Text", text: $text, prompt: Text(library.captions.outcomes[image.hash]?.words ?? "No text"), axis: .vertical)
                    .focused($focused, equals: .text)
                    .lineLimit(1...4)
                    .padding(.vertical, CardMetrics.small)
                    .padding(.trailing, CardMetrics.textInset)
                    .onAppear { text = image.caption?.text ?? "" }
                    .onChange(of: image.caption?.text) { if focused != .text { text = image.caption?.text ?? "" } }
            }
        }
        .cardBox()
    }

    private func actions(_ image: KuraImage) -> some View {
        HStack(spacing: CardMetrics.small) {
            RoundGlassButton(symbol: "trash", label: "Delete Image") { deleting = true }
            Button { copy(image) } label: { Text("Copy").mainButtonLabel() }
                .buttonStyle(.plain)
            if let data {
                ShareLink(item: ImageFile(data: data, name: image.name), preview: SharePreview(image.name)) {
                    RoundGlassSymbol(symbol: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share")
            } else {
                RoundGlassButton(symbol: "square.and.arrow.up", label: "Share") {}.disabled(true)
            }
        }
    }

    private var facts: ImageFacts? { library.facts[hash] }

    private func hasText(_ image: KuraImage) -> Bool { image.caption?.text.isEmpty == false }

    private func info(_ image: KuraImage) -> String {
        var parts = [image.mimeType?.split(separator: "/").last.map { $0.uppercased() } ?? "Image"]
        if let duration = facts?.duration { parts.append("\(max(1, Int(duration.rounded()))) s") }
        if let size = facts?.size { parts.append("\(Int(size.width)) × \(Int(size.height))") }
        return parts.joined(separator: ", ")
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
