import SwiftUI

struct RenameSheet: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    let image: KuraImage
    @State private var name: String
    @State private var failure: EditFailure?
    @State private var saving = false
    @FocusState private var focused: Bool

    init(image: KuraImage) {
        self.image = image
        _name = State(initialValue: image.name)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !trimmed.isEmpty && trimmed != image.name && !saving }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename Image").font(.headline)
            TextField("Name", text: $name)
                .focused($focused)
                .onSubmit(save)
                .onChange(of: name) { failure = nil }
            if let failure {
                Text(failure.message(for: trimmed))
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Rename", action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { focused = true }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        Task {
            failure = await library.rename(image, to: trimmed)
            saving = false
            if failure == nil { dismiss() }
        }
    }
}

/// Under the picture: its tags, then Add Tag, then the text in it, as one centred row of
/// pills that wraps to a second line only when it has to.
struct DetailPills: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var adding = false
    @State private var draft = ""
    @State private var failure: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 8) {
            FlowLayout(spacing: 8, centered: true) {
                ForEach(image.tags, id: \.self) { tag in
                    TagPill(tag: tag) { remove(tag) }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                if adding {
                    TextField("Tag", text: $draft)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .frame(width: 96)
                        .focused($focused)
                        .onSubmit(add)
                        .onExitCommand(perform: cancel)
                        .onAppear { focused = true }
                        .padding(.horizontal, 12)
                        .frame(height: Pill.height)
                        .pill()
                } else {
                    Button { adding = true } label: {
                        Label("Add Tag", systemImage: "plus").pillLabel()
                    }
                    .buttonStyle(.plain)
                    .help("Add a tag")
                }
                TextPill(image: image, failure: $failure)
            }
            .animation(.snappy(duration: 0.25), value: image.tags)
            .animation(.snappy(duration: 0.2), value: adding)
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.red)
            }
        }
        .onChange(of: focused) {
            if !focused && adding { draft.trimmingCharacters(in: .whitespaces).isEmpty ? cancel() : add() }
        }
        .onChange(of: draft) { failure = nil }
    }

    private func cancel() {
        adding = false
        draft = ""
    }

    private func add() {
        let tag = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if tag.isEmpty { return cancel() }
        guard !tag.contains(",") && !tag.contains(where: \.isNewline) else {
            failure = "A tag can't contain a comma or a line break."
            return
        }
        draft = ""
        Task {
            failure = await library.addTag(image, tag)?.message()
            focused = true
        }
    }

    private func remove(_ tag: String) {
        Task { failure = await library.removeTag(image, tag)?.message() }
    }
}

/// The one pill shape under the picture: 28 pt high, a capsule, callout text.
enum Pill {
    static let height: CGFloat = 28
}

extension View {
    func pill() -> some View {
        background(Color.primary.opacity(0.06), in: .capsule)
            .glassEffect(.regular, in: .capsule)
    }

    /// A pill button's label: secondary text and icon.
    func pillLabel() -> some View {
        font(.callout)
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            .padding(.horizontal, 12)
            .frame(height: Pill.height)
            .contentShape(.capsule)
            .pill()
    }
}

/// One tag. Its remove button shows while the pointer is on it.
private struct TagPill: View {
    let tag: String
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Text(tag).foregroundStyle(Color(nsColor: .labelColor))
            if hovering {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .help("Remove “\(tag)”")
                .transition(.opacity)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: Pill.height)
        .pill()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityAction(named: "Remove tag \(tag)", remove)
    }
}

/// "Scan for Text" until the image has text, then "Text": a popover shows it, with Copy, Edit and Scan Again.
private struct TextPill: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @Binding var failure: String?
    @State private var showing = false
    @State private var editing = false
    @State private var replacing = false

    private var text: String { image.caption?.text ?? "" }
    private var isManual: Bool { !text.isEmpty && image.caption?.isManual == true }
    private var scanning: Bool { library.captions.isScanning(image.hash) }

    var body: some View {
        Group {
            if scanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Scanning…")
                }
                .pillLabel()
            } else if text.isEmpty {
                let outcome = library.captions.outcomes[image.hash]
                Button { scan() } label: {
                    Label(outcome == nil ? "Scan for Text" : "Scan Again", systemImage: "text.viewfinder").pillLabel()
                }
                .buttonStyle(.plain)
                .help(outcome?.words ?? "Read the words in this image, so search finds them")
                .contextMenu { Button("Add Text…") { editing = true } }
            } else {
                Button { showing.toggle() } label: {
                    Label("Text", systemImage: "text.viewfinder").pillLabel()
                }
                .buttonStyle(.plain)
                .help("The words in this image")
                .popover(isPresented: $showing, arrowEdge: .bottom) { popover }
            }
        }
        .sheet(isPresented: $editing) { CaptionEditSheet(image: image) }
        .confirmationDialog("Replace your text?", isPresented: $replacing, titleVisibility: .visible) {
            Button("Replace", role: .destructive) { run { await library.scanForText(image) } }
        } message: {
            Text("Scanning replaces the text you wrote.")
        }
    }

    private var popover: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                Text(text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    showing = false
                }
                Button("Edit…") {
                    showing = false
                    editing = true
                }
                Spacer(minLength: 8)
                Button(isManual ? "Replace with Scan…" : "Scan Again") {
                    showing = false
                    if isManual { replacing = true } else { scan() }
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 300)
    }

    private func scan() { run { await library.scanForText(image) } }

    private func run(_ action: @escaping () async -> EditFailure?) {
        Task { failure = await action()?.message() }
    }
}

/// Lays its children out in rows, wrapping when a row is full.
struct FlowLayout: Layout {
    var spacing: CGFloat
    var centered = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(bounds.width, subviews)
        for (index, (subview, point)) in zip(subviews, result.points).enumerated() {
            // Centred: each line is shifted by half of the room it leaves.
            let shift = centered ? (bounds.width - result.lineWidths[result.lines[index]]) / 2 : 0
            subview.place(at: CGPoint(x: bounds.minX + shift + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews)
        -> (size: CGSize, points: [CGPoint], lines: [Int], lineWidths: [CGFloat])
    {
        var points: [CGPoint] = [], lines: [Int] = [], lineWidths: [CGFloat] = [0]
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
                lineWidths.append(0)
            }
            points.append(CGPoint(x: x, y: y))
            lines.append(lineWidths.count - 1)
            lineWidths[lineWidths.count - 1] = x + size.width
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), points, lines, lineWidths)
    }
}

struct CaptionEditSheet: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    let image: KuraImage
    @State private var text: String
    @State private var failure: EditFailure?
    @State private var saving = false

    init(image: KuraImage) {
        self.image = image
        _text = State(initialValue: image.caption?.text ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Text in “\(image.name)”").font(.headline)
            Text("Search finds this text. Leave it empty if the image has none.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 120)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            if let failure {
                Text(failure.message()).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(saving)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func save() {
        saving = true
        Task {
            failure = await library.setCaption(image, to: text)
            saving = false
            if failure == nil { dismiss() }
        }
    }
}

