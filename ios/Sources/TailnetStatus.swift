import Darwin
import SwiftUI

/// The phone's Tailscale status for the Settings list: an address when on a tailnet, else a way into the Tailscale app.
struct TailnetStatusSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var address: String?
    @State private var copies = 0

    var body: some View {
        Section {
            if let address {
                Button {
                    Pasteboard.copy(address)
                    copies += 1
                } label: {
                    LabeledContent {
                        Text(address).monospacedDigit().copyBurst(copies)
                    } label: {
                        Label { Text("On Tailscale") } icon: { SettingsIcon(symbol: "network", color: .blue, size: 30) }
                    }
                }
                .tint(.primary)
                .accessibilityHint("Copies the address")
                .contextMenu {
                    Button("Copy Address", systemImage: "doc.on.doc") { Pasteboard.copy(address) }
                }
            } else {
                LabeledContent {
                    Button("Open Tailscale", action: openTailscale)
                } label: {
                    Label { Text("Not on Tailscale") } icon: { SettingsIcon(symbol: "network", color: .gray, size: 30) }
                }
            }
            NavigationLink {
                TailscaleSignInSoon()
            } label: {
                LabeledContent {
                    Text("Soon")
                } label: {
                    Label { Text("Sign in with Tailscale") } icon: { SettingsIcon(symbol: "person.badge.key.fill", color: .gray, size: 30) }
                }
            }
        }
        .task { refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh() }
        }
    }

    private func refresh() {
        address = Tailnet.address(in: Tailnet.interfaceAddresses())
    }

    private func openTailscale() {
        openURL(URL(string: "tailscale://")!) { opened in
            if !opened { openURL(URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!) }
        }
    }
}

private struct TailscaleSignInSoon: View {
    var body: some View {
        ContentUnavailableView {
            Label("Coming soon", systemImage: "person.badge.key")
        } description: {
            Text("Kura will sign in to Tailscale itself. Pair by QR today.")
        }
        .navigationTitle("Sign in with Tailscale")
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum Tailnet {
    /// The first Tailscale address among `addresses`: an IPv4 in 100.64.0.0/10 on a VPN tunnel (utun).
    /// Carriers hand out the same range on cellular (pdp_ip), so the interface matters, not just the address.
    static func address(in addresses: [(interface: String, ipv4: UInt32)]) -> String? {
        addresses
            .first { $0.interface.hasPrefix("utun") && $0.ipv4 & 0xFFC0_0000 == 0x6440_0000 }
            .map { ip in [24, 16, 8, 0].map { String(ip.ipv4 >> $0 & 0xFF) }.joined(separator: ".") }
    }

    /// Every IPv4 address on this device, with its interface name, in host byte order.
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
