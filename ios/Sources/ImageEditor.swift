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
    @State private var duration: Double?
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
        // The close button floats over the sheet, over the picture's corner, outside the form's rows.
        .overlay(alignment: .topTrailing) {
            Button(action: done) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .padding(.top, 26)
            .padding(.trailing, 26)
            .accessibilityLabel("Done")
        }
        .notice(library.notice, at: .bottom) { library.dismissNotice() }
        .onDisappear { if !finished { commitAll() } }
    }

    private func done() {
        commitAll()
        finished = true
        dismiss()
    }

    private func form(_ image: KuraImage) -> some View {
        Form {
            // The picture starts right under the grabber.
            Section {
                preview(image)
                    .frame(maxWidth: .infinity, maxHeight: 320)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            Section {
                actions(image)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            // One card, as on the Mac: a title on the left of each row, its content after it.
            Section {
                row("Name") {
                    TextField("Name", text: $name)
                        .focused($focused, equals: .name)
                        .submitLabel(.done)
                        .onSubmit { commitName(image) }
                        .onAppear { name = image.name }
                        .onChange(of: image.name) { if focused != .name { name = image.name } }
                }
                row("Tags") {
                    FlowLayout(spacing: 6) {
                        ForEach(image.tags, id: \.self) { tag in
                            chip(tag, image)
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                        }
                        TextField("Add tag", text: $newTag)
                            .focused($focused, equals: .tag)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit { addTag(image) }
                            .frame(width: 100, height: Self.line)
                    }
                    .animation(.snappy(duration: 0.25), value: image.tags)
                }
                row("Text") {
                    if library.captions.isScanning(image.hash) {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Scanning…").foregroundStyle(.secondary)
                        }
                    } else {
                        TextField(library.captions.outcomes[image.hash]?.words ?? "None", text: $text, axis: .vertical)
                            .focused($focused, equals: .text)
                            .lineLimit(1...6)
                            .onAppear { text = image.caption?.text ?? "" }
                            .onChange(of: image.caption?.text) { if focused != .text { text = image.caption?.text ?? "" } }
                    }
                } trailing: {
                    if library.captions.isScanning(image.hash) {
                        EmptyView()
                    } else if hasText(image) {
                        Menu {
                            Button(scanTitle(image), systemImage: "text.viewfinder") {
                                if image.caption?.isManual == true { replacing = true } else {
                                    Task { failure = await library.scanForText(image) }
                                }
                            }
                            Button("Remove", systemImage: "xmark", role: .destructive) {
                                Task { failure = await library.removeText(image) }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: Self.line)
                                .contentShape(.rect)
                        }
                        .accessibilityLabel("Text in this image")
                    } else {
                        Button("Scan") { Task { failure = await library.scanForText(image) } }
                            .buttonStyle(.bordered)
                            .tint(.primary)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                    }
                }
                row("Info") {
                    Text(info(image)).foregroundStyle(.secondary)
                }
            }
            if let failure {
                Section {
                    Text(failure.message(for: name)).font(.footnote).foregroundStyle(.red)
                }
            }
            Section {
                Button("Delete Image", role: .destructive) { deleting = true }
            }
        }
        .contentMargins(.top, 16, for: .scrollContent)
        .listSectionSpacing(20)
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

    /// Copy is what you came for; Share sits beside it. Delete is the last row of the sheet.
    private func actions(_ image: KuraImage) -> some View {
        HStack(spacing: 10) {
            Button { Task { _ = await library.copy(image) } } label: {
                actionLabel("Copy", "doc.on.doc")
            }
            .buttonStyle(.borderedProminent)
            Group {
                if let data {
                    ShareLink(item: ImageFile(data: data, name: image.name), preview: SharePreview(image.name)) {
                        actionLabel("Share", "square.and.arrow.up")
                    }
                } else {
                    Button {} label: { actionLabel("Share", "square.and.arrow.up") }.disabled(true)
                }
            }
            .buttonStyle(.bordered)
        }
        .buttonBorderShape(.capsule)
        .controlSize(.large)
    }

    private func actionLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(title)
        }
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity)
    }

    private static let line: CGFloat = 28

    /// A card row: the title in a fixed column, then the content, then an optional control.
    private func row<Content: View, Trailing: View>(
        _ title: String, @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title).frame(width: 48, height: Self.line, alignment: .leading)
            content().frame(maxWidth: .infinity, minHeight: Self.line, alignment: .leading)
            trailing().frame(height: Self.line)
        }
    }

    /// "PNG, 1200 × 800" or "GIF, 4 s, 480 × 270".
    private func info(_ image: KuraImage) -> String {
        let gif = image.showsGIFBadge
        var parts = [gif ? "GIF" : image.mimeType?.split(separator: "/").last.map { $0.uppercased() } ?? "Image"]
        if gif, let duration { parts.append("\(max(1, Int(duration.rounded()))) s") }
        if let size = data.flatMap(PixelSize.of) { parts.append("\(Int(size.width)) × \(Int(size.height))") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder private func preview(_ image: KuraImage) -> some View {
        if loadFailed {
            ContentUnavailableView("Can't Load Image", systemImage: "exclamationmark.triangle")
        } else {
            AnimatedImage(image, client: library.client, maxPixel: 800, playing: true, togglable: true,
                          loaded: { duration = $0.duration }) {
                StillImage(source: library.thumbnail(image, size: .preview))
            }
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
        .background(Color(.tertiarySystemFill), in: .capsule)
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
