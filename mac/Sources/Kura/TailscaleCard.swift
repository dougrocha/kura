import AppKit
import SwiftUI

/// The Server pane's Tailscale card: who this Mac is signed in as, the switch for
/// syncing with your own devices with no code, and the address to pair one that
/// isn't yours with a code.
struct TailscaleSection: View {
    @State private var model: DevicesModel
    @State private var pending: Bool?
    @State private var pairing = false
    private let polling: Bool

    init(model: DevicesModel, polling: Bool = true) {
        _model = State(initialValue: model)
        self.polling = polling
    }

    init(control: SyncControl) {
        self.init(model: DevicesModel(control: control))
    }

    private var status: TailscaleStatus? { model.thisDevice?.tailscale }

    private var enabled: Binding<Bool> {
        Binding(
            get: { pending ?? status?.enabled ?? false },
            set: { on in
                pending = on
                Task {
                    await model.setTailscale(on)
                    pending = nil
                }
            })
    }

    var body: some View {
        Section {
            HStack(spacing: 12) {
                TailscaleIcon(size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline).font(.headline)
                    Text(detail).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.vertical, 4)

            Toggle(isOn: enabled) {
                Text("Sync over Tailscale")
                Text("Your devices signed in as you sync. No code.")
            }
            .disabled(status == nil)

            LabeledContent {
                HStack {
                    if let address = status?.account?.address {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(address, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .help("Copy Remote Address")
                    }
                    Button("Pair…") { pairing = true }
                }
            } label: {
                Text("Remote Address")
                Text(status?.account?.address ?? "Not on Tailscale").textSelection(.enabled)
            }

            if let message = model.error {
                ErrorLabel(message: message)
            }
        }
        .task {
            guard polling else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .sheet(isPresented: $pairing) {
            PairingCodeSheet(model: model)
        }
    }

    private var headline: String {
        switch status?.state {
        case .signedIn(let account): "Signed in as \(account.login)"
        case .off(let why): why
        case nil: "Tailscale"
        }
    }

    private var detail: String {
        switch status?.state {
        case .signedIn: "in the Tailscale app"
        case .off: "Devices you pair with a code still sync."
        case nil: model.error == nil ? "Loading…" : "Can't reach the sync server."
        }
    }
}

/// Tailscale's nine dots, on the same rounded square as the settings icons.
struct TailscaleIcon: View {
    var size: CGFloat = 40

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(Color(white: 0.2).gradient)
            .overlay {
                Grid(horizontalSpacing: size * 0.07, verticalSpacing: size * 0.07) {
                    ForEach(0..<3) { row in
                        GridRow {
                            ForEach(0..<3) { column in
                                Circle()
                                    .fill(.white.opacity(row == 2 || (row == 1 && column == 1) ? 1 : 0.3))
                                    .frame(width: size * 0.15, height: size * 0.15)
                            }
                        }
                    }
                }
            }
            .frame(width: size, height: size)
    }
}

/// Shows the 6-digit code to type on a device that isn't signed in to your Tailscale.
private struct PairingCodeSheet: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var code: PairingCode?
    @State private var remaining = 0
    @State private var failure: String?
    @State private var joined: String?

    var body: some View {
        VStack(spacing: 14) {
            Text("Pair Another Device").font(.headline)
            if let joined {
                Label("Paired with \(joined)", systemImage: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                    .padding(.vertical, 20)
            } else if let code {
                Text("For a device that isn't signed in to your Tailscale. Choose Add Device… there and type this code.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(code.code)
                    .font(.system(size: 56, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                Text(remaining > 0 ? "Expires in \(remaining) s" : "This code has expired.")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if let failure {
                ErrorLabel(message: failure)
            } else {
                ProgressView().padding(.vertical, 30)
            }
            HStack {
                Spacer()
                if joined == nil && (failure != nil || (code != nil && remaining == 0)) {
                    Button("New Code") { Task { await start() } }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .task { await start() }
    }

    private func start() async {
        failure = nil
        code = nil
        let known = Set(model.devices.map(\.fingerprint))
        do {
            let issued = try await model.control.pairing()
            code = issued
            let deadline = Date.now.addingTimeInterval(TimeInterval(issued.seconds))
            var tick = 0
            while !Task.isCancelled {
                remaining = max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
                if let new = model.devices.first(where: { !known.contains($0.fingerprint) && $0.viaCode }) {
                    joined = new.name
                    return
                }
                if remaining == 0 { return }
                try await Task.sleep(for: .seconds(1))
                tick += 1
                // The other device pairs with this one, so the list is where it shows up.
                if tick.isMultiple(of: 2) { await model.refresh() }
            }
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }
}
