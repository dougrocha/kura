import Foundation

enum SampleDevices {
    static let enabled = ProcessInfo.processInfo.environment["KURA_SAMPLE_DEVICES"] == "1"

    #if os(iOS)
    static let cameraAccess: CodeScanner.Access? = switch enabled ? ProcessInfo.processInfo.environment["KURA_SAMPLE_CAMERA"] : nil {
    case "off": .off
    case "blocked": .blocked
    default: nil
    }

    static func pair(_ target: String) async throws -> DeviceIdentity {
        try await Task.sleep(for: .seconds(0.6))
        if target == "offline" { throw KuraError(code: "unreachable", message: "offline") }
        return DeviceIdentity(name: "Gaming PC", fingerprint: "5b2e9c41d7f0", short: "5b2e 9c41 d7f0")
    }

    static let tailnetName = "alexs-iphone.tail1234.ts.net"

    static let thisDevice = decode(ThisDevice.self, #"{"name": "Alex's iPhone", "fingerprint": "e2c67626ac98d1f04b3a", "short": "e2c6 7626 ac98", "port": 7890, "tailscale": {"enabled": false, "off": "Tailscale isn't running."}}"#)

    static let rows: [DeviceRow] = [
        row("Alex's MacBook Pro", "4f1a9c02be77", "100.64.0.12:7890", tailscale: "alexs-macbook-pro.tail1234.ts.net", synced: 40, trust: #"["tailnet", "paired"]"#),
        row("Studio Mac", "9d3e51a0c4b8", "192.168.1.40:7890", synced: 3 * 86400 + 600, trust: #"["paired"]"#, problem: "offline"),
        row("alexs-ipad", "71c0d2e95a44", "192.168.1.44:7890", tailscale: "alexs-ipad-pro-12-9-inch.tail1234.ts.net", synced: 86400, trust: #"["paired"]"#, problem: "refused"),
    ]
    #else
    static let thisDevice = decode(ThisDevice.self, #"{"name": "Alex's MacBook Pro", "fingerprint": "4f1a9c02be77d1f04b3a", "short": "4f1a 9c02 be77", "port": 7879, "tailscale": {"enabled": true, "login": "alex@example.com", "address": "alexs-macbook-pro.tail1234.ts.net"}}"#)

    static let rows: [DeviceRow] = [
        row("Alex's iPhone", "e2c67626ac98", "100.64.0.31:7890", tailscale: "alexs-iphone.tail1234.ts.net", synced: 40, trust: #"["tailnet", "paired"]"#),
        row("Studio Mac", "9d3e51a0c4b8", "192.168.1.40:7879", synced: 3 * 86400 + 600, trust: #"["paired"]"#, problem: "offline"),
        row("Alex's iPad", "71c0d2e95a44", "192.168.1.44:7890", tailscale: "alexs-ipad-pro-12-9-inch.tail1234.ts.net", synced: 86400, trust: #"["paired"]"#, problem: "refused"),
    ]
    #endif

    private static func row(_ name: String, _ hex: String, _ address: String, tailscale: String? = nil,
                            synced: TimeInterval, trust: String, problem: String? = nil) -> DeviceRow {
        let short = stride(from: 0, to: 12, by: 4).map { String(hex.dropFirst($0).prefix(4)) }.joined(separator: " ")
        let when = Date(timeIntervalSinceNow: -synced).formatted(.iso8601)
        let issue = problem.map { #", "problem": "\#($0)""# } ?? ""
        let tailnet = tailscale.map { #", "tailscale_name": "\#($0)""# } ?? ""
        let fingerprint = hex + String(repeating: "0", count: 64 - hex.count)
        return decode(DeviceRow.self, #"{"name": "\#(name)", "fingerprint": "\#(fingerprint)", "short": "\#(short)", "address": "\#(address)", "last_synced": "\#(when)", "trust": \#(trust)\#(issue)\#(tailnet)}"#)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T {
        try! KuraClient.decoder.decode(type, from: Data(json.utf8))
    }
}

extension DevicesModel {
    static func forApp(control: SyncControl) -> DevicesModel {
        SampleDevices.enabled
            ? DevicesModel(control: control, thisDevice: SampleDevices.thisDevice, devices: SampleDevices.rows, refreshes: false)
            : DevicesModel(control: control)
    }
}
