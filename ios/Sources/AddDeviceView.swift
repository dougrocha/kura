import CoreImage.CIFilterBuiltins
import SwiftUI

struct AddDeviceView: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var access = AddDeviceView.cameraAccess
    @State private var typing = false
    @State private var address = ""
    @State private var name = ""
    @State private var icon: DeviceIcon?
    @State private var pairing = false
    @State private var paired = false
    @State private var failure: String?
    @State private var scans = 0
    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .body) private var labelWidth: CGFloat = 76

    private enum ScanAvailability {
        case noCamera, preview, withheld
    }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }

    private var typedRequest: PairingRequest? {
        target.isEmpty ? nil : .typed(target, DeviceLabel(name: name, icon: icon?.symbol))
    }

    private var navigationTitle: String { offersScan ? "" : "Pair" }

    private static var cameraAccess: CodeScanner.Access { SampleDevices.cameraAccess ?? CodeScanner.access }

    // The simulator has no camera; sample mode shows a stand-in so the layout can be seen.
    private var scanAvailability: ScanAvailability {
        switch access {
        case .ready, .ask: .preview
        case .off, .blocked: .withheld
        case .none: SampleDevices.enabled ? .preview : .noCamera
        }
    }

    private var offersScan: Bool { scanAvailability != .noCamera }
    private var scanning: Bool { offersScan && !typing }
    private var statusOverCamera: Bool { !typeSize.isAccessibilitySize }

    var body: some View {
        NavigationStack {
            Group {
                if scanning { scanner } else { fields }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) {
                if !scanning { pairButton }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(pairing)
        .disabled(pairing)
        .animation(.default, value: failure)
        .animation(.default, value: pairing)
        .animation(.snappy, value: typing)
        .sensoryFeedback(.success, trigger: paired)
        .sensoryFeedback(.error, trigger: failure) { _, new in new != nil }
        .onChange(of: typing) { _, typing in
            failure = nil
            if !typing { focused = false }
        }
        .onChange(of: failure) { _, failure in
            if let failure { AccessibilityNotification.Announcement(failure).post() }
        }
        .task {
            if access == .ask { access = await CodeScanner.requestAccess() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { access = Self.cameraAccess }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if offersScan {
            ToolbarItem(placement: .principal) {
                Picker("Pairing Method", selection: $typing) {
                    Text("Scan").tag(false)
                    Text("Enter Address").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
        }
    }

    private var pairButton: some View {
        Button { if let typedRequest { pair(typedRequest) } } label: {
            ZStack {
                Text("Pair").opacity(pairing ? 0 : 1)
                if pairing { ProgressView() }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .disabled(typedRequest == nil || pairing)
        .accessibilityLabel(pairing ? "Pairing" : "Pair")
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var scanner: some View {
        if statusOverCamera {
            VStack(spacing: 12) {
                camera.frame(maxHeight: .infinity)
                scanHint
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 4)
        } else {
            ScrollView {
                VStack(spacing: 12) {
                    if failure == nil, scanAvailability == .preview {
                        camera.frame(height: 260)
                    }
                    status
                    scanHint
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private var scanHint: some View {
        Text("Scan the QR code from **Pair** in Kura on your Mac, or from `kura sync pair` on a computer.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
    }

    private var camera: some View {
        GeometryReader { geometry in
            ZStack {
                if access == .ready, failure == nil {
                    CodeScanner(region: Viewfinder.square(in: geometry.size)) { link in
                        guard !pairing, !typing else { return }
                        pair(.scanned(link))
                    } failed: { failure = $0 }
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
            VStack(spacing: 12) {
                ErrorLabel(message: failure)
                Button("Scan Again") {
                    self.failure = nil
                    scans += 1
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
            .background(.regularMaterial, in: .rect(cornerRadius: 16))
        } else if access == .off {
            Button("Allow Camera", systemImage: "camera") {
                if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
            }
            .buttonStyle(.borderedProminent)
        } else if access == .blocked {
            // Kura's settings can't lift a Screen Time or device management limit, so offer the address instead.
            VStack(spacing: 12) {
                Text("The camera isn't available to Kura on this iPhone.")
                    .multilineTextAlignment(.center)
                Button("Enter Address") { typing = true }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("Enter Address Instead")
            }
            .padding(16)
            .background(.regularMaterial, in: .rect(cornerRadius: 16))
        }
    }

    private var fields: some View {
        Form {
            Section {
                labelled("Address") {
                    TextField("Address", text: $address, prompt: Text(""))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit { if let typedRequest { pair(typedRequest) } }
                        .accessibilityIdentifier("Address")
                        .accessibilityHint("Enter the address of one of your devices on Tailscale.")
                        .overlay(alignment: .leading) {
                            if address.isEmpty { RotatingPlaceholder(examples: Self.addresses) }
                        }
                }
            } footer: {
                if let failure {
                    ErrorLabel(message: failure)
                } else {
                    Text("For your own devices on Tailscale. Otherwise scan the QR code.")
                }
            }
            .listRowBackground(Color(.secondarySystemGroupedBackground))
            Section("Device Details") {
                DeviceLabelRow(name: $name, icon: $icon, automatic: DeviceRow.symbol(for: target),
                               placeholder: "Name (optional)")
            }
            .listRowBackground(Color(.secondarySystemGroupedBackground))
        }
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollDismissesKeyboard(.immediately)
        .task { if !offersScan { focused = true } }
    }

    @ViewBuilder private func labelled(_ title: String, @ViewBuilder field: () -> some View) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                field()
            }
        } else {
            LabeledContent {
                field()
            } label: {
                Text(title).frame(width: labelWidth, alignment: .leading)
            }
        }
    }

    private static let addresses = ["studio-mac", "studio-mac.tail1234.ts.net", "100.101.102.103"]

    private func pair(_ request: PairingRequest) {
        guard !pairing else { return }
        focused = false
        failure = nil
        pairing = true
        AccessibilityNotification.Announcement("Pairing").post()
        Task {
            do {
                switch request {
                case .scanned(let link): try await model.pair(link)
                case .typed(let address, let label): try await model.pairOverTailscale(address, label: label)
                }
                paired = true
                dismiss()
            } catch let error as KuraError where error.needsCode {
                failure = "That device isn't one of yours on Tailscale. Scan the QR code instead."
            } catch {
                failure = error.localizedDescription
            }
            pairing = false
        }
    }
}

private enum PairingRequest {
    case scanned(PairLink)
    case typed(String, DeviceLabel)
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

private struct RotatingPlaceholder: View {
    let examples: [String]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index = 0

    var body: some View {
        ZStack(alignment: .leading) {
            Text(examples[index])
                .id(index)
                .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                        removal: .move(edge: .top).combined(with: .opacity)))
        }
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: reduceMotion) {
            guard !reduceMotion else { return }
            while true {
                do { try await Task.sleep(for: .seconds(2.2)) } catch { return }
                withAnimation(.smooth(duration: 0.45)) { index = (index + 1) % examples.count }
            }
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
        filter.message = Data("kura://pair?address=alexs-macbook-pro.local&code=482913".utf8)
        guard let image = filter.outputImage, let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }()
}
