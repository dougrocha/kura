import SwiftUI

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
    private var ready: Bool { !target.isEmpty && (code.isEmpty || code.count == 6) && !pairing }
    private var scanning: Bool { access.canScan && !typing }

    var body: some View {
        Form {
            if scanning { scanner } else { fields }
            if !scanning, let failure {
                Section { ErrorLabel(message: failure) }
            }
            if access.canScan || typing {
                Section {
                    Button(typing ? "Scan Code" : "Enter Code", action: switchMode)
                        .frame(maxWidth: .infinity)
                }
                .listRowBackground(Color.clear)
            }
        }
        .navigationTitle(typing || !access.canScan ? "Enter Code" : "Add Device")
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
            .listRowInsets(EdgeInsets())
        } footer: {
            Text("Open Add Device on your Mac and scan its code.")
        }
    }

    private var fields: some View {
        Section {
            TextField("Address", text: $address, prompt: Text("Name or address"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
                .focused($focus, equals: .address)
                .submitLabel(.next)
                .onSubmit { focus = .code }
                .task { focus = address.isEmpty ? .address : .code }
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
                if code.isEmpty {
                    try await model.pairOverTailscale(target)
                } else {
                    try await model.pair(target, code: code)
                }
                paired = true
                dismiss()
            } catch let error as KuraError where error.needsCode && code.isEmpty {
                failure = "\(target) needs a code."
            } catch {
                failure = error.localizedDescription
            }
            pairing = false
        }
    }
}
