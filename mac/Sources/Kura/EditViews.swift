import AppKit
import SwiftUI

struct NameField: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @Binding var editing: Bool
    @State private var draft = ""
    @State private var failure: EditFailure?
    @State private var hovering = false
    @FocusState private var focused: Bool

    private static let bleed: CGFloat = 8

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Group {
                if editing {
                    TextField("Name", text: $draft)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onSubmit(save)
                        .onExitCommand(perform: cancel)
                        .onAppear {
                            draft = image.name
                            focused = true
                        }
                        .onChange(of: focused) { if !focused && editing { save() } }
                        .onChange(of: draft) { failure = nil }
                        .editsImage(focused)
                } else {
                    Button { editing = true } label: { Text(image.name).lineLimit(1) }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .onHover { hovering = $0 }
                        .pointerStyle(.horizontalText)
                        .help("Click to rename")
                }
            }
            .font(.title2.bold())
            .padding(.horizontal, Self.bleed)
            .frame(height: 28)
            .background(Color(nsColor: editing || hovering ? .quaternarySystemFill : .clear), in: .rect(cornerRadius: 8))
            .padding(.horizontal, Box.inset - Self.bleed)
            if let failure { FailureLine(text: failure.message(for: trimmed)) }
        }
    }

    private func cancel() {
        failure = nil
        editing = false
    }

    private func save() {
        guard !trimmed.isEmpty, trimmed != image.name else { return cancel() }
        Task {
            failure = await library.rename(image, to: trimmed)
            if failure == nil { editing = false } else { focused = true }
        }
    }
}

private struct FailureLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Box.inset)
    }
}

private struct EditsImage: ViewModifier {
    @Environment(LibraryModel.self) private var library
    let editing: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: editing) { library.isEditing = editing }
            .onDisappear { if editing { library.isEditing = false } }
    }
}

private extension View {
    func editsImage(_ editing: Bool) -> some View { modifier(EditsImage(editing: editing)) }
}

struct TagBox: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var draft = ""
    @State private var failure: String?
    @State private var marked: String?
    @FocusState private var focused: Bool

    private static let inset = (Box.row - Box.chip) / 2

    var body: some View {
        VStack(spacing: 4) {
            FlowLayout(spacing: Self.inset) {
                ForEach(image.tags, id: \.self) { tag in
                    TagChip(tag: tag, marked: marked == tag, mark: { marked = $0 ? tag : nil }, remove: { remove(tag) })
                        .transition(.scale(scale: 0.7).combined(with: .opacity))
                }
                TextField("Add Tag", text: $draft)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .onSubmit(add)
                    .onExitCommand {
                        draft = ""
                        focused = false
                    }
                    .editsImage(focused)
                    .padding(.leading, image.tags.isEmpty ? Box.inset - Self.inset : 6)
                    .frame(minWidth: 62, maxWidth: .infinity, minHeight: Box.chip)
            }
            .padding(Self.inset)
            .boxed()
            .onTapGesture { focused = true }
            .animation(.snappy(duration: 0.25), value: image.tags)
            if let failure { FailureLine(text: failure) }
        }
        .onChange(of: focused) { if !focused { add() } }
        .onDisappear(perform: add)
        .onChange(of: draft) { failure = nil }
        .onChange(of: library.pendingAction, initial: true) {
            library.fulfillRequest(.addTag, for: image) { focused = true }
        }
    }

    private func add() {
        let tag = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return }
        guard !tag.contains(",") && !tag.contains(where: \.isNewline) else {
            failure = "A tag can't contain a comma or a line break."
            return
        }
        draft = ""
        Task { failure = await library.addTag(image, tag)?.message() }
    }

    private func remove(_ tag: String) {
        marked = nil
        Task {
            failure = await library.removeTag(image, tag)?.message()
            if failure == nil {
                library.show("Removed \(tag)", actionTitle: "Undo") {
                    Task { _ = await library.addTag(image, tag) }
                }
            }
        }
    }
}

private struct TagChip: View {
    let tag: String
    let marked: Bool
    let mark: (Bool) -> Void
    let remove: () -> Void

    var body: some View {
        Button { marked ? remove() : mark(true) } label: {
            Text(tag)
                .opacity(marked ? 0 : 1)
                .frame(minWidth: marked ? 50 : 0)
                .overlay { if marked { Text("Remove").fixedSize() } }
                .fontWeight(.medium)
                .lineLimit(1)
                .foregroundStyle(marked ? Color(nsColor: .textBackgroundColor) : .primary)
                .padding(.horizontal, 12)
                .frame(height: Box.chip)
                .background(marked ? Color.primary : Box.chipFill, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.2), value: marked)
        .onHover { if !$0, marked { mark(false) } }
        .contextMenu { Button("Remove Tag", action: remove) }
        .accessibilityLabel(marked ? "Remove tag \(tag)" : tag)
        .accessibilityAction(named: "Remove tag \(tag)", remove)
    }
}

struct TextBox: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var draft: String
    @State private var failure: String?
    @State private var writing = false
    @State private var replacing = false
    @FocusState private var focused: Bool

    init(image: KuraImage) {
        self.image = image
        _draft = State(initialValue: image.caption?.text ?? "")
    }

    private var text: String { image.caption?.text ?? "" }
    private var scanning: Bool { library.captions.isScanning(image.hash) }
    private var outcome: CaptionQueue.Outcome? { library.captions.outcomes[image.hash] }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 0) {
                Button(action: scan) {
                    Image(systemName: "text.viewfinder")
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                        .padding(.leading, Box.inset)
                        .padding(.trailing, 10)
                        .frame(height: Box.row)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(scanning)
                .help(image.scanTitle)
                .accessibilityLabel(image.scanTitle)
                content
            }
            .boxed()
            .contextMenu {
                if text.isEmpty {
                    Button("Add Text", action: write)
                } else {
                    Button("Copy Text") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
                Button(image.scanTitle, action: scan)
            }
            if let failure { FailureLine(text: failure) }
        }
        .onChange(of: text) { if !focused { draft = text } }
        .onChange(of: focused) { if !focused { save() } }
        .onDisappear(perform: save)
        .onChange(of: library.pendingAction, initial: true) {
            library.fulfillRequest(.scan, for: image) { if !scanning { scan() } }
        }
        .confirmationDialog("Replace your text?", isPresented: $replacing, titleVisibility: .visible) {
            Button("Replace", role: .destructive) { runScan() }
        } message: {
            Text("Scanning replaces the text you wrote.")
        }
    }

    @ViewBuilder private var content: some View {
        if scanning {
            Text("Scanning").foregroundStyle(.secondary)
        } else if image.caption == nil, outcome == nil, !writing {
            Button(action: scan) {
                Text("Scan for Text")
                    .frame(maxWidth: .infinity, minHeight: Box.row, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        } else {
            TextField("Text", text: $draft, prompt: Text(outcome?.words ?? "No text"), axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .focused($focused)
                .onSubmit { focused = false }
                .onExitCommand {
                    draft = text
                    focused = false
                }
                .editsImage(focused)
                .padding(.vertical, Box.small)
                .padding(.trailing, Box.inset)
        }
    }

    private func write() {
        writing = true
        Task { focused = true }
    }

    private func save() {
        let new = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if new.isEmpty { writing = false }
        guard new != text else { return }
        Task { failure = await library.setCaption(image, to: new)?.message() }
    }

    private func scan() {
        if image.caption?.isManual == true, !text.isEmpty { replacing = true } else { runScan() }
    }

    private func runScan() {
        Task { failure = await library.scanForText(image)?.message() }
    }
}

extension KuraImage {
    var scanTitle: String {
        guard caption?.text.isEmpty == false else { return "Scan for Text" }
        return caption?.isManual == true ? "Replace with Scan…" : "Scan Again"
    }
}

struct FlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(bounds.width, subviews).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let isLast = index == subviews.count - 1
            var size = subview.sizeThatFits(isLast ? .zero : .unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            if isLast, width.isFinite { size.width = width - x }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), frames)
    }
}
