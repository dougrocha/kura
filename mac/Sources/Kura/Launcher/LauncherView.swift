import SwiftUI

struct LauncherView: View {
    static let size = CGSize(width: 720, height: 520)
    let launcher: Launcher
    @FocusState private var focused: Bool

    private var countLabel: String {
        let count = launcher.page.items.count
        let noun = launcher.page.title.lowercased()
        return "\(count) \(count == 1 && noun.hasSuffix("s") ? String(noun.dropLast()) : noun)"
    }

    var body: some View {
        @Bindable var launcher = launcher
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if launcher.stack.count > 1 {
                    Text(launcher.page.title)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: .capsule)
                } else {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 22))
                        .foregroundStyle(launcher.query.isEmpty ? Color(nsColor: .secondaryLabelColor) : .accentColor)
                }
                TextField(launcher.page.placeholder, text: $launcher.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 22))
                    .focused($focused)
                    .onKeyPress(phases: [.down, .repeat]) { press in
                        let command = LauncherCommand.from(
                            key: press.key, modifiers: press.modifiers, layout: launcher.page.layout)
                        return launcher.handle(command) ? .handled : .ignored
                    }
                Text(countLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !launcher.query.isEmpty {
                    Button {
                        launcher.query = ""
                        focused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 18)

            Divider().opacity(0.5)

            LauncherResults(launcher: launcher)
                .frame(maxHeight: .infinity)

            Divider().opacity(0.5)
            LauncherFooter(launcher: launcher)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .overlay(alignment: .bottomTrailing) {
            if launcher.actionsOpen {
                LauncherActionPanel(launcher: launcher)
                    .padding(.trailing, 16)
                    .padding(.bottom, 44)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
            }
        }
        .animation(.snappy(duration: 0.15), value: launcher.actionsOpen)
        .onChange(of: launcher.focusRequests) { focused = true }
    }
}

private struct LauncherResults: View {
    let launcher: Launcher

    var body: some View {
        let items = launcher.page.items
        if items.isEmpty {
            if launcher.query.isEmpty {
                ContentUnavailableView(
                    launcher.page.emptyTitle, systemImage: "photo.on.rectangle.angled",
                    description: Text("Images you add to Kura show up here."))
            } else {
                ContentUnavailableView(launcher.page.emptyTitle, systemImage: "magnifyingglass")
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    switch launcher.page.layout {
                    case .list:
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                                LauncherRow(item: item, highlighted: offset == launcher.highlighted)
                                    .id(item.id)
                                    .contentShape(.rect)
                                    .onTapGesture { select(offset) }
                            }
                        }
                        .padding(8)
                    case .grid(let columns):
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                                LauncherTile(item: item, highlighted: offset == launcher.highlighted)
                                    .id(item.id)
                                    .contentShape(.rect)
                                    .onTapGesture { select(offset) }
                            }
                        }
                        .padding(12)
                    }
                }
                .onChange(of: launcher.highlighted) {
                    if let id = launcher.current?.id { scroller.scrollTo(id) }
                }
            }
        }
    }

    private func select(_ offset: Int) {
        launcher.highlight(offset)
        launcher.handle(.primary)
    }
}

private struct LauncherRow: View {
    let item: LauncherItem
    let highlighted: Bool

    var body: some View {
        HStack(spacing: 12) {
            Thumbnail(source: item.image, cornerRadius: 10).frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.headline).lineLimit(1)
                if let subtitle = item.subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(highlighted ? .white.opacity(0.8) : .secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(highlighted ? .white : .primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(highlighted ? Color.accentColor : .clear, in: .rect(cornerRadius: 10))
    }
}

private struct LauncherTile: View {
    let item: LauncherItem
    let highlighted: Bool

    var body: some View {
        VStack(spacing: 10) {
            Thumbnail(source: item.image, cornerRadius: 10)
                .aspectRatio(1, contentMode: .fit)
                .animatedBadge(item.animated, inset: 6)
                .overlay {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor, lineWidth: highlighted ? 2 : 0)
                }
            Text(item.title)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(Color(nsColor: highlighted ? .labelColor : .secondaryLabelColor))
        }
    }
}

private struct LauncherFooter: View {
    let launcher: Launcher

    var body: some View {
        HStack(spacing: 12) {
            if let message = launcher.message {
                Text(message).foregroundStyle(.secondary).lineLimit(1)
            } else if let current = launcher.current {
                Text(current.title).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let primary = launcher.actions.first {
                KeyHint(title: primary.title, keys: LauncherShortcut.primary.label)
                HintDivider()
                KeyHint(title: "Actions", keys: LauncherShortcut.actions.label)
                HintDivider()
            }
            KeyHint(title: "Close", keys: "esc")
        }
        .font(.caption)
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
    }
}

private struct HintDivider: View {
    var body: some View {
        Divider().frame(height: 10).opacity(0.5)
    }
}

private struct KeyHint: View {
    let title: String
    let keys: String

    var body: some View {
        HStack(spacing: 6) {
            Text(title).fontWeight(.medium).foregroundStyle(.secondary)
            Keycap(keys)
        }
    }
}

private struct LauncherActionPanel: View {
    let launcher: Launcher

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let current = launcher.current {
                Text(current.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
            }
            ForEach(Array(launcher.actions.enumerated()), id: \.element.id) { offset, action in
                let highlighted = offset == launcher.actionHighlighted
                HStack(spacing: 10) {
                    Image(systemName: action.systemImage).frame(width: 18)
                    Text(action.title)
                    Spacer(minLength: 20)
                    if let label = (offset == 0 ? .primary : offset == 1 ? .secondary : action.shortcut)?.label {
                        Keycap(label)
                    }
                }
                .foregroundStyle(action.isDestructive ? .red : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(highlighted ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 8))
                .contentShape(.rect)
                .onTapGesture { launcher.run(offset) }
            }
        }
        .padding(6)
        .frame(width: 300)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.9), in: .rect(cornerRadius: 12))
        .background(.thickMaterial, in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.separator) }
    }
}
