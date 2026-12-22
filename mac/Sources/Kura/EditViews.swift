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

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 2) {
            Group {
                if editing {
                    Text(draft.isEmpty ? "Name" : draft)
                        .lineLimit(1)
                        .padding(.horizontal, 24)
                        .hidden()
                        .frame(minWidth: 200, maxWidth: 320)
                        .fixedSize(horizontal: true, vertical: false)
                        .overlay {
                            TextField("Name", text: $draft)
                                .textFieldStyle(.plain)
                                .multilineTextAlignment(.center)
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
                        }
                } else {
                    Button { editing = true } label: { Text(image.name).lineLimit(1) }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .onHover { hovering = $0 }
                        .pointerStyle(.horizontalText)
                        .help("Click to rename")
                }
            }
            .font(.title3.weight(.semibold))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(Color(nsColor: editing || hovering ? .quaternarySystemFill : .clear), in: .rect(cornerRadius: 8))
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
        Text(text).font(.subheadline).foregroundStyle(.red)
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

struct DetailPills: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var adding = false
    @State private var draft = ""
    @State private var failure: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: Box.small) {
            FlowLayout(spacing: Box.small) {
                CopyPill(image: image)
                ForEach(image.tags, id: \.self) { tag in
                    TagPill(tag: tag) { remove(tag) }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                if adding {
                    TextField("Tag", text: $draft)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        .frame(width: 84)
                        .focused($focused)
                        .onSubmit(add)
                        .onExitCommand(perform: cancel)
                        .onAppear { focused = true }
                        .editsImage(focused)
                        .pill(outlined: true)
                } else {
                    Button { adding = true } label: {
                        if image.tags.isEmpty {
                            Text("Add Tag").pill(outlined: true)
                        } else {
                            Image(systemName: "plus").fontWeight(.medium).roundPill(outlined: true)
                        }
                    }
                    .buttonStyle(PillButton())
                    .help("Add a tag")
                    .accessibilityLabel("Add Tag")
                }
                TextPill(image: image, failure: $failure)
            }
            .animation(.snappy(duration: 0.25), value: image.tags)
            .animation(.snappy(duration: 0.2), value: adding)
            if let failure { FailureLine(text: failure) }
        }
        .onChange(of: focused) {
            if !focused && adding { draft.trimmingCharacters(in: .whitespaces).isEmpty ? cancel() : add() }
        }
        .onDisappear(perform: add)
        .onChange(of: draft) { if !draft.isEmpty { failure = nil } }
        .onChange(of: library.pendingAction, initial: true) {
            library.fulfillRequest(.addTag, for: image) { adding = true }
        }
    }

    private func cancel() {
        adding = false
        draft = ""
    }

    private func add() {
        let tag = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return cancel() }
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

private enum Pill {
    static let height: CGFloat = 28
}

private struct PillButton: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? -0.1 : hovering ? -0.04 : 0)
            .onHover { hovering = $0 }
    }
}

private extension View {
    func pill(_ fill: Color = .clear, outlined: Bool = false) -> some View {
        font(.callout)
            .padding(.horizontal, 12)
            .frame(height: Pill.height)
            .pillShape(fill, outlined: outlined)
    }

    func roundPill(_ fill: Color = .clear, outlined: Bool = false) -> some View {
        font(.callout).frame(width: Pill.height, height: Pill.height).pillShape(fill, outlined: outlined)
    }

    private func pillShape(_ fill: Color, outlined: Bool) -> some View {
        background(fill, in: .capsule)
            .background(outlined ? AnyShapeStyle(.background) : AnyShapeStyle(.clear), in: .capsule)
            .overlay { if outlined { Capsule(style: .circular).inset(by: 0.5).stroke(Color.primary.opacity(0.16), lineWidth: 1) } }
            .contentShape(.capsule)
    }
}

private struct CopyPill: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var copied = false

    var body: some View {
        Button {
            Task {
                await library.copy(image)
                withAnimation(.snappy(duration: 0.2)) { copied = true }
                try? await Task.sleep(for: .seconds(1.4))
                withAnimation(.snappy(duration: 0.25)) { copied = false }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .fontWeight(.semibold)
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(.white)
                .roundPill(.accentColor)
        }
        .buttonStyle(PillButton())
        .help("Copy the image (⌘C)")
        .accessibilityLabel("Copy")
    }
}

private struct TagPill: View {
    let tag: String
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        Text(tag)
            .lineLimit(1)
            .frame(maxWidth: 200)
            .fixedSize()
            .mask(alignment: .trailing) {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: hovering ? 7 : 0)
                    Color.clear.frame(width: hovering ? 2 : 0)
                }
            }
            .pill(.accentColor.opacity(0.16))
            .overlay(alignment: .trailing) {
                if hovering {
                    Button(action: remove) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 17, height: Pill.height)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Remove “\(tag)”")
                    .transition(.opacity)
                }
            }
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .contextMenu { Button("Remove Tag", action: remove) }
            .accessibilityAction(named: "Remove tag \(tag)", remove)
    }
}

private struct TextPill: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @Binding var failure: String?
    @State private var showing = false
    @State private var replacing = false

    private var text: String { image.caption?.text ?? "" }
    private var scanning: Bool { library.captions.isScanning(image.hash) }

    var body: some View {
        Group {
            if scanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Scanning")
                }
                .pill(outlined: true)
            } else {
                let outcome = library.captions.outcomes[image.hash]
                Button { text.isEmpty ? scan() : showing.toggle() } label: {
                    Text(text.isEmpty ? (outcome == nil ? "Scan for Text" : "Scan Again") : "Show Text").pill(outlined: true)
                }
                .buttonStyle(PillButton())
                .help(text.isEmpty ? outcome?.words ?? "Read the words in this image" : "The words in this image")
                .contextMenu { if text.isEmpty { Button("Add Text") { showing = true } } }
            }
        }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            TextPopover(text: text, scanTitle: image.scanTitle, scan: scan) { new in
                run { await library.setCaption(image, to: new) }
            }
        }
        .onChange(of: library.pendingAction, initial: true) {
            library.fulfillRequest(.scan, for: image) { if !scanning { scan() } }
        }
        .confirmationDialog("Replace your text?", isPresented: $replacing, titleVisibility: .visible) {
            Button("Replace", role: .destructive, action: runScan)
        } message: {
            Text("Scanning replaces the text you wrote.")
        }
    }

    private func scan() {
        if image.caption?.isManual == true, !text.isEmpty { replacing = true } else { runScan() }
    }

    private func runScan() { run { await library.scanForText(image) } }

    private func run(_ action: @escaping () async -> EditFailure?) {
        Task { failure = await action()?.message() }
    }
}

private struct TextPopover: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    let scanTitle: String
    let scan: () -> Void
    let save: (String) -> Void
    @State private var draft: String
    @FocusState private var focused: Bool

    init(text: String, scanTitle: String, scan: @escaping () -> Void, save: @escaping (String) -> Void) {
        self.text = text
        self.scanTitle = scanTitle
        self.scan = scan
        self.save = save
        _draft = State(initialValue: text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Text", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...10)
                .focused($focused)
                .editsImage(focused)
                .onExitCommand {
                    draft = text
                    dismiss()
                }
            HStack(spacing: Box.small) {
                Button("Copy Text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(draft, forType: .string)
                    dismiss()
                }
                .disabled(draft.isEmpty)
                Spacer(minLength: Box.small)
                Button(scanTitle) {
                    draft = text
                    dismiss()
                    scan()
                }
            }
        }
        .padding(16)
        .frame(width: 280)
        .onDisappear {
            let new = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            if new != text { save(new) }
        }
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
        arrange(balanced(proposal.width ?? .infinity, subviews), subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(balanced(bounds.width, subviews), subviews)
        for (index, (subview, point)) in zip(subviews, result.points).enumerated() {
            let shift = (bounds.width - result.lineWidths[result.lines[index]]) / 2
            subview.place(at: CGPoint(x: bounds.minX + shift + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func balanced(_ width: CGFloat, _ subviews: Subviews) -> CGFloat {
        guard width.isFinite else { return width }
        let lines = arrange(width, subviews).lineWidths.count
        guard lines > 1 else { return width }
        var low: CGFloat = 0, high = width
        while high - low > 1 {
            let mid = (low + high) / 2
            if arrange(mid, subviews).lineWidths.count > lines { low = mid } else { high = mid }
        }
        return high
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
