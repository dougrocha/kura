import Foundation
import Testing

@testable import Kura

struct SyncControlTests {
    private func answer(_ status: String, _ body: String) -> String {
        "HTTP/1.1 \(status)\r\ncontent-type: application/json\r\ncontent-length: \(body.utf8.count)\r\n\r\n\(body)"
    }

    @Test func readsTheServersReadyLine() throws {
        let url = try #require(URL(string: "http://127.0.0.1:1"))
        let syncing = ServerReady.parse(
            #"kura-server ready {"url":"http://127.0.0.1:1","sync":{"control":"/tmp/a b/sync.sock"}}"#)
        #expect(syncing == ServerReady(url: url, sync: .control("/tmp/a b/sync.sock")))
        let off = ServerReady.parse(#"kura-server ready {"url":"http://127.0.0.1:1","sync":{"off":"port taken"}}"#)
        #expect(off == ServerReady(url: url, sync: .off("port taken")))
        let plain = ServerReady.parse(#"kura-server ready {"url":"http://127.0.0.1:1"}"#)
        #expect(plain == ServerReady(url: url, sync: nil))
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
