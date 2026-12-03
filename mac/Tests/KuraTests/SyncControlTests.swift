import Foundation
import Testing

@testable import Kura

struct SyncControlTests {
    private func parse(_ text: String) throws -> HTTPResponse {
        try HTTPResponse.parse(Data(text.utf8))
    }

    @Test func splitsTheStatusFromTheBody() throws {
        let plain = try parse("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 11\r\n\r\n{\"ok\":true}\n")
        #expect(plain.status == 200)
        #expect(String(decoding: plain.body, as: UTF8.self) == "{\"ok\":true}\n")

        let empty = try parse("HTTP/1.1 204 No Content\r\n\r\n")
        #expect(empty.status == 204)
        #expect(empty.body.isEmpty)

        let failed = try parse("HTTP/1.1 409 Conflict\r\nContent-Length: 20\r\n\r\n{\"error\":\"wrong code\"}")
        #expect(failed.status == 409)
    }

    @Test func joinsAChunkedBody() throws {
        let chunked = try parse(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n{\"a\":\r\nA;ext=1\r\n\"0123456\"}\r\n0\r\n\r\n")
        #expect(chunked.status == 200)
        #expect(String(decoding: chunked.body, as: UTF8.self) == "{\"a\":\"0123456\"}")
    }

    @Test func refusesWhatIsNotHTTP() {
        #expect(throws: SyncControlError.self) { try parse("") }
        #expect(throws: SyncControlError.self) { try parse("garbage\r\n\r\n") }
        #expect(throws: SyncControlError.self) { try parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n9\r\nshort") }
    }

    @Test func readsTheServersStartupLines() {
        #expect(SyncStatus.parse("kura-server: sync control at /tmp/a b/sync.sock") == .control("/tmp/a b/sync.sock"))
        #expect(SyncStatus.parse("kura-server: sync is off: port taken") == .off("port taken"))
        #expect(SyncStatus.parse("kura-server listening on http://127.0.0.1:1") == nil)
    }

    @Test func readsDatesWithAndWithoutFractions() {
        #expect(PairedDevice.date("2026-12-02T21:47:00Z") != nil)
        #expect(PairedDevice.date("2026-12-02T21:47:00.123456789+01:00") != nil)
        #expect(PairedDevice.date("yesterday") == nil)
    }
}
