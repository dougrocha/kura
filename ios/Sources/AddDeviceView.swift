import CoreImage.CIFilterBuiltins
import SwiftUI

struct AddDeviceView: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var path: [Way] = []
    @State private var pairing = false
    @State private var paired = false
    @State private var failure: Problem?

    private enum Way: Hashable { case scan, manual }

    private var detents: Set<PresentationDetent> {
        if typeSize.isAccessibilitySize { return [.large] }
        return path.isEmpty ? [.height(300)] : [.height(440), .large]
    }

    var body: some View {
        NavigationStack(path: $path) {
            choice
                .navigationTitle("Pair a Device")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: Way.self) { way in
                    switch way {
                    case .scan: ScanPage(pairing: pairing, failure: $failure) { pair($0) }
                    case .manual: ManualPage(pairing: pairing, failure: $failure, pair: pair)
                    }
                }
        }
        .presentationDetents(detents)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(pairing)
        .disabled(pairing)
        .animation(.default, value: failure)
        .animation(.default, value: pairing)
        .sensoryFeedback(.success, trigger: paired)
        .sensoryFeedback(.error, trigger: failure) { _, new in new != nil }
        .onChange(of: path) { failure = nil }
        .onChange(of: failure) { _, failure in
            if let failure { AccessibilityNotification.Announcement("\(failure.title). \(failure.detail)").post() }
        }
    }

    private var choice: some View {
        ScrollView {
            VStack(spacing: 12) {
                Text("Enter your other device's address, or scan the QR code from **Pair** in Kura on it.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
                Button { path = [.manual] } label: {
                    Text("Set Up Manually").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { path = [.scan] } label: {
                    Label("Pair via QR Code", systemImage: "qrcode").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func pair(_ target: String, label: DeviceLabel = DeviceLabel()) {
        guard !pairing else { return }
        failure = nil
        pairing = true
        AccessibilityNotification.Announcement("Pairing").post()
        Task {
            do {
                try await model.pair(target, label: label)
                paired = true
                dismiss()
            } catch {
                failure = .pairing(error)
            }
            pairing = false
        }
    }
}

private struct ManualPage: View {
    let pairing: Bool
    @Binding var failure: Problem?
    let pair: (String, DeviceLabel) -> Void
    @State private var entry = ""
    @State private var name = ""
    @State private var icon: DeviceIcon?
    @FocusState private var focused: Bool

    private var target: String? { DevicesModel.target(from: entry) }

    var body: some View {
        Form {
            Section("Address") {
                TextField("Address", text: $entry, prompt: Text(verbatim: "laptop or 100.101.102.103"))
                    .accessibilityIdentifier("Address")
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($focused)
                    .onSubmit(submit)
                    .onChange(of: entry) { failure = nil }
            }
            Section {
                DeviceLabelRow(name: $name, icon: $icon, automatic: DeviceRow.symbol(for: name), placeholder: "Name (optional)")
            } header: {
                Text("Device Details")
            } footer: {
                if let failure { ProblemView(problem: failure, compact: true) }
            }
            Section {
                Button(action: submit) {
                    HStack(spacing: 8) {
                        if pairing { ProgressView() }
                        Text(pairing ? "Connecting…" : "Connect")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(target == nil)
            }
        }
        .navigationTitle("Set Up Manually")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(pairing)
        .onAppear { focused = true }
    }

    private func submit() {
        if let target { pair(target, DeviceLabel(name: name, icon: icon?.rawValue)) }
    }
}

private struct ScanPage: View {
    let pairing: Bool
    @Binding var failure: Problem?
    let pair: (String) -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var access = ScanPage.cameraAccess
    @State private var scans = 0

    private static var cameraAccess: CodeScanner.Access { SampleDevices.cameraAccess ?? CodeScanner.access }

    // The simulator has no camera; sample mode shows a stand-in so the layout can be seen.
    private var showsCamera: Bool {
        switch access {
        case .ready, .ask: true
        case .off, .blocked: false
        case .none: SampleDevices.enabled
        }
    }

    private var statusOverCamera: Bool { showsCamera && !typeSize.isAccessibilitySize }

    var body: some View {
        Group {
            if statusOverCamera {
                VStack(spacing: 12) {
                    camera.frame(maxHeight: .infinity)
                    hint
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 4)
            } else {
                ScrollView {
                    VStack(spacing: 16) {
                        if showsCamera, failure == nil { camera.frame(height: 260) }
                        status
                        hint
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                }
            }
        }
        .navigationTitle("Pair via QR Code")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(pairing)
        .task {
            if access == .ask { access = await CodeScanner.requestAccess() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { access = Self.cameraAccess }
        }
    }

    private var hint: some View {
        Text("Scan the QR code from **Pair** in Kura on your other device.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var camera: some View {
        GeometryReader { geometry in
            ZStack {
                if access == .ready, failure == nil {
                    CodeScanner(region: Viewfinder.square(in: geometry.size)) { link in
                        pair(link)
                    } failed: { _ in failure = .camera }
                    .id(scans)
                } else if SampleDevices.enabled, access == .none {
                    SampleCamera()
                } else {
                    Color.black
                }
                if failure == nil, !pairing, access == .ready || SampleDevices.enabled {
                    Viewfinder().allowsHitTesting(false)
                }
                if statusOverCamera { status.padding(16) }
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(.rect(cornerRadius: 28))
    }

    @ViewBuilder private var status: some View {
        if pairing {
            ProgressView("Pairing…")
                .padding(16)
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
        } else if let failure {
            ProblemView(problem: failure) {
                Button("Try Again") {
                    self.failure = nil
                    scans += 1
                }
                .buttonStyle(.bordered)
            }
            .padding(20)
            .frame(maxWidth: 320)
            .background(.regularMaterial, in: .rect(cornerRadius: 20))
        } else if access == .off {
            VStack(spacing: 12) {
                Text("Kura needs the camera to scan the QR code.")
                    .multilineTextAlignment(.center)
                Button("Allow Camera", systemImage: "camera") {
                    if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
            .background(.regularMaterial, in: .rect(cornerRadius: 16))
        } else if access == .blocked {
            Text("The camera isn't available to Kura on this iPhone, so it can't scan the QR code. Screen Time or your organization may limit it.")
                .multilineTextAlignment(.center)
                .padding(16)
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
        } else if !showsCamera {
            Text("This iPhone has no camera to scan the QR code with.")
                .multilineTextAlignment(.center)
                .padding(16)
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
        }
    }
}

struct DeviceLabelRow: View {
    @Binding var name: String
    @Binding var icon: DeviceIcon?
    let automatic: String
    let placeholder: String

    var body: some View {
        HStack(spacing: 12) {
            Menu {
                Picker("Icon", selection: $icon) {
                    Label("Automatic", systemImage: automatic).tag(DeviceIcon?.none)
                    Section {
                        ForEach(DeviceIcon.allCases) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
                    }
                }
            } label: {
                Image(systemName: icon?.symbol ?? automatic)
                    .foregroundStyle(.tint)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .frame(width: RowIcon.side)
                    .frame(minHeight: 24)
                    .contentShape(.rect.inset(by: -10))
            }
            .accessibilityLabel("Choose Device Icon")
            .accessibilityValue(icon?.title ?? "Automatic")
            TextField("Name", text: $name, prompt: Text(placeholder))
                .accessibilityIdentifier("Name")
                .submitLabel(.done)
        }
    }
}

private struct Viewfinder: View {
    static func square(in size: CGSize) -> CGRect {
        let side = max(min(size.width, size.height) - 72, 0)
        return CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
    }

    var body: some View {
        GeometryReader { geometry in
            let square = Self.square(in: geometry.size)
            Corners(length: square.width * 0.16)
                .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                .shadow(color: .black.opacity(0.6), radius: 1.5)
                .frame(width: square.width, height: square.height)
                .position(x: square.midX, y: square.midY)
        }
    }

    private struct Corners: Shape {
        let length: CGFloat

        func path(in rect: CGRect) -> Path {
            var path = Path()
            let r: CGFloat = 14
            for (corner, dx, dy) in [(CGPoint(x: rect.minX, y: rect.minY), 1.0, 1.0), (CGPoint(x: rect.maxX, y: rect.minY), -1.0, 1.0),
                                     (CGPoint(x: rect.minX, y: rect.maxY), 1.0, -1.0), (CGPoint(x: rect.maxX, y: rect.maxY), -1.0, -1.0)] {
                path.move(to: CGPoint(x: corner.x, y: corner.y + dy * length))
                path.addLine(to: CGPoint(x: corner.x, y: corner.y + dy * r))
                path.addQuadCurve(to: CGPoint(x: corner.x + dx * r, y: corner.y), control: corner)
                path.addLine(to: CGPoint(x: corner.x + dx * length, y: corner.y))
            }
            return path
        }
    }
}

private struct SampleCamera: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.22), Color(white: 0.08)], startPoint: .top, endPoint: .bottom)
            if let qr = Self.qr {
                Image(uiImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 120, height: 120)
                    .padding(10)
                    .background(.white, in: .rect(cornerRadius: 8))
                    .rotation3DEffect(.degrees(12), axis: (x: 1, y: -0.4, z: 0))
                    .opacity(0.85)
            }
        }
    }

    private static let qr: UIImage? = {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data("kura://pair?address=100.64.0.7:7879&key=TxqcAr530fBLOlVmd4iZqrvM3e7_ABEiM0RVZneImaoAESIzRFVmd4iZqrvM3e7_".utf8)
        guard let image = filter.outputImage, let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }()
}
