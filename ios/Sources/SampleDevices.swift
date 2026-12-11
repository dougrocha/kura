import Foundation

enum SampleDevices {
    static let enabled = ProcessInfo.processInfo.environment["KURA_SAMPLE_DEVICES"] == "1"

    static let thisDevice = decode(ThisDevice.self, #"{"name": "Alex's iPhone", "fingerprint": "e2c67626ac98d1f04b3a", "short": "e2c6 7626 ac98", "port": 7890, "tailscale": {"enabled": false, "off": "Tailscale isn't running."}}"#)

    static let rows: [DeviceRow] = [
        row("Alex's MacBook Pro", "4f1a9c02be77", "100.64.0.12:7890", synced: 40, trust: #"["tailnet", "code"]"#),
        row("Studio Mac", "9d3e51a0c4b8", "192.168.1.40:7890", synced: 3 * 86400 + 600, trust: #"["code"]"#, problem: "offline"),
    ]

    private static func row(_ name: String, _ hex: String, _ address: String, synced: TimeInterval, trust: String,
                            problem: String? = nil) -> DeviceRow {
        let short = stride(from: 0, to: 12, by: 4).map { String(hex.dropFirst($0).prefix(4)) }.joined(separator: " ")
        let when = Date(timeIntervalSinceNow: -synced).formatted(.iso8601)
        let issue = problem.map { #", "problem": "\#($0)""# } ?? ""
        return decode(DeviceRow.self, #"{"name": "\#(name)", "fingerprint": "\#(hex)", "short": "\#(short)", "address": "\#(address)", "last_synced": "\#(when)", "trust": \#(trust)\#(issue)}"#)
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
