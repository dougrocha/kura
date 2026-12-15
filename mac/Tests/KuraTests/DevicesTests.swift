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

    @Test func pairingAgainSendsTheFingerprintAndNoAddressEvenWithASameNamedDeviceNearby() async throws {
        let path = "/tmp/kura-pair-again-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        defer { unlink(path) }
        let server = try UnixServer(path: path) { request in
            if request.hasPrefix("POST /sync/pair") {
                if request.contains("ffff") {
                    return UnixServer.answer("404 Not Found", #"{"code":"not_found","message":"unknown"}"#)
                }
                return request.contains(#""code""#)
                    ? UnixServer.answer("200 OK", #"{"name":"iPhone","fingerprint":"71c0","short":"71c0"}"#)
                    : UnixServer.answer("409 Conflict", #"{"code":"code_needed","message":"needs a code"}"#)
            }
            return UnixServer.answer(
                "200 OK",
                request.hasPrefix("GET /sync/devices")
                    ? #"{"paired":[]}"#
                    : #"{"name":"mac","fingerprint":"ab","short":"ab","port":7879,"tailscale":{"enabled":false,"off":"off"}}"#)
        }
        defer { server.close() }
        let defaults = try #require(UserDefaults(suiteName: "DevicesTests.pairAgain"))
        defaults.removePersistentDomain(forName: "DevicesTests.pairAgain")
        let row = try decode(
            DeviceRow.self,
            #"{"name":"iPhone","fingerprint":"71c0","short":"71c0","address":"100.64.0.44:7890","last_synced":null,"last_error":"refused","problem":"refused","trust":["code"]}"#)
        let sameName = try decode(
            NearbyDevice.self, #"{"name":"iPhone","fingerprint":"f2a8","short":"f2a8","address":"192.168.1.9:7879","paired":false}"#)
        let model = DevicesModel(
            control: SyncControl(address: path), devices: [row], nearby: [sameName], refreshes: false,
            labels: DeviceLabels(defaults: defaults))

        #expect(await model.pairKnown(row))
        let unknown = try decode(
            DeviceRow.self,
            #"{"name":"iPhone","fingerprint":"ffff","short":"ffff","address":null,"last_synced":null,"trust":[]}"#)
        #expect(await model.pairKnown(unknown) == false, "a device the server doesn't know can't be paired again")
        #expect(model.error != nil)
        try await model.pairAgain(row, code: "482 913")

        let bodies = try server.requests.filter { $0.hasPrefix("POST /sync/pair") }.map { request in
            let body = try #require(request.components(separatedBy: "\r\n\r\n").last)
            return try JSONDecoder().decode([String: String].self, from: Data(body.utf8))
        }
        #expect(bodies == [["fingerprint": "71c0"], ["fingerprint": "ffff"], ["fingerprint": "71c0", "code": "482913"]])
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
    private func row(_ extra: String, trust: String = #"["code"]"#) throws -> DeviceRow {
        let json = """
            {"name":"pi","fingerprint":"a","short":"a","address":null,"last_synced":"2026-12-02T21:50:00Z",
             \(extra)"trust":\(trust)}
            """
        return try KuraClient.decoder.decode(DeviceRow.self, from: Data(json.utf8))
    }

    @Test func onlyRefusedDivergedAndOtherNeedTheOwner() throws {
        let needs = try ["offline", "refused", "diverged", "other", "from-the-future"].map {
            try row(#""last_error":"x","problem":"\#($0)","#).needsAction
        }
        #expect(needs == [false, true, true, true, true])
    }

    @Test func anOldServerWithAnErrorIsOtherAndWithoutOneIsFine() throws {
        let failing = try row(#""last_error":"timed out","#)
        #expect(failing.issue == .other && failing.needsAction)
        let fine = try row(#""last_error":null,"#)
        #expect(fine.issue == nil && !fine.needsAction)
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

struct DeviceActionTests {
    private func row(_ extra: String, trust: String = #"["code"]"#) throws -> DeviceRow {
        let json = """
            {"name":"pi","fingerprint":"a","short":"a","address":null,"last_synced":null,
             \(extra)"trust":\(trust)}
            """
        return try KuraClient.decoder.decode(DeviceRow.self, from: Data(json.utf8))
    }

    @Test func eachStateCarriesItsWordsToneAndAction() throws {
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let when = now.addingTimeInterval(-300)
        let synced = DeviceState.synced(when)
        #expect(synced.words(now: now) == "Synced 5 min ago" && synced.tone == .green && synced.action == nil)
        let never = DeviceState.neverSynced
        #expect(never.words() == "Not synced yet" && never.tone == .grey && never.action == nil)
        let offline = DeviceState.offline(since: when)
        #expect(offline.words(now: now) == "Offline, synced 5 min ago" && offline.tone == .grey && offline.action == nil)
        #expect(DeviceState.unpaired.words() == "Not paired" && DeviceState.unpaired.action == .pair)
        #expect(DeviceState.failed("x").words() == "Sync failed" && DeviceState.failed("x").tone == .red)
        #expect(try row("").state == .neverSynced)
        #expect(try row("", trust: "[]").state == .unpaired)
    }

    @Test func eachProblemOffersOneWayForward() throws {
        #expect(try row("", trust: "[]").state.action == .pair)
        #expect(try row(#""last_error":"x","problem":"refused","#).state.action == .pair)
        #expect(try row(#""last_error":"x","problem":"other","#).state.action == .tryAgain)
        #expect(try row(#""last_error":"x","problem":"diverged","#).state.action == .tryAgain)
        #expect(try row(#""last_error":"x","problem":"diverged","#).state.tone == .red)
        #expect(try row("").state.action == nil)
    }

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
                "pairing again with only a name should keep the icon")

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
