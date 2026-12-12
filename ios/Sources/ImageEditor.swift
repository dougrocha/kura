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
    @State private var fitted: CGFloat = 640
    @FocusState private var focused: Field?

    private enum Field { case name, tag, text }

    var body: some View {
        Group {
            if let image = library.image(hash: hash) {
                form(image)
            } else {
                ContentUnavailableView("Image Deleted", systemImage: "trash")
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: done) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: Self.closeSize, height: Self.closeSize)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .padding(.top, Self.top + 8)
            .padding(.trailing, Self.margin + 8)
            .accessibilityLabel("Done")
        }
        .notice(library.notice, at: .bottom) { library.dismissNotice() }
        .presentationDetents([.height(fitted)])
        .presentationDragIndicator(.visible)
        // Solid, not glass: a sheet shorter than the screen would otherwise take on the tiles' colours.
        .presentationBackground(Color(.systemGroupedBackground))
        .onDisappear { if !finished { commitAll() } }
    }

    private func done() {
        commitAll()
        finished = true
        dismiss()
    }

    private func form(_ image: KuraImage) -> some View {
        Form {
            Section {
                VStack(spacing: 16) {
                    preview(image)
                        .frame(maxWidth: .infinity, maxHeight: 360)
                    actions(image)
                }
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
                    FlowLayout(spacing: 6) {
                        ForEach(image.tags, id: \.self) { tag in
                            chip(tag, image)
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                        }
                    }
                    .padding(.vertical, 4)
                    .animation(.snappy(duration: 0.25), value: image.tags)
                }
                Label {
                    TextField("Add Tag", text: $newTag)
                        .focused($focused, equals: .tag)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { addTag(image) }
                } icon: {
                    Image(systemName: "plus").foregroundStyle(.tint)
                }
            }
            Section("Text") {
                if library.captions.isScanning(image.hash) {
                    Label {
                        Text("Scanning…").foregroundStyle(.secondary)
                    } icon: {
                        ProgressView().controlSize(.small)
                    }
                } else {
                    TextField("Text", text: $text, prompt: textPrompt(image), axis: .vertical)
                        .focused($focused, equals: .text)
                        .lineLimit(1...6)
                        .onAppear { text = image.caption?.text ?? "" }
                        .onChange(of: image.caption?.text) { if focused != .text { text = image.caption?.text ?? "" } }
                    Button(scanTitle(image), systemImage: "text.viewfinder") {
                        if image.caption?.isManual == true { replacing = true } else {
                            Task { failure = await library.scanForText(image) }
                        }
                    }
                    .confirmationDialog("Replace your text?", isPresented: $replacing, titleVisibility: .visible) {
                        Button("Replace", role: .destructive) { Task { failure = await library.scanForText(image) } }
                    } message: {
                        Text("Scanning replaces the text you wrote.")
                    }
                }
            }
            Section("Info") {
                LabeledContent("Type", value: kind(image))
                if let pixels { LabeledContent("Size", value: "\(Int(pixels.width)) × \(Int(pixels.height))") }
                if image.showsGIFBadge, let duration = facts?.duration {
                    LabeledContent("Length", value: "\(max(1, Int(duration.rounded()))) s")
                }
            }
            if let failure {
                Section {
                    Text(failure.message(for: name)).font(.footnote).foregroundStyle(.red)
                }
            }
            Section {
                Button("Delete Image", systemImage: "trash", role: .destructive) { deleting = true }
                    .foregroundStyle(.red)
                    .confirmationDialog("Delete \(image.name)?", isPresented: $deleting, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) {
                            Task {
                                await library.delete(image)
                                finished = true
                                dismiss()
                            }
                        }
                    }
            }
        }
        .contentMargins(.top, Self.top, for: .scrollContent)
        .contentMargins(.horizontal, Self.margin, for: .scrollContent)
        .contentMargins(.bottom, 8, for: .scrollContent)
        .listSectionSpacing(16)
        .environment(\.defaultMinListRowHeight, 44)
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height + $0.contentInsets.top } action: { _, height in
            if height > 0 { fitted = height }
        }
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

    private var facts: ImageFacts? { library.facts[hash] }
    private var pixels: CGSize? { facts?.size }

    private func hasText(_ image: KuraImage) -> Bool { image.caption?.text.isEmpty == false }

    private func textPrompt(_ image: KuraImage) -> Text {
        if let words = library.captions.outcomes[image.hash]?.words { return Text(words) }
        return Text("Add Text")
    }

    private func scanTitle(_ image: KuraImage) -> String {
        guard hasText(image) else { return "Scan for Text" }
        return image.caption?.isManual == true ? "Replace with Scan" : "Scan Again"
    }

    private func actions(_ image: KuraImage) -> some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button { Task { _ = await library.copy(image) } } label: {
                    Text("Copy").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                Group {
                    if let data {
                        ShareLink(item: ImageFile(data: data, name: image.name), preview: SharePreview(image.name)) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    } else {
                        Button {} label: { Image(systemName: "square.and.arrow.up") }.disabled(true)
                    }
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Share")
            }
        }
        .controlSize(.large)
        .fontWeight(.medium)
    }

    private static let margin: CGFloat = 20
    private static let top: CGFloat = 16
    private static let closeSize: CGFloat = 36
    private static let line: CGFloat = 28

    private func kind(_ image: KuraImage) -> String {
        image.showsGIFBadge ? "GIF" : image.mimeType?.split(separator: "/").last.map { $0.uppercased() } ?? "Image"
    }

    @ViewBuilder private func preview(_ image: KuraImage) -> some View {
        if loadFailed {
            ContentUnavailableView("Can't Load Image", systemImage: "exclamationmark.triangle")
        } else {
            AnimatedImage(image, client: library.client, maxPixel: 800, playing: true, badgeInset: 10, togglable: true) {
                StillImage(source: library.thumbnail(image, size: .preview))
            }
            .aspectRatio(pixels.map { $0.width / max($0.height, 1) }, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 16))
        }
    }

    private func chip(_ tag: String, _ image: KuraImage) -> some View {
        HStack(spacing: 4) {
            Text(tag)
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
                Image(systemName: "xmark.circle.fill").font(.footnote).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove tag \(tag)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: Self.line)
        .background(Color.accentColor.opacity(0.16), in: .capsule)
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
