import SwiftUI

/// Add Device: scan the QR code another device shows, or type its address and code.
struct AddDeviceView: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var access = CodeScanner.access
    @State private var address = ""
    @State private var code = ""
    @State private var pairing = false
    @State private var paired = false
    @State private var failure: String?
    @FocusState private var focus: Field?

    private enum Field { case address, code }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }
    private var ready: Bool { !target.isEmpty && code.count == 6 && !pairing }

    var body: some View {
        Form {
            camera
            Section {
                TextField("Address", text: $address)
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
                Text("On a Mac: Settings › Devices › Add Device. On Linux: `kura sync pair`.")
            }
            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Add Device")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if pairing {
                    ProgressView()
                } else {
                    Button("Pair", action: pair).disabled(!ready)
                }
            }
        }
        .disabled(pairing)
        .animation(.default, value: failure)
        .sensoryFeedback(.success, trigger: paired)
        .sensoryFeedback(.error, trigger: failure) { _, new in new != nil }
        .task {
            if access == .ask { access = await CodeScanner.requestAccess() }
        }
    }

    /// The scanner when the phone has a camera, a way to turn it back on when
    /// it's off, and nothing at all when there is no camera.
    @ViewBuilder
    private var camera: some View {
        switch access {
        case .ready:
            Section {
                CodeScanner { link in
                    guard !pairing else { return }
                    address = link.address
                    code = link.code
                    pair()
                }
                .aspectRatio(1, contentMode: .fit)
                .listRowInsets(EdgeInsets())
            } footer: {
                Text("Scan the code on your other device, or type it below.")
            }
        case .off:
            Section {
                Button("Allow Camera to Scan Codes", systemImage: "camera") {
                    if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                }
            }
        case .ask, .none:
            EmptyView()
        }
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
