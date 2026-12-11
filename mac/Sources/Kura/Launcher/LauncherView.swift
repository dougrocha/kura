import SwiftUI

struct LauncherView: View {
    static let size = CGSize(width: 720, height: 520)
    let launcher: Launcher
    @FocusState private var focused: Bool

    /// How many match, only while a query narrows the list.
    private var countLabel: String {
        guard !launcher.query.isEmpty else { return "" }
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
                        .font(.title2)
                        .foregroundStyle(launcher.query.isEmpty ? Color(nsColor: .secondaryLabelColor) : .accentColor)
                }
                TextField(launcher.page.placeholder, text: $launcher.query)
                    .textFieldStyle(.plain)
                    .font(.title2)
                    .focused($focused)
                    .onKeyPress(phases: [.down, .repeat]) { press in
                        let command = LauncherCommand.from(
                            key: press.key, modifiers: press.modifiers, layout: launcher.page.layout)
                        return launcher.handle(command) ? .handled : .ignored
                    }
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

            Hairline()

            LauncherResults(launcher: launcher)
                .frame(maxHeight: .infinity)

            Hairline()
            LauncherFooter(launcher: launcher, count: countLabel)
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
                Text(launcher.page.emptyTitle)
                    .font(.title3)
                    .foregroundStyle(hintColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(launcher.page.emptyTitle)
                    .font(.title3)
                    .foregroundStyle(hintColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                // The last row fades into the footer instead of being cut by it.
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 12)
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
                    Text(subtitle).font(.caption).foregroundStyle(highlighted ? .white.opacity(0.8) : hintColor).lineLimit(1)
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
                .fontWeight(highlighted ? .semibold : .regular)
                .foregroundStyle(Color(nsColor: .labelColor).opacity(highlighted ? 1 : 0.8))
        }
    }
}

/// A full-width rule, as faint in dark mode as in light.
private struct Hairline: View {
    var body: some View {
        Color(nsColor: .separatorColor).frame(height: 1)
    }
}

/// Footer and hint text: always the system's secondary label colour, which reads on the glass in both modes.
private let hintColor = Color(nsColor: .secondaryLabelColor)

private struct LauncherFooter: View {
    let launcher: Launcher
    let count: String

    var body: some View {
        HStack(spacing: 12) {
            Text(launcher.message ?? count).foregroundStyle(hintColor).lineLimit(1)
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
        Color(nsColor: .separatorColor).frame(width: 1, height: 12)
    }
}

private struct KeyHint: View {
    let title: String
    let keys: String

    var body: some View {
        HStack(spacing: 6) {
            Text(title).fontWeight(.medium).foregroundStyle(hintColor)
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
                    .foregroundStyle(hintColor)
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
