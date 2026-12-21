import Foundation
import Network
import Synchronization
import Testing

@testable import Kura

struct SyncControlTests {
    private func answer(_ status: String, _ body: String) -> String {
        UnixServer.answer(status, body)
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

    @Test func aControlAddressIsASocketPathOrALoopbackPortWithItsToken() {
        let socket = ControlEndpoint("/tmp/a b/sync.sock")
        #expect(socket.endpoint == .unix(path: "/tmp/a b/sync.sock") && socket.token == nil)
        let loopback = ControlEndpoint("tcp://c0ffee@127.0.0.1:5123")
        #expect(loopback.endpoint == .hostPort(host: "127.0.0.1", port: 5123) && loopback.token == "c0ffee")
    }

    @Test func aPairingLinkArrivesInAnAnswerThatHasNoEnd() throws {
        let head = "HTTP/1.1 200 OK\r\ncontent-type: application/x-ndjson\r\ntransfer-encoding: chunked\r\n\r\n"
        let line = #"{"link":"kura://pair?address=a:1&key=b"}"#
        #expect(try SyncControl.pairingLink(in: Data(head.utf8)) == nil)
        #expect(try SyncControl.pairingLink(in: Data((head + "29\r\n" + line.dropLast(3)).utf8)) == nil)
        #expect(try SyncControl.pairingLink(in: Data((head + "29\r\n" + line + "\n\r\n").utf8)) == "kura://pair?address=a:1&key=b")
        let refusal = answer("503 Service Unavailable", #"{"code":"no_network","message":"offline"}"#)
        #expect(throws: KuraError.self) { try SyncControl.pairingLink(in: Data(refusal.utf8)) }
    }

    @Test func aPairingLinkEndsWithAnErrorWhenTheServerHangsUp() async throws {
        let path = "/tmp/kura-link-test-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        defer { unlink(path) }
        let line = #"{"link":"kura://pair?address=a:1&key=b"}"#
        let server = try UnixServer(path: path, reply: "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n29\r\n\(line)\n\r\n")
        defer { server.close() }
        var links: [String] = []
        do {
            for try await link in SyncControl(address: path).pairingLink() { links.append(link) }
            Issue.record("a link whose server hung up ended without an error")
        } catch {}
        #expect(links == ["kura://pair?address=a:1&key=b"])
    }

    @Test func readsTheAnswerFromARealSocket() async throws {
        let path = "/tmp/kura-sync-test-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        defer { unlink(path) }
        let server = try UnixServer(path: path, reply: answer("200 OK", "{\"name\":\"mac\",\"fingerprint\":\"ab\",\"short\":\"ab\",\"port\":7879,\"tailscale\":{\"enabled\":false,\"off\":\"not running\"}}"))
        defer { server.close() }
        let device = try await SyncControl(address: path).device()
        #expect(device.name == "mac" && device.port == 7879)
    }

    @Test func anAnswerCutShortIsNotAnAnswerYetAndNonHTTPIsRefused() throws {
        let whole = answer("200 OK", "{}")
        #expect(try HTTPResponse.parse(Data(whole.utf8)) == HTTPResponse(status: 200, body: Data("{}".utf8)))
        #expect(try HTTPResponse.parse(Data(whole.dropLast().utf8)) == nil)
        do {
            _ = try HTTPResponse.parse(Data("hello\r\n\r\n".utf8))
            Issue.record("a reply that isn't HTTP was accepted")
        } catch let error as KuraError {
            #expect(error.code == "bad_response")
        }
    }
}

final class UnixServer: Sendable {
    private let descriptor: Int32
    private let received = Mutex<[String]>([])

    var requests: [String] { received.withLock { $0 } }

    static func answer(_ status: String, _ body: String) -> String {
        "HTTP/1.1 \(status)\r\ncontent-type: application/json\r\ncontent-length: \(body.utf8.count)\r\n\r\n\(body)"
    }

    convenience init(path: String, reply: String) throws {
        try self.init(path: path) { _ in reply }
    }

    init(path: String, reply: @escaping @Sendable (String) -> String) throws {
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
                let count = read(client, &buffer, buffer.count)
                let request = String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
                self.received.withLock { $0.append(request) }
                _ = Array(reply(request).utf8).withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                Foundation.close(client)
            }
        }
    }

    func close() { Foundation.close(descriptor) }
}
