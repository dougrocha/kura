import SwiftUI

enum CardMetrics {
    static let gap: CGFloat = 16
    static let small: CGFloat = 8
    static let corner: CGFloat = 28
    static let row: CGFloat = 56
    static let textInset: CGFloat = 20
}

struct BottomCard<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var height: CGFloat = 560

    private static var homeIndicator: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first?.keyWindow?.safeAreaInsets.bottom ?? 0
    }

    var body: some View {
        ScrollView {
            content
                .padding(CardMetrics.gap)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .ignoresSafeArea(.container, edges: .bottom)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(height - Self.homeIndicator)])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(CardMetrics.corner + CardMetrics.gap)
        .presentationBackground(Color(.secondarySystemGroupedBackground))
    }
}

struct RoundGlassButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { RoundGlassSymbol(symbol: symbol) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }
}

struct RoundGlassSymbol: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 21, weight: .medium))
            .frame(width: CardMetrics.row, height: CardMetrics.row)
            .contentShape(.circle)
            .glassEffect(.regular.interactive(), in: .circle)
    }
}

extension View {
    func mainButtonLabel() -> some View {
        font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: CardMetrics.row)
            .contentShape(.capsule)
            .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
    }

    func cardBox() -> some View {
        frame(maxWidth: .infinity, minHeight: CardMetrics.row, alignment: .leading)
            .background(Color(.quaternarySystemFill), in: .rect(cornerRadius: CardMetrics.corner))
            .contentShape(.rect)
    }
}
