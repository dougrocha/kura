import Foundation
import Testing

@testable import Kura

struct SyncControlTests {
    private func answer(_ status: String, _ body: String) -> String {
        "HTTP/1.1 \(status)\r\ncontent-type: application/json\r\ncontent-length: \(body.utf8.count)\r\n\r\n\(body)"
    }

    private func parse(_ text: String) throws -> HTTPResponse? {
        try HTTPResponse.parse(Data(text.utf8))
    }

    @Test func splitsTheStatusFromTheBody() throws {
        let plain = try #require(try parse(answer("200 OK", "{\"ok\":true}\n")))
        #expect(plain.status == 200)
        #expect(String(decoding: plain.body, as: UTF8.self) == "{\"ok\":true}\n")

        let empty = try #require(try parse("HTTP/1.1 204 No Content\r\n\r\n"))
        #expect(empty.status == 204)
        #expect(empty.body.isEmpty)

        let failed = try #require(try parse(answer("409 Conflict", "{\"code\":\"refused\",\"message\":\"wrong code\"}")))
        #expect(failed.status == 409)
        #expect(throws: KuraError.self) { try KuraClient.check(failed.body, status: failed.status) }
    }

    @Test func waitsForTheWholeBody() throws {
        let whole = answer("200 OK", "{\"a\":\"0123456\"}")
        #expect(try parse("") == nil)
        #expect(try parse(String(whole.dropLast())) == nil)
        #expect(try parse(whole + "trailing")?.body == Data("{\"a\":\"0123456\"}".utf8))
    }

    @Test func refusesWhatIsNotHTTP() {
        #expect(throws: KuraError.self) { try parse("garbage\r\n\r\n") }
        #expect(throws: KuraError.self) { try parse("HTTP/1.1 200 OK\r\n\r\n{}") }
    }

    @Test func readsTheServersStartupLines() {
        #expect(SyncStatus.parse("kura-server: sync control at /tmp/a b/sync.sock") == .control("/tmp/a b/sync.sock"))
        #expect(SyncStatus.parse("kura-server: sync is off: port taken") == .off("port taken"))
        #expect(SyncStatus.parse("kura-server listening on http://127.0.0.1:1") == nil)
    }

    @Test func readsDatesWithAndWithoutFractions() throws {
        func synced(_ text: String) throws -> Date? {
            let json = Data(
                "{\"name\":\"a\",\"fingerprint\":\"f\",\"short\":\"s\",\"last_synced\":\"\(text)\",\"last_error\":null}".utf8)
            return try KuraClient.decoder.decode(PairedDevice.self, from: json).lastSynced
        }
        #expect(try synced("2026-12-02T21:47:00Z") != nil)
        #expect(try synced("2026-12-02T21:47:00.123456789+01:00") != nil)
        #expect(throws: DecodingError.self) { try synced("yesterday") }
    }

    /// The server's answer reaches `SyncControl` whole, even when it closes the
    /// connection right after writing it.
    @Test func readsTheAnswerFromARealSocket() async throws {
        let path = "/tmp/kura-sync-test-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        defer { unlink(path) }
        let server = try UnixServer(path: path, reply: answer("200 OK", "{\"name\":\"mac\",\"fingerprint\":\"ab\",\"short\":\"ab\"}"))
        defer { server.close() }
        let device = try await SyncControl(socket: path).device()
        #expect(device == SyncDevice(name: "mac", fingerprint: "ab", short: "ab"))

        let cut = try UnixServer(path: path + "2", reply: String(answer("200 OK", "{}").dropLast()))
        defer { cut.close(); unlink(path + "2") }
        await #expect(throws: KuraError.self) { _ = try await SyncControl(socket: path + "2").devices() }
    }
}

/// Answers each connection with `reply` and hangs up, like the sync server does.
private final class UnixServer: @unchecked Sendable {
    private let descriptor: Int32

    init(path: String, reply: String) throws {
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        let listener = descriptor
        Thread.detachNewThread {
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                var buffer = [UInt8](repeating: 0, count: 4096)
                _ = read(client, &buffer, buffer.count)
                _ = Array(reply.utf8).withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                Foundation.close(client)
            }
        }
    }

    func close() { Foundation.close(descriptor) }
}
