import SwiftUI

struct ScanBox: View {
    let reveal: Reveal
    @Binding var failure: Problem?
    let found: (ScannedCode) -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var access = ScanBox.cameraAccess

    private static var cameraAccess: CodeScanner.Access { SampleDevices.cameraAccess ?? CodeScanner.access }

    private var samples: Bool { SampleDevices.enabled && access == .none }

    var body: some View {
        ZStack {
            Color.clear.aspectRatio(1, contentMode: .fit)
            if let failure {
                help {
                    ProblemView(problem: failure) {
                        Button("Try Again") { withAnimation { self.failure = nil } }.buttonStyle(.bordered)
                    }
                }
            } else {
                switch access {
                case .ready: camera { CodeScanner(found: found) { _ in failure = .camera } }
                case .ask: camera { Color.black }
                case .none where samples: camera { SampleCamera(found: found) }
                case .off:
                    help {
                        Text("Kura needs the camera to scan the QR code.")
                        Button("Allow Camera", systemImage: "camera") {
                            if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                case .blocked:
                    help {
                        Text("The camera isn't available to Kura on this iPhone, so it can't scan the QR code. Screen Time or your organization may limit it.")
                    }
                case .none:
                    help { Text("This iPhone has no camera to scan the QR code with.") }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color(.quaternarySystemFill))
        .clipShape(.rect(cornerRadius: CardMetrics.corner))
        .task {
            if access == .ask { access = await CodeScanner.requestAccess() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { access = Self.cameraAccess }
        }
    }

    private func help(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 12, content: content)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: 340)
            .transition(.opacity)
    }

    private func camera(@ViewBuilder _ picture: () -> some View) -> some View {
        let seen = reveal > .seen
        return Color.black
            .overlay(content: picture)
            .overlay {
                Rectangle().fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(reveal < .pictures ? 0.45 : 1))
                    .environment(\.colorScheme, .dark)
                    .opacity(seen ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .overlay {
                Brackets(radius: seen ? 28 : 44)
                    .stroke(.white, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                    .frame(width: seen ? 194 : 244, height: seen ? 194 : 244)
                    .allowsHitTesting(false)
            }
            .aspectRatio(1, contentMode: .fit)
    }
}

private struct Brackets: Shape {
    var radius: CGFloat

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let leg = radius + 6
        for (right, bottom) in [(false, false), (true, false), (false, true), (true, true)] {
            let corner = CGPoint(x: right ? rect.maxX : rect.minX, y: bottom ? rect.maxY : rect.minY)
            let down = CGPoint(x: corner.x, y: corner.y + (bottom ? -leg : leg))
            path.move(to: CGPoint(x: corner.x + (right ? -leg : leg), y: corner.y))
            path.addArc(tangent1End: corner, tangent2End: down, radius: radius)
            path.addLine(to: down)
        }
        return path
    }
}

private struct SampleCamera: View {
    let found: (ScannedCode) -> Void
    private static let link = "kura://pair?address=100.64.0.7:7879&key=TxqcAr530fBLOlVmd4iZqrvM3e7_ABEiM0RVZneImaoAESIzRFVmd4iZqrvM3e7_"
    private static let picture = QRCode.image(of: link)

    var body: some View {
        GeometryReader { geometry in
            let place = CGPoint(x: geometry.size.width * 0.54, y: geometry.size.height * 0.47)
            Button {
                found(ScannedCode(link: Self.link, center: place, side: 130, angle: .degrees(-6)))
            } label: {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.34), Color(white: 0.13)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    if let picture = Self.picture {
                        Image(uiImage: picture)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 130, height: 130)
                            .padding(10)
                            .background(.white, in: .rect(cornerRadius: 10))
                            .padding(26)
                            .background(Color(white: 0.07), in: .rect(cornerRadius: 14))
                            .rotationEffect(.degrees(-6))
                            .position(place)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Camera")
        }
    }
}
