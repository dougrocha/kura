import SwiftUI

enum Box {
    static let gap: CGFloat = 14
    static let small: CGFloat = 8
    static let row: CGFloat = 40
    static let corner: CGFloat = 20
    static let inset: CGFloat = 16
    static let chip: CGFloat = 28

    static let chipFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.14) : .white
    })
}

extension View {
    func boxed() -> some View {
        frame(maxWidth: .infinity, minHeight: Box.row, alignment: .leading)
            .background(Color(nsColor: .quaternarySystemFill), in: .rect(cornerRadius: Box.corner, style: .continuous))
            .contentShape(.rect(cornerRadius: Box.corner))
    }

    func wideButton(prominent: Bool = false) -> some View {
        modifier(WideButton(prominent: prominent))
    }
}

private struct WideButton: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        let shaped = content.buttonSizing(.flexible).buttonBorderShape(.capsule).controlSize(.extraLarge)
        if prominent { shaped.buttonStyle(.glassProminent) } else { shaped.buttonStyle(.glass) }
    }
}

struct RoundButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { RoundSymbol(symbol: symbol) }
            .roundButton()
            .help(label)
            .accessibilityLabel(label)
    }
}

struct RoundSymbol: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol).fontWeight(.medium).frame(width: 20, height: 20)
    }
}

extension View {
    func roundButton() -> some View {
        buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.extraLarge)
    }
}

struct FieldBox<Content: View>: View {
    let title: String
    var tapped: () -> Void = {}
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) {
            Text(title)
                .fontWeight(.medium)
                .frame(width: 72, alignment: .leading)
                .accessibilityHidden(true)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .textFieldStyle(.plain)
        .padding(.horizontal, Box.inset)
        .boxed()
        .onTapGesture(perform: tapped)
    }
}

struct IconRow: View {
    @Binding var icon: DeviceIcon?
    let automatic: DeviceIcon?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(DeviceIcon.allCases) { choice in
                if choice != DeviceIcon.allCases.first { Spacer(minLength: 4) }
                IconChoice(choice: choice, selected: choice == icon ?? automatic) {
                    withAnimation(.snappy(duration: 0.25)) { icon = choice }
                }
            }
        }
        .animation(.snappy(duration: 0.25), value: automatic)
    }
}

private struct IconChoice: View {
    let choice: DeviceIcon
    let selected: Bool
    let choose: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: choose) {
            Image(systemName: choice.symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(selected ? Color(nsColor: .textBackgroundColor) : .primary)
                .frame(width: Box.row, height: Box.row)
                .background(selected ? Color.primary : Color(nsColor: hovering ? .tertiarySystemFill : .quaternarySystemFill), in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(choice.title)
        .accessibilityLabel(choice.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct BoxPage<Content: View>: View {
    var spacing: CGFloat = 20
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: spacing) { content }
                .padding(20)
                .frame(maxWidth: SettingsView.paneMaxWidth)
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

struct BoxSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Box.small) {
            Text(title).font(.headline).padding(.horizontal, Box.inset).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider().padding(.horizontal, Box.inset) }
                        row
                            .padding(.horizontal, Box.inset)
                            .padding(.vertical, Box.small)
                            .frame(maxWidth: .infinity, minHeight: Box.row, alignment: .leading)
                    }
                }
            }
            .boxed()
        }
    }
}

struct BoxLine<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            content.fixedSize()
        }
    }
}

struct BoxToggle: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        BoxLine(title: title) {
            Toggle(title, isOn: $isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
    }
}
