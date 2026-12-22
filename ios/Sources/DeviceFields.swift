import SwiftUI

struct FieldRow<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            Text(title)
                .fontWeight(.medium)
                .frame(minWidth: 80, alignment: .leading)
                .accessibilityHidden(true)
            content
        }
    }
}

struct FieldBox<Content: View>: View {
    let title: String
    let tapped: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        FieldRow(title: title) { content }
            .padding(.horizontal, CardMetrics.textInset)
            .padding(.vertical, 8)
            .cardBox()
            .onTapGesture(perform: tapped)
    }
}

struct IconMenu: View {
    @Binding var icon: DeviceIcon?
    let automatic: String

    var body: some View {
        Menu {
            Picker("Icon", selection: $icon) {
                Label("Automatic", systemImage: automatic).tag(DeviceIcon?.none)
                Section {
                    ForEach(DeviceIcon.allCases) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon?.symbol ?? automatic).font(.system(size: 19, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(Color(.label))
            .frame(minWidth: 44, minHeight: 22, alignment: .trailing)
            .contentShape(.rect.inset(by: -12))
        }
        .accessibilityLabel("Choose Device Icon")
        .accessibilityValue(icon?.title ?? "Automatic")
    }
}
