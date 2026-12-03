import Foundation
import Network

/// What the server said about sync at startup, which is where the app learns
/// the control socket's path.
enum SyncStatus: Equatable, Sendable {
    case unknown
    case control(String)
    case off(String)
}

/// The `sync` object of the ready line: `{"control": path}` or `{"off": why}`.
extension SyncStatus: Decodable {
    private enum Key: String, CodingKey { case control, off }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if let path = try container.decodeIfPresent(String.self, forKey: .control) {
            self = .control(path)
        } else if let why = try container.decodeIfPresent(String.self, forKey: .off) {
            self = .off(why)
        } else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "sync has neither control nor off"))
        }
    }
}

/// The one line the server prints when it is ready for requests:
/// `kura-server ready {"url":"http://127.0.0.1:PORT","sync":{"control":"/path/sync.sock"}}`.
/// `sync` is missing when the server wasn't asked to sync. The app reads this
/// line and no other.
struct ServerReady: Decodable, Equatable, Sendable {
    let url: URL
    let sync: SyncStatus?

    private static let prefix = "kura-server ready "

    static func parse(_ line: String) -> ServerReady? {
        guard line.hasPrefix(prefix) else { return nil }
        return try? JSONDecoder().decode(ServerReady.self, from: Data(line.dropFirst(prefix.count).utf8))
    }
}

struct SyncDevice: Decodable, Equatable, Sendable {
    let name: String
    let fingerprint: String
    let short: String
}

struct PairedDevice: Decodable, Equatable, Identifiable, Sendable {
    let name: String
    let fingerprint: String
    let short: String
    let lastSynced: Date?
    let lastError: String?

    var id: String { fingerprint }

    @MainActor private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    /// "Synced 2 minutes ago", for a row's detail line.
    @MainActor static func synced(_ date: Date, now: Date = .now) -> String {
        if abs(now.timeIntervalSince(date)) < 10 { return "Synced just now" }
        return "Synced " + relative.localizedString(for: date, relativeTo: now)
    }
}

struct NearbyDevice: Decodable, Equatable, Identifiable, Sendable {
    let name: String
    let fingerprint: String
    let short: String
    let address: String
    let paired: Bool

    var id: String { fingerprint }
}

struct PairingCode: Decodable, Equatable, Sendable {
    let code: String
    let seconds: Int
}

struct HTTPResponse: Equatable, Sendable {
    let status: Int
    let body: Data

    /// The status and body in `raw`, or nil while `raw` is short of the whole
    /// answer: the head, then as many body bytes as its `Content-Length` says.
    /// The server sends one with every body.
    static func parse(_ raw: Data) throws -> HTTPResponse? {
        let bytes = [UInt8](raw)
        guard let end = bytes.firstRange(of: [13, 10, 13, 10]) else { return nil }
        let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/"), let status = Int(statusLine[1]) else {
            throw KuraError(code: "bad_response", message: "The sync server sent something that isn't HTTP.")
        }
        let length = lines.lazy.compactMap { line -> Int? in
            guard let value = line.lowercased().after("content-length:") else { return nil }
            return Int(value)
        }.first
        if length == nil, status == 204 { return HTTPResponse(status: status, body: Data()) }
        guard let length else {
            throw KuraError(code: "bad_response", message: "The sync server sent an answer the app can't read.")
        }
        let body = bytes[end.upperBound...]
        return body.count < length ? nil : HTTPResponse(status: status, body: Data(body.prefix(length)))
    }
}

/// Talks to the sync server's control socket: HTTP/1.1 over a Unix socket.
/// These routes are never on a TCP port, so a web page can't reach them.
struct SyncControl: Sendable {
    let socket: String
    var timeout: TimeInterval = 15

    func device() async throws -> SyncDevice {
        try await send("GET", "/sync/device")
    }

    func devices() async throws -> [PairedDevice] {
        try await send("GET", "/sync/devices", as: Paired.self).paired
    }

    func nearby() async throws -> [NearbyDevice] {
        try await send("GET", "/sync/nearby", as: Found.self).nearby
    }

    func pairing() async throws -> PairingCode {
        try await send("POST", "/sync/pairing")
    }

    func pair(address: String, code: String) async throws -> SyncDevice {
        try await send("POST", "/sync/pair", body: ["address": address, "code": code])
    }

    /// A device that is already gone counts as unpaired.
    func unpair(_ fingerprint: String) async throws {
        let response = try await exchange("DELETE", "/sync/devices/\(fingerprint)")
        if response.status != 404 { try KuraClient.check(response.body, status: response.status) }
    }

    /// Asks for a pull round and waits for it, then returns the paired devices
    /// as the round left them. The server waits up to 30 s for the round.
    func syncNow() async throws -> [PairedDevice] {
        try await SyncControl(socket: socket, timeout: 35).send("POST", "/sync/now", as: Paired.self).paired
    }

    private struct Paired: Decodable { let paired: [PairedDevice] }
    private struct Found: Decodable { let nearby: [NearbyDevice] }

    private func send<T: Decodable>(
        _ method: String, _ path: String, as type: T.Type = T.self, body: [String: String]? = nil
    ) async throws -> T {
        let response = try await request(method, path, body: body)
        do {
            return try KuraClient.decoder.decode(T.self, from: response.body)
        } catch {
            throw KuraError(code: "bad_response", message: "The sync server sent an answer the app doesn't understand.")
        }
    }

    private func request(_ method: String, _ path: String, body: [String: String]? = nil) async throws -> HTTPResponse {
        let response = try await exchange(method, path, body: body)
        try KuraClient.check(response.body, status: response.status)
        return response
    }

    private func exchange(_ method: String, _ path: String, body: [String: String]? = nil) async throws -> HTTPResponse {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        var head = "\(method) \(path) HTTP/1.1\r\nHost: kura\r\nConnection: close\r\nAccept: application/json\r\n"
        if body != nil { head += "Content-Type: application/json\r\n" }
        head += "Content-Length: \(payload.count)\r\n\r\n"
        return try await Exchange(socket: socket, timeout: timeout).run(Data(head.utf8) + payload)
    }
}

/// One request and its answer. Every callback runs on `queue`, which is what
/// keeps the unchecked `Sendable` honest.
private final class Exchange: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "kura.sync-control")
    private let timeout: TimeInterval
    private var received = Data()
    private var continuation: CheckedContinuation<HTTPResponse, Error>?

    init(socket: String, timeout: TimeInterval) {
        connection = NWConnection(to: .unix(path: socket), using: .tcp)
        self.timeout = timeout
    }

    func run(_ request: Data) async throws -> HTTPResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.continuation = continuation
                    self.connection.stateUpdateHandler = { state in self.changed(to: state, request: request) }
                    self.connection.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + self.timeout) {
                        self.finish(.failure(KuraError(code: "no_answer", message: "The sync server didn't answer.")))
                    }
                }
            }
        } onCancel: {
            queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    private func changed(to state: NWConnection.State, request: Data) {
        switch state {
        case .ready:
            connection.send(content: request, completion: .contentProcessed { error in
                if let error { self.finish(.failure(error)) }
            })
            receive()
        case .waiting(let error), .failed(let error):
            // A socket nobody listens on waits for someone to, and the app wants an answer now.
            finish(.failure(KuraError(code: "unreachable", message: "Can't reach the sync server (\(error.localizedDescription)).")))
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            if let data { self.received.append(data) }
            if let error {
                self.finish(.failure(error))
                return
            }
            do {
                if let response = try HTTPResponse.parse(self.received) {
                    self.finish(.success(response))
                } else if complete {
                    self.finish(.failure(KuraError(code: "bad_response", message: "The sync server hung up before it finished answering.")))
                } else {
                    self.receive()
                }
            } catch {
                self.finish(.failure(error))
            }
        }
    }

    private func finish(_ result: Result<HTTPResponse, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        connection.cancel()
        continuation.resume(with: result)
    }
}

extension String {
    fileprivate func after(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        let rest = dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }
}
