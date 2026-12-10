import SwiftUI

/// Add Device: scan the QR code another device shows, or type its address and code.
struct AddDeviceView: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var access = CodeScanner.access
    @State private var typing = false
    @State private var address = ""
    @State private var code = ""
    @State private var pairing = false
    @State private var paired = false
    @State private var failure: String?
    @State private var scans = 0
    @FocusState private var focus: Field?

    private enum Field { case address, code }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }
    private var ready: Bool { !target.isEmpty && code.count == 6 && !pairing }
    private var scanning: Bool { access.canScan && !typing }

    var body: some View {
        Form {
            if scanning { scanner } else { fields }
            if let failure {
                Section {
                    ErrorLabel(message: failure)
                }
            }
            if access == .off {
                Section {
                    Button("Allow Camera", systemImage: "camera") {
                        if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                    }
                }
            }
            if access.canScan {
                Section {
                    Button(typing ? "Scan Code Instead" : "Type Code Instead", action: switchMode)
                        .frame(maxWidth: .infinity)
                }
                .listRowBackground(Color.clear)
            }
        }
        .navigationTitle("Add Device")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if pairing {
                    ProgressView()
                } else if !scanning {
                    Button("Pair", action: pair).disabled(!ready)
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
        Section {
            Group {
                if access == .ready {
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
            }
            .aspectRatio(1, contentMode: .fit)
            .listRowInsets(EdgeInsets())
        } footer: {
            DeviceWords.pairHint
        }
    }

    private var fields: some View {
        Section {
            TextField("Address", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
                .focused($focus, equals: .address)
                .submitLabel(.next)
                .onSubmit { focus = .code }
                .task { if typing { focus = .address } }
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
            DeviceWords.pairHint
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
                scans += 1
            }
            pairing = false
        }
    }
}
