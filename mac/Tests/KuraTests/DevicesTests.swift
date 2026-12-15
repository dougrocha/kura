import Foundation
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
             "tailscale":{"enabled":true,"login":"doug@example.com","address":"macbook:7879"}}
            """)
        #expect(signedIn.tailscale.account == .init(login: "doug@example.com", address: "macbook:7879"))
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
              "last_synced":"2026-12-02T21:50:00Z","last_error":null,"trust":["code"]},
             {"name":"server","fingerprint":"b","short":"b","address":"100.1.1.1:7879",
              "last_synced":null,"last_error":"timed out","trust":["code","tailnet"]},
             {"name":"old","fingerprint":"c","short":"c","address":null,
              "last_synced":null,"last_error":null,"trust":[]}]
            """)
        #expect(rows.map(\.viaCode) == [true, true, false])
        #expect(rows.map(\.viaTailscale) == [false, true, false])
        #expect(rows.map(\.isSyncing) == [true, true, false])
    }

    @Test func aScannedLinkMovesToTheNextAddressOnlyWhenOneIsUnreachable() async throws {
        let path = "/tmp/kura-pair-link-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        defer { unlink(path) }
        let server = try UnixServer(path: path) { request in
            if request.hasPrefix("POST /sync/pair") {
                if request.contains("100.64.0.7") {
                    return UnixServer.answer("502 Bad Gateway", #"{"code":"unreachable","message":"no route"}"#)
                }
                if request.contains("192.168.1.20") {
                    return UnixServer.answer("409 Conflict", #"{"code":"refused","message":"wrong code"}"#)
                }
                return UnixServer.answer("200 OK", #"{"name":"mac","fingerprint":"ab","short":"ab"}"#)
            }
            return UnixServer.answer(
                "200 OK",
                request.hasPrefix("GET /sync/devices")
                    ? #"{"paired":[]}"#
                    : #"{"name":"phone","fingerprint":"cd","short":"cd","port":7890,"tailscale":{"enabled":false,"off":"off"}}"#)
        }
        defer { server.close() }
        let defaults = try #require(UserDefaults(suiteName: "DevicesTests.pairLink"))
        defaults.removePersistentDomain(forName: "DevicesTests.pairLink")
        let model = DevicesModel(
            control: SyncControl(address: path), refreshes: false, labels: DeviceLabels(defaults: defaults))
        let link = { (addresses: [String]) in
            try #require(PairLink("kura://pair?" + addresses.map { "address=\($0)&" }.joined() + "code=007406"))
        }

        try await model.pair(link(["100.64.0.7:7879", "10.0.0.9:7879"]))
        await #expect(throws: KuraError.self) { try await model.pair(link(["192.168.1.20:7879", "10.0.0.9:7879"])) }
        await #expect(throws: KuraError.self) { try await model.pair(link(["100.64.0.7:7879"])) }

        let tried = try server.requests.filter { $0.hasPrefix("POST /sync/pair") }.map { request in
            let body = try #require(request.components(separatedBy: "\r\n\r\n").last)
            return try JSONDecoder().decode([String: String].self, from: Data(body.utf8))["address"]
        }
        #expect(tried == ["100.64.0.7:7879", "10.0.0.9:7879", "192.168.1.20:7879", "100.64.0.7:7879"])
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
             \(extra)"trust":["code"]}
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
             "last_error":"x","problem":"offline","trust":["code"]}
            """
        let never = try KuraClient.decoder.decode(DeviceRow.self, from: Data(json.utf8))
        #expect(never.state.words() == "Offline")
    }
}

struct DeviceLabelTests {
    @MainActor @Test func aNameAndIconGivenHereReplaceTheDevicesOwnUntilCleared() throws {
        let defaults = try #require(UserDefaults(suiteName: "DevicesTests.labels"))
        defaults.removePersistentDomain(forName: "DevicesTests.labels")
        let row = try KuraClient.decoder.decode(
            DeviceRow.self, from: Data(
            #"{"name":"Studio Mac","fingerprint":"f1","short":"f1","address":null,"last_synced":null,"last_error":null,"trust":["code"]}"#.utf8))
        let model = DevicesModel(
            control: SyncControl(address: "/nonexistent"), devices: [row], refreshes: false, labels: DeviceLabels(defaults: defaults))
        #expect(model.devices[0].title == "Studio Mac" && model.devices[0].symbol == "laptopcomputer")

        model.setLabel(DeviceLabel(name: "  Render Box ", icon: DeviceIcon.server.symbol), for: "f1")
        #expect(model.devices[0].title == "Render Box" && model.devices[0].symbol == "server.rack")
        let reopened = DevicesModel(
            control: SyncControl(address: "/nonexistent"), devices: [row], refreshes: false, labels: DeviceLabels(defaults: defaults))
        #expect(reopened.devices[0].title == "Render Box", "the label didn't survive a relaunch")

        DeviceLabels(defaults: defaults).applyPartial(DeviceLabel(name: "Studio Server"), for: "f1")
        #expect(DeviceLabels(defaults: defaults).all["f1"] == DeviceLabel(name: "Studio Server", icon: "server.rack"),
                "a name given alone should keep the icon")

        model.setLabel(DeviceLabel(name: "   "), for: "f1")
        #expect(model.devices[0].title == "Studio Mac" && model.devices[0].symbol == "laptopcomputer")
        #expect(DeviceLabels(defaults: defaults).all.isEmpty, "an empty label should be removed, not stored")
    }

    @Test func aPartialLabelOverwritesOnlyTheFieldsItHas() {
        let saved = DeviceLabel(name: "Render Box", icon: "server.rack")
        #expect(saved.applying(DeviceLabel(name: "Studio")) == DeviceLabel(name: "Studio", icon: "server.rack"))
        #expect(saved.applying(DeviceLabel(icon: "pc")) == DeviceLabel(name: "Render Box", icon: "pc"))
        #expect(saved.applying(DeviceLabel(name: "   ")) == saved, "a blank name is no name, so it keeps the saved one")
        #expect(saved.applying(DeviceLabel()) == saved)
        #expect(DeviceLabel().applying(saved) == saved)
    }

    @Test func aPartialLabelForAnUnlabelledDeviceIsStoredAsGiven() throws {
        let defaults = try #require(UserDefaults(suiteName: "DevicesTests.partial"))
        defaults.removePersistentDomain(forName: "DevicesTests.partial")
        let labels = DeviceLabels(defaults: defaults)
        labels.applyPartial(DeviceLabel(), for: "f2")
        #expect(labels.all.isEmpty)
        labels.applyPartial(DeviceLabel(icon: "ipad"), for: "f2")
        #expect(labels.all["f2"] == DeviceLabel(icon: "ipad"))
    }
}
