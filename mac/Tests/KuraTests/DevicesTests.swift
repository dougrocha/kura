import AppKit
import SwiftUI
import Testing

@testable import Kura

/// Set to a folder to also render the panes to PNGs there. Nothing starts a server.
private let shotsFolder = ProcessInfo.processInfo.environment["KURA_SHOTS"]

@MainActor
struct DevicesTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try KuraClient.decoder.decode(type, from: Data(json.utf8))
    }

    private func row(
        _ name: String = "arsene", trust: [String] = ["tailnet"], blocked: Bool = false,
        synced: Date? = nil, error: String? = nil
    ) -> DeviceRow {
        DeviceRow(
            name: name, fingerprint: "fp-" + name, short: "ab12 cd34", pairedAt: nil, address: "100.1.1.1:7879",
            lastSynced: synced, lastError: error, trust: trust, blocked: blocked)
    }

    // MARK: Decoding

    @Test func readsThisDeviceSignedInToTailscale() throws {
        let device = try decode(
            SyncDevice.self,
            """
            {"name":"mac","fingerprint":"ab","short":"ab12","port":7879,
             "tailscale":{"enabled":true,"login":"doug@example.com","name":"macbook","address":"macbook:7879",
                          "ips":["100.64.0.1","fd7a:115c:a1e0::1"]}}
            """)
        #expect(device.port == 7879)
        let tailscale = try #require(device.tailscale)
        #expect(tailscale.enabled)
        #expect(
            tailscale.account
                == .init(login: "doug@example.com", name: "macbook", address: "macbook:7879", ips: ["100.64.0.1", "fd7a:115c:a1e0::1"]))
    }

    @Test func readsThisDeviceWithTailscaleOff() throws {
        let device = try decode(
            SyncDevice.self,
            #"{"name":"mac","fingerprint":"ab","short":"ab12","port":7879,"tailscale":{"enabled":false,"off":"Tailscale isn't running"}}"#
        )
        #expect(device.tailscale == TailscaleStatus(enabled: false, state: .off("Tailscale isn't running")))
        #expect(device.tailscale?.account == nil)
    }

    @Test func aDeviceNamedWithoutTailscaleOrPortStillReads() throws {
        let device = try decode(SyncDevice.self, #"{"name":"pi","fingerprint":"cd","short":"cd34"}"#)
        #expect(device == SyncDevice(name: "pi", fingerprint: "cd", short: "cd34"))
    }

    @Test func readsRowsWithTrustAndBlocked() throws {
        let rows = try decode(
            [DeviceRow].self,
            """
            [{"name":"pi","fingerprint":"a","short":"a","paired_at":"2026-12-02T21:47:00Z","address":"pi.local:7879",
              "last_synced":"2026-12-02T21:50:00Z","last_error":null,"trust":["code"],"blocked":false},
             {"name":"arsene","fingerprint":"b","short":"b","paired_at":null,"address":"100.1.1.1:7879",
              "last_synced":null,"last_error":"timed out","trust":["code","tailnet"],"blocked":false},
             {"name":"old","fingerprint":"c","short":"c","paired_at":null,"address":null,
              "last_synced":null,"last_error":null,"trust":[],"blocked":true}]
            """)
        #expect(rows.map(\.viaCode) == [true, true, false])
        #expect(rows.map(\.viaTailscale) == [false, true, false])
        #expect(rows.map(\.isSyncing) == [true, true, false])
        #expect(rows[0].pairedAt != nil && rows[1].pairedAt == nil)
        #expect(rows[2].blocked)
    }

    // MARK: Subtitle

    @Test func subtitleSaysWhenItSyncedAndHowItIsTrusted() {
        let now = Date.now
        let ago = now.addingTimeInterval(-120)
        #expect(row(trust: ["tailnet"], synced: ago).subtitle(now: now) == "Synced 2 minutes ago · Tailscale")
        #expect(row(trust: ["code"], synced: ago).subtitle(now: now) == "Synced 2 minutes ago · code")
        #expect(row(trust: ["tailnet", "code"], synced: ago).subtitle(now: now) == "Synced 2 minutes ago · Tailscale, code")
        #expect(row(trust: ["code"], synced: now).subtitle(now: now) == "Synced just now · code")
        #expect(row(trust: ["tailnet"]).subtitle(now: now) == "Not synced yet · Tailscale")
    }

    @Test func subtitleShowsTheLastErrorOrNotSyncing() {
        #expect(row(synced: .now, error: "timed out").subtitle() == "timed out")
        #expect(row(trust: [], blocked: true).subtitle() == "Not syncing")
        #expect(row(trust: []).subtitle() == "Not syncing")
        #expect(row(trust: [], blocked: true, error: "stale").subtitle() == "Not syncing")
    }

    // MARK: Joined

    @Test func onlyANewTailscaleOnlyDeviceHasJoined() {
        let known: Set<String> = ["fp-pi"]
        let rows = [
            row("pi", trust: ["code", "tailnet"]), row("arsene"), row("paired-now", trust: ["code"]),
            row("removed", trust: [], blocked: true),
        ]
        #expect(DevicesModel.joined(rows, since: known).map(\.name) == ["arsene"])
        #expect(DevicesModel.joined(rows, since: ["fp-arsene", "fp-pi"]).isEmpty)
    }

    // MARK: Screenshots

    private var control: SyncControl { SyncControl(socket: "/nonexistent/sync.sock") }

    private var fixtureRows: [DeviceRow] {
        let now = Date.now
        return [
            DeviceRow(
                name: "arsene", fingerprint: "a", short: "9f3a 41c2", pairedAt: nil, address: "arsene:7879",
                lastSynced: now.addingTimeInterval(-120), lastError: nil, trust: ["tailnet"], blocked: false),
            DeviceRow(
                name: "raspberrypi", fingerprint: "b", short: "07de b81f", pairedAt: now.addingTimeInterval(-86400),
                address: "192.168.1.20:7879", lastSynced: now.addingTimeInterval(-30), lastError: nil, trust: ["code"],
                blocked: false),
            DeviceRow(
                name: "work-laptop", fingerprint: "c", short: "c4a9 2e70", pairedAt: now.addingTimeInterval(-86400),
                address: "100.88.1.5:7879", lastSynced: now.addingTimeInterval(-3600), lastError: nil,
                trust: ["tailnet", "code"], blocked: false),
            DeviceRow(
                name: "old-desktop", fingerprint: "d", short: "5b10 aa03", pairedAt: nil, address: "100.77.2.9:7879",
                lastSynced: now.addingTimeInterval(-600), lastError: "timed out", trust: ["tailnet"], blocked: false),
            DeviceRow(
                name: "ipad", fingerprint: "e", short: "e1e1 0707", pairedAt: nil, address: nil, lastSynced: nil,
                lastError: nil, trust: [], blocked: true),
        ]
    }

    private func device(_ tailscale: TailscaleStatus) -> SyncDevice {
        SyncDevice(name: "Doug's MacBook", fingerprint: "ff", short: "d0c5 77a1", port: 7879, tailscale: tailscale)
    }

    private func render<V: View>(_ view: V, width: CGFloat, height: CGFloat, as name: String) throws {
        guard let folder = shotsFolder else { return }
        let hosting = NSHostingView(rootView: view.frame(width: width, height: height).background(.background))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: .now.addingTimeInterval(0.5))
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try png.write(to: URL(filePath: folder).appending(path: "\(name).png"))
        window.close()
    }

    private var signedIn: TailscaleStatus {
        TailscaleStatus(
            enabled: true,
            state: .signedIn(.init(login: "doug@example.com", name: "macbook", address: "macbook:7879", ips: ["100.64.0.1"])))
    }

    @Test(.enabled(if: shotsFolder != nil)) func rendersTheTailscaleCard() throws {
        let on = DevicesModel(control: control, thisDevice: device(signedIn))
        try render(
            Form { TailscaleSection(model: on, polling: false) }.formStyle(.grouped),
            width: 500, height: 330, as: "server-tailscale-on")
        let off = DevicesModel(
            control: control,
            thisDevice: device(TailscaleStatus(enabled: true, state: .off("Tailscale isn't running"))))
        try render(
            Form { TailscaleSection(model: off, polling: false) }.formStyle(.grouped),
            width: 500, height: 330, as: "server-tailscale-off")
    }

    @Test(.enabled(if: shotsFolder != nil)) func rendersTheDevicesList() throws {
        let model = DevicesModel(control: control, thisDevice: device(signedIn), devices: fixtureRows)
        try render(DevicesPane(model: model, polling: false), width: 500, height: 560, as: "devices")
    }

    @Test(.enabled(if: shotsFolder != nil)) func rendersTheInfoPopover() throws {
        let rows = fixtureRows
        try render(
            DeviceInfo(device: rows[2]) {}.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding(20),
            width: 330, height: 250, as: "device-info")
    }
}
