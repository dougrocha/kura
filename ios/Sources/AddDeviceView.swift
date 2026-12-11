import SwiftUI

/// A sheet over Settings: the camera when it can scan, else the address and code, sized to what it shows.
struct AddDeviceView: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var access = CodeScanner.access
    @State private var typing: Bool
    @State private var address: String
    @State private var code = ""
    @State private var pairing = false
    @State private var paired = false
    @State private var failure: String?
    @State private var scans = 0
    @State private var height: CGFloat = 360
    @FocusState private var focus: Field?

    private enum Field { case address, code }

    init(model: DevicesModel, enterCodeFor name: String? = nil) {
        self.model = model
        _typing = State(initialValue: name != nil)
        _address = State(initialValue: name ?? "")
    }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }
    // The iPhone can't ask Tailscale who a device is, so it always pairs by code.
    private var filled: Bool { !target.isEmpty && code.count == 6 }
    private var ready: Bool { filled && !pairing }
    private var scanning: Bool { access.canScan && !typing }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if scanning { scanner } else { fields }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 20)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .frame(maxHeight: .infinity, alignment: .top)
            .navigationTitle("Add Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
        }
        .presentationDetents(scanning ? [.large] : [.height(height + Self.bar)])
        .presentationBackground(Color(.systemGroupedBackground))
        .disabled(pairing)
        .animation(.default, value: failure)
        .animation(.default, value: scanning)
        .animation(.default, value: filled)
        .sensoryFeedback(.success, trigger: paired)
        .sensoryFeedback(.error, trigger: failure) { _, new in new != nil }
        .task {
            if access == .ask { access = await CodeScanner.requestAccess() }
        }
    }

    /// The inline navigation bar and the sheet's top margin above the content.
    private static let bar: CGFloat = 72

    @ViewBuilder private var scanner: some View {
        ZStack {
            if access == .ready, failure == nil {
                CodeScanner { link in
                    guard !pairing else { return }
                    address = link.address
                    code = link.code
                    pair()
                }
                .id(scans)
            } else {
                Color.black
            }
            if let failure {
                VStack(spacing: 12) {
                    ErrorLabel(message: failure)
                    Button("Scan Again") {
                        self.failure = nil
                        scans += 1
                    }
                }
                .padding(16)
                .glassEffect(.regular, in: .rect(cornerRadius: 12))
                .padding(16)
            } else if access == .off {
                Button("Allow Camera", systemImage: "camera") {
                    if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                }
                .buttonStyle(.glass)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 20))
        Text("Open Add Device on your Mac and scan its code.")
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        Button("Enter Code", action: switchMode)
    }

    @ViewBuilder private var fields: some View {
        Text("Enter the code shown on your Mac.")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
        VStack(spacing: 0) {
            TextField("Address", text: $address, prompt: Text("Mac name or address"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
                .focused($focus, equals: .address)
                .submitLabel(.next)
                .onSubmit { focus = .code }
                .task { focus = address.isEmpty ? .address : .code }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            Divider().padding(.leading, 16)
            TextField("Code", text: $code, prompt: Text("6-digit code"))
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .monospacedDigit()
                .focused($focus, equals: .code)
                .onChange(of: code) { _, typed in
                    let digits = String(typed.filter(\.isNumber).prefix(6))
                    if digits != typed { code = digits }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
        }
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
        if let failure {
            ErrorLabel(message: failure).frame(maxWidth: .infinity, alignment: .leading)
        }
        // Pair appears once there is something to pair with, so the sheet never shows a dead button.
        if filled || pairing {
            Button(action: pair) {
                Group {
                    if pairing { ProgressView() } else { Text("Pair") }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(!ready)
            .transition(.opacity)
        } else if access.canScan {
            Button("Scan Code", action: switchMode)
        }
    }

    private func switchMode() {
        failure = nil
        typing.toggle()
        if !typing { focus = nil }
    }

    private func pair() {
        guard ready else { return }
        focus = nil
        failure = nil
        pairing = true
        Task {
            do {
                try await model.pair(target, code: code)
                paired = true
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
            pairing = false
        }
    }
}
