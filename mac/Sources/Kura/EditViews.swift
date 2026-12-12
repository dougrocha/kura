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
        VStack(spacing: 4) {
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
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 7))
                        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5) }
                } else {
                    Button { editing = true } label: {
                        HStack(spacing: 6) {
                            Text(image.name).lineLimit(1)
                            Image(systemName: "pencil")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 7))
                        .contentShape(.rect(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .onHover { hovering = $0 }
                    .help("Click to rename")
                }
            }
            .font(.title3.weight(.semibold))
            if let failure {
                Text(failure.message(for: trimmed)).font(.callout).foregroundStyle(.red)
            }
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

struct DetailPills: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var adding = false
    @State private var draft = ""
    @State private var failure: String?
    @State private var copied = false
    @Environment(\.copyBurstFrozenAt) private var frozen
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 8) {
            FlowLayout(spacing: 8, centered: true) {
                let showsCopied = copied || frozen != nil
                ActionPill(showsCopied ? "Copied" : "Copy", systemImage: showsCopied ? "checkmark" : "doc.on.doc", prominent: true, iconOnly: true) {
                    Task {
                        await library.copy(image)
                        withAnimation(.snappy(duration: 0.2)) { copied = true }
                        try? await Task.sleep(for: .seconds(1.4))
                        withAnimation(.snappy(duration: 0.25)) { copied = false }
                    }
                }
                    .help("Copy the image (⌘C)")
                ForEach(image.tags, id: \.self) { tag in
                    TagPill(tag: tag) { remove(tag) }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                if adding {
                    HStack(spacing: 6) {
                        Image(systemName: "tag").foregroundStyle(Color.accentColor)
                        TextField("Tag", text: $draft)
                            .textFieldStyle(.plain)
                            .frame(width: 96)
                            .focused($focused)
                            .onSubmit(add)
                            .onExitCommand(perform: cancel)
                            .onAppear { focused = true }
                    }
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .frame(height: Pill.height)
                    .overlay { Capsule(style: .circular).inset(by: 0.75).stroke(Color.accentColor.opacity(0.7), lineWidth: 1.5) }
                } else {
                    ActionPill("Add Tag", systemImage: "plus") { adding = true }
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
        .onChange(of: library.pendingAction, initial: true) {
            if library.take(.addTag, for: image) { adding = true }
        }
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

enum Pill {
    static let height: CGFloat = 28
}

struct ActionPill: View {
    let title: String
    let systemImage: String
    var prominent = false
    var iconOnly = false
    let action: () -> Void
    @State private var hovering = false

    init(_ title: String, systemImage: String, prominent: Bool = false, iconOnly: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.prominent = prominent
        self.iconOnly = iconOnly
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            if prominent && iconOnly {
                Image(systemName: systemImage)
                    .font(.callout.weight(.semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(.white)
                    .frame(width: Pill.height, height: Pill.height)
                    .background(Color.accentColor.opacity(hovering ? 0.85 : 1), in: .circle)
                    .contentShape(.circle)
                    .accessibilityLabel(title)
            } else if prominent {
                Label(title, systemImage: systemImage)
                    .labelStyle(PillLabelStyle())
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: Pill.height)
                    .background(Color.accentColor.opacity(hovering ? 0.85 : 1), in: .capsule)
                    .contentShape(.capsule)
            } else {
                Label(title, systemImage: systemImage)
                    .labelStyle(PillLabelStyle())
                    .actionPill(fill: hovering ? 0.05 : 0)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct PillLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.imageScale(.medium)
            configuration.title
        }
    }
}

extension View {
    func actionPill(fill: Double = 0) -> some View {
        font(.callout)
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 12)
            .frame(height: Pill.height)
            .background(Color.primary.opacity(fill), in: .capsule)
            .overlay { Capsule(style: .circular).inset(by: 0.5).stroke(Color.primary.opacity(0.16), lineWidth: 1) }
            .contentShape(.capsule)
    }
}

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
        .background(Color.accentColor.opacity(0.16), in: .capsule)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityAction(named: "Remove tag \(tag)", remove)
    }
}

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
                .actionPill()
            } else if text.isEmpty {
                let outcome = library.captions.outcomes[image.hash]
                ActionPill(outcome == nil ? "Scan for Text" : "Scan Again", systemImage: "text.viewfinder") { scan() }
                .help(outcome?.words ?? "Read the words in this image, so search finds them")
                .contextMenu { Button("Add Text…") { editing = true } }
            } else {
                ActionPill("Show Text", systemImage: "text.quote") { showing.toggle() }
                .help("The words in this image")
                .popover(isPresented: $showing, arrowEdge: .bottom) { popover }
            }
        }
        .sheet(isPresented: $editing) { CaptionEditSheet(image: image) }
        .onChange(of: library.pendingAction, initial: true) {
            guard library.take(.scan, for: image), !scanning else { return }
            if isManual { replacing = true } else { scan() }
        }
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
                Button(image.scanTitle) {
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

extension KuraImage {
    var scanTitle: String {
        guard caption?.text.isEmpty == false else { return "Scan for Text" }
        return caption?.isManual == true ? "Replace with Scan…" : "Scan Again"
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat
    var centered = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(balanced(proposal.width ?? .infinity, subviews), subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(balanced(bounds.width, subviews), subviews)
        for (index, (subview, point)) in zip(subviews, result.points).enumerated() {
            let shift = centered ? (bounds.width - result.lineWidths[result.lines[index]]) / 2 : 0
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
                    .buttonStyle(.borderedProminent)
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

