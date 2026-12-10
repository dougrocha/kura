import Foundation
import Testing

@testable import Kura

/// The Swift decoders read what the Rust server writes.
@MainActor
struct DevicesTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try KuraClient.decoder.decode(type, from: Data(json.utf8))
    }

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
}
