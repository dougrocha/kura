import AppKit
import Foundation
import SwiftUI
import Synchronization
import Testing

@testable import Kura

@MainActor
struct DevicesTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try KuraClient.decoder.decode(type, from: Data(json.utf8))
    }

    @Test func readsTheTailscaleStateFlattenedIntoThisDevice() throws {
        let signedIn = try decode(
            ThisDevice.self,
            """
            {"name":"mac","fingerprint":"ab","short":"ab12","port":7879,
             "tailscale":{"enabled":true,"login":"doug@example.com","address":"macbook.tail1234.ts.net"}}
            """)
        #expect(signedIn.tailscale.account == .init(login: "doug@example.com", address: "macbook.tail1234.ts.net"))
        let off = try decode(
            ThisDevice.self,
            """
            {"name":"mac","fingerprint":"ab","short":"ab12","port":7879,
             "tailscale":{"enabled":false,"off":"Tailscale is turned off"}}
            """)
        #expect(off.tailscale.state == .off("Tailscale is turned off") && off.tailscale.account == nil)
    }

    @Test func readsHowEachDeviceIsTrusted() throws {
        let rows = try decode(
            [DeviceRow].self,
            """
            [{"name":"pi","fingerprint":"a","short":"a","address":"pi.local:7879",
              "last_synced":"2026-12-02T21:50:00Z","last_error":null,"trust":["paired"]},
             {"name":"server","fingerprint":"b","short":"b","address":"100.1.1.1:7879",
              "last_synced":null,"last_error":"timed out","trust":["paired","tailnet"]},
             {"name":"old","fingerprint":"c","short":"c","address":null,
              "last_synced":null,"last_error":null,"trust":[]}]
            """)
        #expect(rows.map(\.isPaired) == [true, true, false])
        #expect(rows.map(\.viaTailscale) == [false, true, false])
        #expect(rows.map(\.isSyncing) == [true, true, false])
    }

    @Test func aLinkOrAnAddressGoesToTheServerAsItIs() async throws {
        let path = "/tmp/kura-pair-link-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        defer { unlink(path) }
        let server = try UnixServer(path: path) { request in
            if request.hasPrefix("POST /sync/pair") {
                return request.contains("kura:")
                    ? UnixServer.answer("200 OK", #"{"name":"mac","fingerprint":"ab","short":"ab"}"#)
                    : UnixServer.answer("409 Conflict", #"{"code":"link_needed","message":"scan its QR code"}"#)
            }
            return UnixServer.answer(
                "200 OK",
                request.hasPrefix("GET /sync/devices")
                    ? #"{"paired":[]}"#
                    : #"{"name":"phone","fingerprint":"cd","short":"cd","port":7890,"tailscale":{"enabled":false,"off":"off"}}"#)
        }
        defer { server.close() }
        let defaults = emptyDefaults()
        let model = DevicesModel(
            control: SyncControl(address: path), refreshes: false, labels: DeviceLabels(defaults: defaults))

        let link = "kura://pair?address=100.64.0.7:7879&address=10.0.0.9:7879&key=abc"
        try await model.pair(link, label: DeviceLabel(name: "Studio", icon: "macmini"))
        #expect(DeviceLabels(defaults: defaults).all == ["ab": DeviceLabel(name: "Studio", icon: "macmini")])
        do {
            try await model.pair("studio")
            Issue.record("a device that needs a link was paired")
        } catch {
            #expect(Problem.pairing(error) == .linkNeeded)
        }

        let sent = try server.requests.filter { $0.hasPrefix("POST /sync/pair") }.map { request in
            let body = try #require(request.components(separatedBy: "\r\n\r\n").last)
            return try JSONDecoder().decode([String: String].self, from: Data(body.utf8))
        }
        #expect(sent == [["address": link], ["address": "studio"]])
    }
}

@MainActor
@Suite(.serialized)
struct PairedNoticeTests {
    private final class Devices: Sendable {
        private let rows: Mutex<String>
        init(_ rows: String...) { self.rows = Mutex(rows.joined(separator: ",")) }
        func become(_ new: String...) { rows.withLock { $0 = new.joined(separator: ",") } }
        var list: String { rows.withLock { $0 } }
    }

    private nonisolated static func row(
        _ name: String, trust: String = #""paired""#, problem: String? = nil, day: Int? = nil
    ) -> String {
        let issue = problem.map { #","problem":"\#($0)""# } ?? ""
        let paired = day.map { #","paired_at":"2026-12-0\#($0)T10:00:00.123456789Z""# } ?? ""
        return #"{"name":"\#(name)","fingerprint":"\#(name)","short":"a","address":null,"last_synced":null,"trust":[\#(trust)]\#(issue)\#(paired)}"#
    }

    private func withModel(_ devices: Devices, _ test: (DevicesModel) async throws -> Void) async throws {
        let path = "/tmp/kura-paired-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        defer { unlink(path) }
        let server = try UnixServer(path: path) { request in
            if request.hasPrefix("GET /sync/devices") {
                return UnixServer.answer("200 OK", #"{"paired":[\#(devices.list)]}"#)
            }
            if request.hasPrefix("POST /sync/pairing") {
                return UnixServer.answer("503 Service Unavailable", #"{"code":"no_network","message":"offline"}"#)
            }
            return UnixServer.answer(
                "200 OK",
                #"{"name":"pc","fingerprint":"pc","short":"a","port":7879,"tailscale":{"enabled":false,"off":"off"}}"#)
        }
        defer { server.close() }
        let model = DevicesModel(
            control: SyncControl(address: path), refreshes: false, labels: DeviceLabels(defaults: emptyDefaults()))
        await model.refresh()
        #expect(model.joined == nil)
        try await test(model)
    }

    @Test(arguments: [
        (nil, row("pc"), "Paired with pc"),
        (row("pc", trust: #""tailnet""#), row("pc", trust: #""tailnet","paired""#), "Paired with pc"),
        (row("pc", problem: "refused"), row("pc"), "Paired with pc"),
        (row("pc", day: 1), row("pc", day: 2), "Paired with pc"),
        (nil, row("pc", trust: #""tailnet""#), "Now syncing with pc"),
        (row("pc", problem: "refused"), row("pc", problem: "offline"), nil),
        (row("pc", problem: "offline", day: 1), row("pc", day: 1), nil),
        (row("pc", day: 1), row("pc", day: 1), nil),
    ] as [(String?, String, String?)])
    func saysWhenAnotherDevicePairs(before: String?, after: String, notice: String?) async throws {
        let devices = Devices(before ?? Self.row("mac"))
        try await withModel(devices) { model in
            devices.become(after)
            await model.refresh()
            #expect(model.joined?.notice == notice)
        }
    }

    @Test func pairingByAddressSaysSoEvenForADeviceItAlreadyHad() async throws {
        try await withModel(Devices(Self.row("pc"))) { model in
            try await model.pair("pc", label: DeviceLabel(name: "Gaming PC"))
            #expect(model.joined?.notice == "Paired with Gaming PC")
        }
    }

    @Test(arguments: [
        ([row("mac", day: 1), row("nas", trust: #""tailnet""#), row("pc", day: 2)], "Paired with pc"),
        ([row("nas", trust: #""tailnet""#), row("mac", day: 2)], "Paired with mac"),
    ])
    func thePairWindowClosesOnlyWhenADevicePairs(paired: [String], notice: String) async throws {
        let devices = Devices(Self.row("mac", day: 1))
        try await withModel(devices) { model in
            _ = NSApplication.shared
            let window = UnseenWindow(contentViewController: NSHostingController(rootView: DevicesPane(model: model)))
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            defer { window.close() }
            try await eventually("the Pair window never opened") {
                if window.attachedSheet == nil { NotificationCenter.default.post(name: ScreenTour.showPairing, object: nil) }
                return window.attachedSheet != nil
            }
            devices.become(Self.row("mac", day: 1), Self.row("nas", trust: #""tailnet""#))
            try await eventually("a device on Tailscale wasn't noticed") { model.joined?.device.name == "nas" }
            try await Task.sleep(for: .milliseconds(500))
            #expect(window.attachedSheet != nil)
            devices.become(paired.joined(separator: ","))
            try await eventually("the Pair window stayed open") { window.attachedSheet == nil }
            #expect(model.joined?.notice == notice)
        }
    }
}

private final class UnseenWindow: NSWindow {
    override func beginSheet(_ sheet: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        sheet.alphaValue = 0
        sheet.ignoresMouseEvents = true
        sheet.animationBehavior = .none
        super.beginSheet(sheet, completionHandler: completionHandler)
        sheet.alphaValue = 0
    }
}

struct SyncedWhenTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private let now = Date(timeIntervalSince1970: 1_796_000_000)

    private func ago(_ seconds: Double) -> String {
        DeviceRow.ago(
            now.addingTimeInterval(-seconds), now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    @Test func saysHowLongAgoInTheSmallestUsefulUnit() {
        #expect(ago(0) == "just now")
        #expect(ago(59) == "just now")
        #expect(ago(-30) == "just now")
        #expect(ago(60) == "1 min ago")
        #expect(ago(12 * 60) == "12 min ago")
        #expect(ago(3599) == "59 min ago")
        #expect(ago(3600) == "1 hr ago")
        #expect(ago(3 * 3600) == "3 hr ago")
        #expect(ago(86399) == "23 hr ago")
    }

    @Test func countsDaysThenGivesADate() {
        #expect(ago(86400) == "yesterday")
        #expect(ago(2 * 86400) == "2 days ago")
        #expect(ago(6 * 86400 + 86399) == "6 days ago")
        #expect(ago(7 * 86400) == "Nov 23")
        #expect(ago(364 * 86400) == "Dec 1")
    }

    @Test func addsTheYearPastAYear() {
        #expect(ago(365 * 86400) == "Nov 30, 2025")
    }
}

struct DeviceProblemTests {
    private func row(_ extra: String) throws -> DeviceRow {
        let json = """
            {"name":"pi","fingerprint":"a","short":"a","address":null,"last_synced":"2026-12-02T21:50:00Z",
             \(extra)"trust":["paired"]}
            """
        return try KuraClient.decoder.decode(DeviceRow.self, from: Data(json.utf8))
    }

    @Test func anOldServerWithAnErrorIsOtherAndWithoutOneIsFine() throws {
        #expect(try row(#""last_error":"timed out","#).state == .failed("timed out"))
        #expect(try row(#""last_error":null,"#).issue == nil)
    }

    @Test func anOfflineDeviceThatNeverSyncedIsJustOffline() throws {
        let json = """
            {"name":"pi","fingerprint":"a","short":"a","address":null,"last_synced":null,
             "last_error":"x","problem":"offline","trust":["paired"]}
            """
        let never = try KuraClient.decoder.decode(DeviceRow.self, from: Data(json.utf8))
        #expect(never.state.words() == "Offline")
    }
}

struct PairingTargetTests {
    @Test(arguments: [
        ("", nil),
        (" \n\t ", nil),
        ("studio", "studio"),
        ("  100.101.102.103 ", "100.101.102.103"),
        ("kura://pair?address=100.64.0.7:7879&key=abc\n", "kura://pair?address=100.64.0.7:7879&key=abc"),
    ] as [(String, String?)])
    func whatIsTypedOrPastedIsTrimmedAndBlankIsNothing(entry: String, target: String?) {
        #expect(DevicesModel.target(from: entry) == target)
    }
}

@MainActor
struct DeviceLabelTests {
    private let defaults = emptyDefaults()

    private func open() throws -> DevicesModel {
        let row = try KuraClient.decoder.decode(
            DeviceRow.self, from: Data(
            #"{"name":"Studio Mac","fingerprint":"f1","short":"f1","address":null,"last_synced":null,"last_error":null,"trust":["paired"]}"#.utf8))
        return DevicesModel(
            control: SyncControl(address: "/nonexistent"), devices: [row], refreshes: false, labels: DeviceLabels(defaults: defaults))
    }

    @Test func aChosenNameAndIconShowAtOnceAndAfterARelaunch() throws {
        let model = try open()
        #expect(model.devices[0].title == "Studio Mac" && model.devices[0].symbol == "laptopcomputer")
        model.setLabel(DeviceLabel(name: "  Render Box ", icon: DeviceIcon.server.symbol), for: "f1")
        for devices in [model.devices, try open().devices] {
            #expect(devices[0].title == "Render Box" && devices[0].symbol == "server.rack")
        }
    }

    @Test func resettingTheIconKeepsTheName() throws {
        let model = try open()
        model.setLabel(DeviceLabel(name: "Render Box", icon: DeviceIcon.server.symbol), for: "f1")
        model.setLabel(DeviceLabel(name: "Render Box"), for: "f1")
        #expect(model.devices[0].title == "Render Box" && model.devices[0].symbol == "laptopcomputer")
    }

    @Test func clearingTheNameGoesBackToTheDevicesOwn() throws {
        let model = try open()
        model.setLabel(DeviceLabel(name: "Render Box"), for: "f1")
        model.setLabel(DeviceLabel(name: "   "), for: "f1")
        #expect(model.devices[0].title == "Studio Mac")
        #expect(DeviceLabels(defaults: defaults).all.isEmpty, "an empty label should be removed, not stored")
    }
}

@MainActor
func emptyDefaults() -> UserDefaults {
    let name = "KuraTests.\(Test.current!.name)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}
