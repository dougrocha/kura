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

struct IconRow: View {
    @Binding var icon: DeviceIcon?
    let automatic: DeviceIcon?
    var fill = Color(.quaternarySystemFill)

    var body: some View {
        HStack(spacing: 6) {
            ForEach(DeviceIcon.allCases) { choice in
                let selected = choice == icon ?? automatic
                Button {
                    withAnimation(.snappy(duration: 0.25)) { icon = choice }
                } label: {
                    Circle()
                        .fill(selected ? Color.primary : fill)
                        .overlay {
                            Image(systemName: choice.symbol)
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(selected ? Color(.systemBackground) : Color.primary)
                        }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choice.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(.snappy(duration: 0.25), value: automatic)
    }
}
