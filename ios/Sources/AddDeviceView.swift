import SwiftUI

/// A page in Settings: the camera when it can scan, else the address and code, with Pair in the top corner.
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
    @FocusState private var focus: Field?

    private enum Field { case address, code }

    init(model: DevicesModel, enterCodeFor name: String? = nil) {
        self.model = model
        _typing = State(initialValue: name != nil)
        _address = State(initialValue: name ?? "")
    }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }
    // The iPhone can't ask Tailscale who a device is, so it always pairs by code.
    private var ready: Bool { !target.isEmpty && code.count == 6 && !pairing }
    private var scanning: Bool { access.canScan && !typing }

    var body: some View {
        Group {
            if scanning { scanner } else { fields }
        }
        .navigationTitle("Add Device")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !scanning {
                ToolbarItem(placement: .confirmationAction) {
                    if pairing {
                        ProgressView()
                    } else {
                        Button("Pair", action: pair)
                            .buttonStyle(.glassProminent)
                            .disabled(!ready)
                    }
                }
            }
        }
        .disabled(pairing)
        .animation(.default, value: failure)
        .animation(.default, value: scanning)
        .sensoryFeedback(.success, trigger: paired)
        .sensoryFeedback(.error, trigger: failure) { _, new in new != nil }
        .task {
            if access == .ask { access = await CodeScanner.requestAccess() }
        }
    }

    private var scanner: some View {
        VStack(spacing: 16) {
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
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(16)
                    .background(.regularMaterial, in: .rect(cornerRadius: 16))
                    .padding(16)
                } else if access == .off {
                    Button("Allow Camera", systemImage: "camera") {
                        if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 20))
            Text("Scan the code in Add Device on your Mac.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Enter Code", action: switchMode)
                .buttonStyle(.bordered)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .background(Color(.systemGroupedBackground))
    }

    private var fields: some View {
        Form {
            Section {
                TextField("Address", text: $address, prompt: Text("Mac name or address"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .focused($focus, equals: .address)
                    .submitLabel(.next)
                    .onSubmit { focus = .code }
                TextField("Code", text: $code, prompt: Text("6-digit code"))
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .monospacedDigit()
                    .focused($focus, equals: .code)
                    .onChange(of: code) { _, typed in
                        let digits = String(typed.filter(\.isNumber).prefix(6))
                        if digits != typed { code = digits }
                    }
            } footer: {
                if let failure {
                    ErrorLabel(message: failure)
                } else {
                    Text("Both are in Add Device on your Mac.")
                }
            }
            if access.canScan {
                Section {
                    Button("Scan Code Instead", systemImage: "qrcode.viewfinder", action: switchMode)
                }
            }
        }
        .task { focus = address.isEmpty ? .address : .code }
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
