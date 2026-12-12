import SwiftUI

enum LauncherMetrics {
    static let width: CGFloat = 720
    static let columns = 5
    static let visibleRows = 3
    static let gridInset: CGFloat = 12
    static let gridSpacing: CGFloat = 10
    static let labelSpacing: CGFloat = 10
    static let labelHeight: CGFloat = 16
    static let searchHeight: CGFloat = 64
    static let footerHeight: CGFloat = 36
    static let hairline: CGFloat = 1

    static let tileSide = (width - 2 * gridInset - CGFloat(columns - 1) * gridSpacing) / CGFloat(columns)
    static let rowHeight = tileSide + labelSpacing + labelHeight
    static let gridHeight = 2 * gridInset + CGFloat(visibleRows) * rowHeight + CGFloat(visibleRows - 1) * gridSpacing
    static let height = (searchHeight + 2 * hairline + gridHeight + footerHeight).rounded(.up)
    static let listRowHeight: CGFloat = 56
    static let listSpacing: CGFloat = 2
    static let listInset: CGFloat = 8
    static let emptyResultsHeight: CGFloat = 120

    static func height(count: Int, layout: LauncherLayout) -> CGFloat {
        guard count > 0 else { return chrome + emptyResultsHeight }
        let results: CGFloat
        switch layout {
        case .list:
            let rows = CGFloat(min(count, Int((gridHeight - 2 * listInset + listSpacing) / (listRowHeight + listSpacing))))
            results = 2 * listInset + rows * listRowHeight + (rows - 1) * listSpacing
        case .grid(let columns):
            let rows = CGFloat(min(visibleRows, (count + columns - 1) / columns))
            results = 2 * gridInset + rows * rowHeight + (rows - 1) * gridSpacing
        }
        return min(height, (chrome + results).rounded(.up))
    }

    private static let chrome = searchHeight + 2 * hairline + footerHeight
}

extension Launcher {
    var height: CGFloat {
        LauncherMetrics.height(count: page.items.count, layout: page.layout)
    }
}

struct LauncherView: View {
    static let size = CGSize(width: LauncherMetrics.width, height: LauncherMetrics.height)
    let launcher: Launcher
    @FocusState private var focused: Bool

    private var countLabel: String {
        let count = launcher.page.items.count
        guard !launcher.query.isEmpty, count > 0 else { return "" }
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
            .frame(height: LauncherMetrics.searchHeight)

            Hairline()

            LauncherResults(launcher: launcher)
                .frame(maxHeight: .infinity)

            Hairline()
            LauncherFooter(launcher: launcher, count: countLabel)
        }
        .frame(width: Self.size.width)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .overlay(alignment: .bottomTrailing) {
            if launcher.actionsOpen {
                LauncherActionPanel(launcher: launcher)
                    .padding(.trailing, LauncherActionPanel.margin)
                    .padding(.bottom, LauncherMetrics.footerHeight + LauncherMetrics.hairline + LauncherActionPanel.margin)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
            }
        }
        .animation(.snappy(duration: 0.15), value: launcher.actionsOpen)
        .onChange(of: launcher.focusRequests) { focused = true }
    }
}

private struct LauncherResults: View {
    let launcher: Launcher
    @State private var fadesBottom = false

    var body: some View {
        let items = launcher.page.items
        if items.isEmpty {
            VStack(spacing: 12) {
                Text(launcher.page.emptyTitle)
                    .font(.title3)
                    .foregroundStyle(hintColor)
                if !launcher.query.isEmpty {
                    Button("Clear Search") {
                        launcher.query = ""
                        launcher.focusSearch()
                    }
                    .buttonStyle(.plain)
                    .font(.title3)
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .labelColor).opacity(0.1), in: .capsule)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: LauncherMetrics.gridSpacing), count: columns),
                            spacing: LauncherMetrics.gridSpacing
                        ) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                                LauncherTile(item: item, highlighted: offset == launcher.highlighted)
                                    .id(item.id)
                                    .contentShape(.rect)
                                    .onTapGesture { select(offset) }
                            }
                        }
                        .padding(LauncherMetrics.gridInset)
                    }
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.containerSize.height < geometry.contentSize.height - 1
                } action: { _, more in
                    fadesBottom = more
                }
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        if fadesBottom {
                            LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                                .frame(height: LauncherMetrics.gridInset)
                        } else {
                            Color.black.frame(height: LauncherMetrics.gridInset)
                        }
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: LauncherItem
    let highlighted: Bool

    static let gifBudget = 6 << 20

    var body: some View {
        VStack(spacing: LauncherMetrics.labelSpacing) {
            picture
                .aspectRatio(1, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 10))
                .animatedBadge(item.animated, inset: 6)
                .overlay {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor, lineWidth: highlighted ? 2 : 0)
                }
            Text(item.title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .frame(height: LauncherMetrics.labelHeight)
                .foregroundStyle(highlighted ? Color.accentColor : Color(nsColor: .secondaryLabelColor))
        }
    }

    @ViewBuilder private var picture: some View {
        if let gif = item.gif {
            AnimatedImage(
                gif.image, client: gif.client, maxPixel: 256, playing: !reduceMotion, fill: true, budget: Self.gifBudget
            ) {
                Thumbnail(source: item.image, cornerRadius: 10)
            }
        } else {
            Thumbnail(source: item.image, cornerRadius: 10)
        }
    }
}

private struct Hairline: View {
    var body: some View {
        Color(nsColor: .separatorColor).frame(height: LauncherMetrics.hairline)
    }
}

private let hintColor = Color(nsColor: .secondaryLabelColor)

private struct LauncherFooter: View {
    let launcher: Launcher
    let count: String

    var body: some View {
        HStack(spacing: 18) {
            Text(launcher.message ?? count).foregroundStyle(hintColor).lineLimit(1)
            Spacer()
            if let primary = launcher.actions.first {
                KeyHint(title: primary.title, keys: LauncherShortcut.primary.label)
                KeyHint(title: "Actions", keys: LauncherShortcut.actions.label)
            }
            KeyHint(title: "Close", keys: "esc")
        }
        .font(.caption)
        .padding(.horizontal, 18)
        .frame(height: LauncherMetrics.footerHeight)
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

struct LauncherActionPanel: View {
    static let width: CGFloat = 232
    static let margin: CGFloat = 8

    let launcher: Launcher

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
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
        .frame(width: Self.width)
        .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 12))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.separator) }
    }
}
