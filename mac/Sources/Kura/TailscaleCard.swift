import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Darwin

struct TailscaleSection: View {
    let model: DevicesModel
    @Environment(\.openURL) private var openURL
    @State private var copies = 0
    #if os(macOS)
    @State private var pending: Bool?
    #else
    @Environment(\.scenePhase) private var scenePhase
    @State private var address = Tailnet.current()
    #endif

    private enum Reading {
        case on(account: String?, address: String)
        case off
        case notInstalled
        case checking
    }

    private var reading: Reading {
        #if os(macOS)
        switch model.thisDevice?.tailscale.state {
        case .signedIn(let account): .on(account: account.login, address: Tailnet.current() ?? account.address)
        case .off(let why): why.contains("isn't installed") ? .notInstalled : .off
        case nil: .checking
        }
        #else
        if let address { return .on(account: nil, address: address) }
        return UIApplication.shared.canOpenURL(Self.app) ? .off : .notInstalled
        #endif
    }

    private static let app = URL(string: "tailscale://")!

    var body: some View {
        Section {
            HStack {
                row
                Spacer(minLength: 8)
                trailing
            }
            #if os(macOS)
            if case .on(_, let address) = reading, let port = model.thisDevice?.port {
                SyncAddressRow(address: "\(address):\(port)")
            }
            Toggle(isOn: enabled) {
                Text("Sync with Tailscale devices")
                Text("Devices on your Tailscale sync without a code.")
            }
            .disabled(model.thisDevice == nil)
            #endif
        } header: {
            #if os(macOS)
            SectionTitle("Tailscale")
            #else
            Text("Tailscale")
            #endif
        } footer: {
            #if os(iOS)
            Text("Syncs away from home. Pairing still needs a code.")
            #endif
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { address = Tailnet.current() }
        }
        #endif
    }

    @ViewBuilder private var row: some View {
        switch reading {
        case .on(let account, let address):
            Button {
                Pasteboard.copy(address)
                copies += 1
            } label: {
                label("Signed in to Tailscale", account.map { "Signed in as \($0)" } ?? address, .green)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Copies the address")
            .contextMenu { Button("Copy Address") { Pasteboard.copy(address) } }
            .copyBurst(copies)
        case .off: label("Tailscale is off", "Open it to sync away from home", .grey)
        case .notInstalled: label("Tailscale isn't installed", "Get it to sync away from home", .grey)
        case .checking: label("Tailscale", "Checking…", .grey)
        }
    }

    private func label(_ title: String, _ subtitle: String, _ tone: StatusDot.Tone) -> some View {
        RowLabel(title: title, subtitle: subtitle, tone: tone, prominent: true) { TailscaleIcon(size: RowIcon.side) }
    }

    @ViewBuilder private var trailing: some View {
        switch reading {
        case .on, .off: Button("Open Tailscale", action: openTailscale)
        case .notInstalled: Button("Get Tailscale", action: getTailscale)
        case .checking: EmptyView()
        }
    }

    #if os(macOS)
    private var enabled: Binding<Bool> {
        Binding(
            get: { pending ?? model.thisDevice?.tailscale.enabled ?? false },
            set: { on in
                pending = on
                Task {
                    await model.setTailscale(on)
                    pending = nil
                }
            })
    }

    private func openTailscale() {
        let app = ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"].lazy
            .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .first
        if let app {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        } else {
            getTailscale()
        }
    }

    private func getTailscale() {
        openURL(URL(string: "https://tailscale.com/download")!)
    }
    #else
    private func openTailscale() {
        openURL(Self.app) { opened in
            if !opened { getTailscale() }
        }
    }

    private func getTailscale() {
        openURL(URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!)
    }
    #endif
}

#if os(macOS)
/// Where other devices reach this Mac over Tailscale, with a button that copies it.
private struct SyncAddressRow: View {
    let address: String
    @State private var copies = 0

    var body: some View {
        LabeledContent {
            Button("Copy", systemImage: "doc.on.doc") {
                Pasteboard.copy(address)
                copies += 1
            }
            .labelStyle(.iconOnly)
            .help("Copy the address")
            .copyBurst(copies)
        } label: {
            Text("Sync address")
            Text(address).textSelection(.enabled)
        }
    }
}
#endif

enum Tailnet {
    static func current() -> String? {
        address(in: interfaceAddresses())
    }

    /// Carriers hand out the same range on cellular (pdp_ip), so the interface matters, not just the address.
    static func address(in addresses: [(interface: String, ipv4: UInt32)]) -> String? {
        addresses
            .first { $0.interface.hasPrefix("utun") && $0.ipv4 & 0xFFC0_0000 == 0x6440_0000 }
            .map { ip in [24, 16, 8, 0].map { String(ip.ipv4 >> $0 & 0xFF) }.joined(separator: ".") }
    }

    static func interfaceAddresses() -> [(interface: String, ipv4: UInt32)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var found: [(interface: String, ipv4: UInt32)] = []
        for entry in sequence(first: head, next: { $0?.pointee.ifa_next }) {
            guard let entry, let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ipv4 = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            found.append((String(cString: entry.pointee.ifa_name), ipv4))
        }
        return found
    }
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
