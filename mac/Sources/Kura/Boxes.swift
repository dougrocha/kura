import SwiftUI

enum Box {
    static let gap: CGFloat = 14
    static let small: CGFloat = 8
    static let row: CGFloat = 40
    static let corner: CGFloat = 20
    static let inset: CGFloat = 16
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

struct NameBox: View {
    @Binding var name: String
    let prompt: String
    @Binding var icon: DeviceIcon?
    let automatic: String
    var submit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        FieldBox(title: "Name", tapped: { focused = true }) {
            HStack(spacing: Box.small) {
                TextField("Name", text: $name, prompt: Text(prompt))
                    .focused($focused)
                    .onSubmit {
                        focused = false
                        submit()
                    }
                Menu {
                    Picker("Icon", selection: $icon) {
                        Label("Automatic", systemImage: automatic).tag(DeviceIcon?.none)
                        Divider()
                        ForEach(DeviceIcon.allCases) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: icon?.symbol ?? automatic).font(.system(size: 15))
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    .frame(height: Box.row)
                    .contentShape(.rect)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Choose Icon")
                .accessibilityLabel("Icon")
            }
        }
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
