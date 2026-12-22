import SwiftUI

extension View {
    func copyBurst(_ trigger: Int, in shape: some Shape = Capsule(), color: Color = .primary) -> some View {
        modifier(CopyBurst(trigger: trigger, shape: AnyShape(shape), color: color))
    }
}

private struct CopyBurst: ViewModifier {
    let trigger: Int
    let shape: AnyShape
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clock: DrawnClock?

    private static let cell: CGFloat = 12
    private static let spread = 0.55
    private static let life = 0.45

    private var duration: TimeInterval { reduceMotion ? 0.3 : 0.65 }

    func body(content: Content) -> some View {
        content
            .overlay {
                if let clock {
                    TimelineView(.animation) { timeline in
                        let progress = min(clock.elapsed(at: timeline.date) / duration, 1)
                        Canvas { context, size in
                            draw(&context, size: size, progress: progress)
                        }
                        .onChange(of: progress == 1) { self.clock = nil }
                    }
                    .id(ObjectIdentifier(clock))
                    .clipShape(shape)
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: trigger) { clock = DrawnClock() }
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

@MainActor private final class DrawnClock {
    private static let longestFrame: TimeInterval = 1.0 / 30
    private var last: Date?
    private var drawn: TimeInterval = 0

    func elapsed(at date: Date) -> TimeInterval {
        if let last { drawn += min(max(date.timeIntervalSince(last), 0), Self.longestFrame) }
        last = date
        return drawn
    }
}
