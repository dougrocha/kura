import SwiftUI

#if os(macOS)
import AppKit

/// The Mac's Tailscale status and its sync switch, at the end of Devices.
struct TailscaleSection: View {
    let model: DevicesModel
    @State private var pending: Bool?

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
            LabeledContent {
                switch status?.state {
                case .signedIn(let account):
                    Text(account.address).textSelection(.enabled)
                case .off:
                    Button("Open Tailscale", action: openTailscale)
                case nil:
                    EmptyView()
                }
            } label: {
                RowLabel(title: headline, subtitle: reason) {
                    TailscaleIcon(size: RowIcon.side)
                }
            }
            .contextMenu {
                if let address = status?.account?.address {
                    Button("Copy Address") { Pasteboard.copy(address) }
                }
            }

            Toggle(isOn: enabled) {
                Text("Sync over Tailscale")
                Text("Your Tailscale devices sync without a code.")
            }
            .disabled(status == nil)
        }
    }

    private var headline: String {
        switch status?.state {
        case .signedIn: "On Tailscale"
        case .off: "Not on Tailscale"
        case nil: "Tailscale"
        }
    }

    private var reason: String? {
        switch status?.state {
        case .signedIn: nil
        case .off(let why): why
        case nil: model.error == nil ? "Checking…" : nil
        }
    }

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
}
#endif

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
