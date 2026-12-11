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
        case on(address: String)
        case off
        case notInstalled
        case checking
    }

    private var reading: Reading {
        #if os(macOS)
        switch model.thisDevice?.tailscale.state {
        case .signedIn(let account): .on(address: Tailnet.current() ?? account.address)
        case .off(let why): why.contains("isn't installed") ? .notInstalled : .off
        case nil: .checking
        }
        #else
        if let address { return .on(address: address) }
        return UIApplication.shared.canOpenURL(Self.app) ? .off : .notInstalled
        #endif
    }

    private static let app = URL(string: "tailscale://")!

    /// Where other devices reach this one: the tailnet address, with the sync port when known.
    private func syncAddress(_ address: String) -> String {
        model.thisDevice.map { "\(address):\($0.port)" } ?? address
    }

    /// One line per state, and the one button that state needs. Pairing without a code is said once, on the
    /// Mac's toggle; the iPhone can't ask Tailscale who a device is, so it says it still needs one.
    var body: some View {
        Section {
            HStack(spacing: 12) {
                TailscaleIcon(size: RowIcon.side)
                switch reading {
                case .on(let address):
                    // The iPhone row is too narrow for the port; Copy Address still copies it.
                    #if os(macOS)
                    titles("Tailscale", syncAddress(address), on: true)
                    #else
                    titles("Tailscale", address, on: true)
                    #endif
                    Spacer(minLength: 8)
                    Button("Copy Address") {
                        Pasteboard.copy(syncAddress(address))
                        copies += 1
                    }
                    .fixedSize()
                    #if os(macOS)
                    // The Mac's bordered button is a 6 pt rounded rectangle; the burst takes the same shape.
                    .buttonBorderShape(.roundedRectangle(radius: 6))
                    .copyBurst(copies, in: .rect(cornerRadius: 6))
                    #else
                    .copyBurst(copies)
                    #endif
                case .off:
                    titles("Tailscale is off")
                    Spacer(minLength: 8)
                    Button("Open Tailscale", action: openTailscale).fixedSize()
                case .notInstalled:
                    titles("Tailscale isn't installed")
                    Spacer(minLength: 8)
                    Button("Get Tailscale", action: getTailscale).fixedSize()
                case .checking:
                    titles("Tailscale", "Checking…")
                    Spacer(minLength: 8)
                }
            }
            #if os(iOS)
            .buttonStyle(.bordered)
            .controlSize(.small)
            #endif
            #if os(macOS)
            if case .on = reading {
                Toggle("Sync with Tailscale devices without a code", isOn: enabled)
                .disabled(model.thisDevice == nil)
            }
            #endif
        } footer: {
            #if os(iOS)
            if case .on = reading { Text("Pairing still needs a code.") }
            #else
            // The toggle covers Macs and Linux devices; this ends the contradiction with the iPhone's card.
            if case .on = reading { Text("iPhones still pair with a code once.") }
            #endif
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { address = Tailnet.current() }
        }
        #endif
    }

    private func titles(_ title: String, _ subtitle: String? = nil, on: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            if let subtitle {
                HStack(spacing: 5) {
                    if on { StatusDot(tone: .green) }
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .font(.subheadline)
            }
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
