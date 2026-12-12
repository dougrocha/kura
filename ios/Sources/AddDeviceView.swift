import CoreImage.CIFilterBuiltins
import SwiftUI

/// A half-height sheet. A Scan / Enter Code switch at the top swaps the camera for the address and code, at the same
/// height. Swipe down to close it.
struct AddDeviceView: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var access = CodeScanner.access
    @State private var typing: Bool
    @State private var address: String
    @State private var code = ""
    @State private var name = ""
    @State private var icon: DeviceIcon?
    @State private var pairing = false
    @State private var paired = false
    @State private var failure: String?
    @State private var scans = 0
    @FocusState private var focus: Field?
    @ScaledMetric(relativeTo: .body) private var labelWidth: CGFloat = 76

    private enum Field { case address, code }

    private let repairing: Bool

    init(model: DevicesModel, enterCodeFor name: String? = nil) {
        self.model = model
        repairing = name != nil
        _typing = State(initialValue: name != nil)
        _address = State(initialValue: name ?? "")
    }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }
    // The iPhone can't ask Tailscale who a device is, so it always pairs by code.
    private var ready: Bool { !target.isEmpty && code.count == 6 && !pairing }
    // Offered whenever the phone has a camera, even with access denied, so Allow Camera stays reachable.
    // The simulator has no camera; sample mode shows a stand-in so the layout can be seen.
    private var canScan: Bool { access != .none || SampleDevices.enabled }
    private var scanning: Bool { canScan && !typing }

    var body: some View {
        NavigationStack {
            Group {
                if scanning { scanner } else { fields }
            }
            .navigationTitle(canScan ? "" : "Add Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) {
                if !scanning { pairButton }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        // Pairing takes a moment; keep the sheet up so its result isn't lost.
        .interactiveDismissDisabled(pairing)
        .disabled(pairing)
        .animation(.default, value: failure)
        .animation(.default, value: pairing)
        .animation(.snappy, value: typing)
        .sensoryFeedback(.success, trigger: paired)
        .sensoryFeedback(.error, trigger: failure) { _, new in new != nil }
        .onChange(of: typing) { _, typing in
            failure = nil
            if !typing { focus = nil }
        }
        .onChange(of: failure) { _, failure in
            if let failure { AccessibilityNotification.Announcement(failure).post() }
        }
        .task {
            if access == .ask { access = await CodeScanner.requestAccess() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { access = CodeScanner.access }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if canScan {
            ToolbarItem(placement: .principal) {
                Picker("Pairing Method", selection: $typing) {
                    Text("Scan").tag(false)
                    Text("Enter Code").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
        }
    }

    private var pairButton: some View {
        Button { pair(target, code: code, label: DeviceLabel(name: name, icon: icon?.symbol)) } label: {
            ZStack {
                Text("Pair").opacity(pairing ? 0 : 1)
                if pairing { ProgressView() }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .disabled(!ready)
        .accessibilityLabel(pairing ? "Pairing" : "Pair")
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    // MARK: Scan

    @ViewBuilder private var scanner: some View {
        if typeSize.isAccessibilitySize {
            // Large text needs the room: keep a usable camera and let the words scroll below it.
            ScrollView {
                VStack(spacing: 12) {
                    // A message inside a clipped camera could be cut off, so it goes under it here. With nothing to
                    // show in the camera, the message takes its place so its button is in reach without scrolling.
                    if failure == nil, access == .ready || access == .ask || SampleDevices.enabled {
                        camera(showingStatus: false).frame(height: 260)
                    }
                    status
                    scanHint
                }
                .padding(.horizontal, 20)
            }
        } else {
            VStack(spacing: 12) {
                camera(showingStatus: true).frame(maxHeight: .infinity)
                scanHint
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 4)
        }
    }

    private var scanHint: some View {
        Text("Scan the code from **Add Device** on your Mac, or from `kura sync pair` on a computer.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
    }

    private func camera(showingStatus: Bool) -> some View {
        GeometryReader { geometry in
            ZStack {
                if access == .ready, failure == nil {
                    CodeScanner(region: Viewfinder.square(in: geometry.size)) { link in
                        // A scan pairs with its own address and code, and leaves anything typed alone.
                        guard !pairing, !typing else { return }
                        pair(link.address, code: link.code)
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
                if showingStatus { status.padding(16) }
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(.rect(cornerRadius: 28))
    }

    /// Pairing, a failed scan, or why the camera is off, with what to do about it.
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
            // Kura's settings can't lift a Screen Time or device management limit, so offer the code instead.
            VStack(spacing: 12) {
                Text("The camera isn't available to Kura on this iPhone.")
                    .multilineTextAlignment(.center)
                Button("Enter Code") { typing = true }
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)
            .background(.regularMaterial, in: .rect(cornerRadius: 16))
        }
    }

    // MARK: Enter Code

    private var fields: some View {
        Form {
            Section {
                labelled("Address") {
                    TextField("Address", text: $address, prompt: Text(""))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .focused($focus, equals: .address)
                        .submitLabel(.next)
                        .onSubmit { focus = .code }
                        .accessibilityIdentifier("Address")
                        .accessibilityHint("Enter the address shown on the other device.")
                        .overlay(alignment: .leading) {
                            if address.isEmpty { RotatingPlaceholder(examples: Self.addresses) }
                        }
                }
                labelled("Code") {
                    TextField("Code", text: $code, prompt: Text("6 digits"))
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .monospacedDigit()
                        .focused($focus, equals: .code)
                        .accessibilityIdentifier("Code")
                        .onChange(of: code) { _, typed in
                            let digits = String(typed.filter { $0.isASCII && $0.isNumber }.prefix(6))
                            if digits != typed { code = digits }
                        }
                }
            } footer: {
                if let failure {
                    ErrorLabel(message: failure)
                } else {
                    Text("Find both under **Add Device** in Kura on your Mac, or run `kura sync pair` on a computer.")
                }
            }
            .listRowBackground(Color(.secondarySystemGroupedBackground))
            // A device being paired again keeps its name and icon on its own page, so nothing here can overwrite them.
            if !repairing {
                Section("Device Details") {
                    // Until pairing, the address is the best guess at the name the device will give itself.
                    DeviceLabelRow(name: $name, icon: $icon, automatic: DeviceRow.symbol(for: target),
                                   placeholder: "Name (optional)")
                }
                .listRowBackground(Color(.secondarySystemGroupedBackground))
            }
        }
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollDismissesKeyboard(.immediately)
        .toolbar {
            // Only the number pad lacks a key to finish with.
            ToolbarItemGroup(placement: .keyboard) {
                if focus == .code {
                    Spacer()
                    Button("Done") { focus = nil }
                }
            }
        }
        .task {
            if repairing { focus = .code } else if !canScan { focus = .address }
        }
    }

    /// A field with its label beside it, or above it at the largest text sizes so the field keeps its width.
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

    /// The forms an address can take, shown in turn while the field is empty.
    private static let addresses = ["192.168.1.20", "studio-mac.local", "studio-mac.tail1234.ts.net", "kura.example.com:7879"]

    private func pair(_ address: String, code: String, label: DeviceLabel = DeviceLabel()) {
        guard !pairing else { return }
        focus = nil
        failure = nil
        pairing = true
        AccessibilityNotification.Announcement("Pairing").post()
        Task {
            do {
                try await model.pair(address, code: code, label: label)
                paired = true
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
            pairing = false
        }
    }
}

/// An icon and a name on one line: how this iPhone shows a paired device. The icon menu starts on Automatic, which
/// guesses from the name.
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
                // Just the icon, in the column the other rows use, so the row stays as slim as its text. The tap
                // area reaches past the icon to fill the row.
                Image(systemName: icon?.symbol ?? automatic)
                    .foregroundStyle(.tint)
                    .frame(width: RowIcon.side)
                    .frame(minHeight: 24)
                    // At least 44 points each way, reaching into the row's own padding rather than adding height.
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

/// Placeholder text that cycles through examples: each one rises and fades out as the next rises into place.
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

/// Corner brackets that frame where the code should go. The scanner reads only inside the same square.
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

/// What the camera might see in the simulator: a QR code on a screen across the desk.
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
