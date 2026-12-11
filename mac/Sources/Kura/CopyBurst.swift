import SwiftUI

extension View {
    /// Plays the copy burst over this view, clipped to `shape`: the shape the view is drawn in, so the
    /// burst never spills past it. Buttons are capsules; pass the corner radius of a picture or tile.
    func copyBurst(_ trigger: Int, in shape: some Shape = Capsule(), color: Color = .primary) -> some View {
        modifier(CopyBurst(trigger: trigger, shape: AnyShape(shape), color: color))
    }
}

extension EnvironmentValues {
    /// Holds every burst still at this progress (0 to 1), for screenshots.
    @Entry var copyBurstFrozenAt: Double?
}

private struct CopyBurst: ViewModifier {
    let trigger: Int
    let shape: AnyShape
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.copyBurstFrozenAt) private var frozen
    @State private var start: Date?

    private static let cell: CGFloat = 12
    private static let spread = 0.55
    private static let life = 0.45

    private var duration: TimeInterval { reduceMotion ? 0.3 : 0.65 }

    func body(content: Content) -> some View {
        content
            .overlay {
                if let frozen {
                    Canvas { context, size in draw(&context, size: size, progress: frozen) }
                        .clipShape(shape)
                        .allowsHitTesting(false)
                } else if let start {
                    TimelineView(.animation) { timeline in
                        let progress = min(max(timeline.date.timeIntervalSince(start) / duration, 0), 1)
                        Canvas { context, size in
                            draw(&context, size: size, progress: progress)
                        }
                    }
                    .clipShape(shape)
                    .allowsHitTesting(false)
                    .task(id: start) {
                        try? await Task.sleep(for: .seconds(duration))
                        if !Task.isCancelled { self.start = nil }
                    }
                }
            }
            .onChange(of: trigger) { start = .now }
            .sensoryFeedback(.success, trigger: trigger)
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize, progress: Double) {
        let full = CGRect(origin: .zero, size: size)
        if reduceMotion {
            context.fill(Path(full), with: .color(color.opacity(0.25 * (1 - progress))))
            return
        }

        context.fill(Path(full), with: .color(color.opacity(0.12 * (1 - progress))))

        let side = Self.cell
        let columns = Int((size.width / side).rounded(.up))
        let rows = Int((size.height / side).rounded(.up))
        guard columns > 0, rows > 0 else { return }
        let gridWidth = CGFloat(columns) * side
        let gridHeight = CGFloat(rows) * side
        let origin = CGPoint(x: (size.width - gridWidth) / 2, y: (size.height - gridHeight) / 2)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let reach = max(hypot(center.x, center.y), 1)

        for row in 0..<rows {
            for column in 0..<columns {
                let mid = CGPoint(
                    x: origin.x + (CGFloat(column) + 0.5) * side,
                    y: origin.y + (CGFloat(row) + 0.5) * side
                )
                let distance = min(hypot(mid.x - center.x, mid.y - center.y) / reach, 1)
                let local = (progress - distance * Self.spread) / Self.life
                guard local > 0, local < 1 else { continue }
                let pulse = sin(local * .pi)
                let edge = side * 0.8 * pulse
                let box = CGRect(x: mid.x - edge / 2, y: mid.y - edge / 2, width: edge, height: edge)
                context.fill(
                    Path(roundedRect: box, cornerRadius: edge * 0.2),
                    with: .color(color.opacity(0.55 * pulse))
                )
            }
        }
    }
}

/// A button that copies: its label turns into "Copied" with a check for a moment, at the same width.
/// The burst is for pictures; on a text button it would cover the label.
struct CopyButton: View {
    let title: String
    let copy: () -> Void

    @State private var copies = 0
    @State private var copied = false

    init(_ title: String, copy: @escaping () -> Void) {
        self.title = title
        self.copy = copy
    }

    private static var copiedText: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark")
            Text("Copied")
        }
    }

    var body: some View {
        Button {
            copy()
            copies += 1
        } label: {
            // A plain HStack, not a Label: in a List row a Label takes the row's icon column.
            ZStack {
                Text(title).hidden()
                Self.copiedText.hidden()
                if copied {
                    Self.copiedText.transition(.opacity.combined(with: .scale(scale: 0.85)))
                } else {
                    Text(title).transition(.opacity)
                }
            }
        }
        .fixedSize()
        .sensoryFeedback(.success, trigger: copies)
        .task(id: copies) {
            guard copies > 0 else { return }
            withAnimation(.snappy(duration: 0.2)) { copied = true }
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.25)) { copied = false }
        }
    }
}
