import SwiftUI

#if os(macOS)
import AppKit
#endif

/// The Mac's Tailscale status and its sync switch. Pairing lives in Devices, Add Device.
struct TailscaleSection: View {
    @State private var model: DevicesModel
    @State private var pending: Bool?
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
            HStack(spacing: 10) {
                TailscaleIcon(size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(headline)
                    if let detail {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                Spacer()
                #if os(macOS)
                if case .off = status?.state {
                    Button("Open Tailscale", action: openTailscale)
                }
                #endif
            }
            .contextMenu {
                if let address = status?.account?.address {
                    Button("Copy Address") { Pasteboard.copy(address) }
                }
            }

            Toggle(isOn: enabled) {
                Text("Sync over Tailscale")
                Text("Devices signed in as you sync on their own.")
            }
            .disabled(status == nil)

            if let message = model.error {
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        }
        .task {
            guard polling else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private var headline: String {
        switch status?.state {
        case .signedIn: "On Tailscale"
        case .off: "Not on Tailscale"
        case nil: "Tailscale"
        }
    }

    private var detail: String? {
        switch status?.state {
        case .signedIn(let account): [account.login, account.address].filter { !$0.isEmpty }.joined(separator: " · ")
        case .off(let why): why
        case nil: model.error == nil ? "Checking…" : nil
        }
    }

    #if os(macOS)
    private func openTailscale() {
        let app = ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"].lazy
            .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .first
        if let app {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        } else if let download = URL(string: "https://tailscale.com/download") {
            NSWorkspace.shared.open(download)
        }
    }
    #endif
}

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
            .accessibilityHidden(true)
    }
}
