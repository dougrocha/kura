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
              "last_synced":"2026-12-02T21:50:00Z","last_error":null,"trust":["code"],"blocked":false},
             {"name":"server","fingerprint":"b","short":"b","address":"100.1.1.1:7879",
              "last_synced":null,"last_error":"timed out","trust":["code","tailnet"],"blocked":false},
             {"name":"old","fingerprint":"c","short":"c","address":null,
              "last_synced":null,"last_error":null,"trust":[],"blocked":true}]
            """)
        #expect(rows.map(\.viaCode) == [true, true, false])
        #expect(rows.map(\.viaTailscale) == [false, true, false])
        #expect(rows.map(\.isSyncing) == [true, true, false])
    }
}
