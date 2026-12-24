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
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        Section {
            row
        }
    }

    @ViewBuilder private var row: some View {
        switch model.tailnet.state {
        case .syncing(let login): connected(login: login)
        case .syncOff(let login):
            offer("Tailscale sync is off", hint: "Signed in as \(login)", button: "Turn On") {
                Task { await model.setTailscale(true) }
            }
        case .off: offer("Tailscale is off", hint: TailscaleWords.offHint, button: "Open", action: openTailscale)
        case .notInstalled: offer("Tailscale isn't installed", hint: TailscaleWords.offHint, button: "Get", action: getTailscale)
        case .checking: titles("Tailscale") { Text("Checking…") }
        }
    }

    private func connected(login: String?) -> some View {
        titles("Tailscale") {
            Text(login.map { "Signed in as \($0)" } ?? "Connected").nameLine()
        }
    }

    private func offer(_ title: String, hint: String, button: String, action: @escaping () -> Void) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            titles(title) { Text(hint).fixedSize(horizontal: false, vertical: true) }
            Button(button, action: action)
                .fixedSize()
                .accessibilityLabel("\(button) Tailscale")
                #if os(iOS)
                .buttonStyle(.bordered)
                #endif
        }
    }

    private func titles(_ title: String, @ViewBuilder subtitle: () -> some View) -> some View {
        HStack(spacing: 12) {
            TailscaleIcon(size: RowIcon.side)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                subtitle().font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    #if os(macOS)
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
        openURL(TailnetStatus.app) { opened in
            if !opened { getTailscale() }
        }
    }

    private func getTailscale() {
        openURL(URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!)
    }
    #endif
}

enum TailscaleWords {
    static let offHint = "Turn it on to sync with devices away from home."
}

#if os(iOS)
enum Tailnet {
    static func current() -> UInt32? {
        SampleDevices.enabled ? 0x6440_0001 : address(in: interfaceAddresses())
    }

    /// MagicDNS answers for the tailnet's own addresses, which is the only way an iPhone app can learn its name.
    static func name(of ipv4: UInt32) async -> String? {
        if SampleDevices.enabled { return SampleDevices.tailnetName }
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: reverseLookup(ipv4)) }
        }
    }

    private static func reverseLookup(_ ipv4: UInt32) -> String? {
        var address = sockaddr_in()
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = ipv4.bigEndian
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, size, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
            }
        }
        guard status == 0 else { return nil }
        let name = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        let trimmed = name.hasSuffix(".") ? String(name.dropLast()) : name
        // Other VPNs use 100.64/10 too, and their DNS may answer with their own names.
        return trimmed.hasSuffix(".ts.net") ? trimmed : nil
    }

    /// Carriers hand out the same range on cellular (pdp_ip), so the interface matters, not just the address.
    private static func address(in addresses: [(interface: String, ipv4: UInt32)]) -> UInt32? {
        addresses.first { $0.interface.hasPrefix("utun") && $0.ipv4 & 0xFFC0_0000 == 0x6440_0000 }?.ipv4
    }

    private static func interfaceAddresses() -> [(interface: String, ipv4: UInt32)] {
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
#endif

struct TailscaleIcon: View {
    var size: CGFloat = 40

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(Color(white: 0.2).gradient)
            .overlay { RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).strokeBorder(.white.opacity(0.15)) }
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
