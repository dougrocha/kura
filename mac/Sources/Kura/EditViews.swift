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

struct TagBar: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var adding = false
    @State private var draft = ""
    @State private var failure: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 6) {
            if let failure {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
            }
            ScrollView(.horizontal) {
              GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "tag")
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .glassEffect(.regular, in: .circle)
                    ForEach(image.tags, id: \.self) { tag in
                        HStack(spacing: 6) {
                            Text(tag)
                            Button { remove(tag) } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .help("Remove “\(tag)”")
                            .accessibilityLabel("Remove tag \(tag)")
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 9)
                        .padding(.vertical, 6)
                        .glassEffect(.regular, in: .capsule)
                    }
                    if adding {
                        TextField("Add tag", text: $draft)
                            .textFieldStyle(.plain)
                            .frame(width: 120)
                            .focused($focused)
                            .onSubmit(add)
                            .onExitCommand(perform: cancel)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: .capsule)
                    } else {
                        Button {
                            adding = true
                            focused = true
                        } label: {
                            Label("Add Tag", systemImage: "plus")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .help("Add a tag")
                        .accessibilityLabel("Add tag")
                    }
                }
              }
              .padding(.vertical, 2)
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(.center)
        }
        .onChange(of: focused) {
            if !focused && adding && draft.trimmingCharacters(in: .whitespaces).isEmpty { cancel() }
        }
    }

    private func cancel() {
        adding = false
        draft = ""
        failure = nil
    }

    private func add() {
        let tag = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if tag.isEmpty { return cancel() }
        guard !tag.contains(",") && !tag.contains(where: \.isNewline) else {
            failure = "A tag can't contain a comma or a line break."
            return
        }
        Task {
            if let result = await library.addTag(image, tag) {
                failure = result.message()
            } else {
                cancel()
            }
        }
    }

    private func remove(_ tag: String) {
        Task {
            failure = await library.removeTag(image, tag)?.message()
        }
    }
}

struct CaptionSection: View {
    @Environment(LibraryModel.self) private var library
    let image: KuraImage
    @State private var editing = false
    @State private var replacing = false
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                content
                if hasText || library.captions.outcomes[image.hash] != nil {
                Menu {
                    Button(hasText ? "Edit Text…" : "Add Text…") { editing = true }
                    if hasText {
                        Button(scanTitle) {
                            if isManual { replacing = true } else { run { await library.scanForText(image) } }
                        }
                        .disabled(scanning)
                        Button("Remove Text", role: .destructive) { run { await library.removeText(image) } }
                    }
                } label: {
                    Image(systemName: "text.viewfinder")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Text in this image")
                .accessibilityLabel("Text in this image")
                }
            }
            if let failure {
                Text(failure).font(.caption).foregroundStyle(.red)
            }
        }
        .frame(maxWidth: 560)
        .sheet(isPresented: $editing) { CaptionEditSheet(image: image) }
        .confirmationDialog("Replace your text?", isPresented: $replacing, titleVisibility: .visible) {
            Button("Replace", role: .destructive) { run { await library.scanForText(image) } }
        } message: {
            Text("Scanning replaces the text you wrote.")
        }
    }

    private var isManual: Bool { hasText && image.caption?.isManual == true }
    private var scanTitle: String { isManual ? "Replace with Scan…" : hasText ? "Scan Again" : "Scan for Text" }

    private var hasText: Bool { !(image.caption?.text.isEmpty ?? true) }
    private var scanning: Bool { library.captions.isScanning(image.hash) }

    @ViewBuilder private var content: some View {
        if scanning {
            Text("Scanning for text…").foregroundStyle(.secondary)
        } else if let caption = image.caption, !caption.text.isEmpty {
            ScrollView {
                Text(caption.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: 72)
            .help(caption.isManual ? "Edited by you" : "Read from the image")
            .onTapGesture(count: 2) { editing = true }
        } else {
            HStack(spacing: 8) {
                if let outcome = library.captions.outcomes[image.hash] {
                    Text(outcome.words).foregroundStyle(.secondary)
                }
                Button(library.captions.outcomes[image.hash] == nil ? "Scan for Text" : "Scan Again") {
                    run { await library.scanForText(image) }
                }
                .buttonStyle(.link)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func run(_ action: @escaping () async -> EditFailure?) {
        Task {
            failure = await action()?.message()
        }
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

