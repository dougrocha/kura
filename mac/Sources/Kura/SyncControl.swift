import Foundation
import Network

/// What the server said about sync at startup, which is where the app learns
/// the control socket's path.
enum SyncStatus: Equatable, Sendable {
    case unknown
    case control(String)
    case off(String)

    static func parse(_ line: String) -> SyncStatus? {
        if let path = line.after("kura-server: sync control at ") { return .control(path) }
        if let why = line.after("kura-server: sync is off: ") { return .off(why) }
        return nil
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
    let pairedAt: String
    let address: String?
    let lastSynced: String?
    let lastError: String?

    var id: String { fingerprint }
    var syncedAt: Date? { lastSynced.flatMap(Self.date) }

    /// RFC 3339, with or without a fractional second.
    static func date(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? plain.date(from: text)
    }

    /// "Synced 2 minutes ago", for a row's detail line.
    static func synced(_ date: Date, now: Date = .now) -> String {
        if abs(now.timeIntervalSince(date)) < 10 { return "Synced just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Synced " + formatter.localizedString(for: date, relativeTo: now)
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

struct SyncControlError: LocalizedError, Equatable, Sendable {
    let message: String
    var status: Int?
    var errorDescription: String? { message }
}

struct HTTPResponse: Equatable, Sendable {
    let status: Int
    let body: Data

    /// Splits a whole HTTP/1.1 response, read until the connection closed,
    /// into its status and body. A chunked body is joined back together.
    static func parse(_ raw: Data) throws -> HTTPResponse {
        let bytes = [UInt8](raw)
        let separator: [UInt8] = [13, 10, 13, 10]
        guard let end = bytes.firstRange(of: separator) else {
            throw SyncControlError(message: "The sync server sent an incomplete answer.")
        }
        let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/"), let status = Int(statusLine[1]) else {
            throw SyncControlError(message: "The sync server sent something that isn't HTTP.")
        }
        let chunked = lines.contains {
            let header = $0.lowercased()
            return header.hasPrefix("transfer-encoding:") && header.contains("chunked")
        }
        let rest = Array(bytes[end.upperBound...])
        return HTTPResponse(status: status, body: Data(chunked ? try unchunk(rest) : rest))
    }

    private static func unchunk(_ bytes: [UInt8]) throws -> [UInt8] {
        let crlf: [UInt8] = [13, 10]
        let broken = SyncControlError(message: "The sync server sent a damaged answer.")
        var body: [UInt8] = []
        var position = 0
        while true {
            guard let eol = bytes[position...].firstRange(of: crlf) else { throw broken }
            let sizeText = String(decoding: bytes[position..<eol.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else { throw broken }
            position = eol.upperBound
            if size == 0 { return body }
            guard position + size <= bytes.count else { throw broken }
            body += bytes[position..<position + size]
            position += size + crlf.count
        }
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

    func unpair(_ fingerprint: String) async throws {
        _ = try await request("DELETE", "/sync/devices/\(fingerprint)")
    }

    func syncNow() async throws {
        _ = try await request("POST", "/sync/now")
    }

    private struct Paired: Decodable { let paired: [PairedDevice] }
    private struct Found: Decodable { let nearby: [NearbyDevice] }
    private struct Failure: Decodable { let error: String }

    private func send<T: Decodable>(
        _ method: String, _ path: String, as type: T.Type = T.self, body: [String: String]? = nil
    ) async throws -> T {
        let response = try await request(method, path, body: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(T.self, from: response.body)
        } catch {
            throw SyncControlError(message: "The sync server sent an answer the app doesn't understand.")
        }
    }

    private func request(_ method: String, _ path: String, body: [String: String]? = nil) async throws -> HTTPResponse {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        var head = "\(method) \(path) HTTP/1.1\r\nHost: kura\r\nConnection: close\r\nAccept: application/json\r\n"
        if body != nil { head += "Content-Type: application/json\r\n" }
        head += "Content-Length: \(payload.count)\r\n\r\n"

        let raw = try await Exchange(socket: socket, timeout: timeout).run(Data(head.utf8) + payload)
        let response = try HTTPResponse.parse(raw)
        guard response.status < 400 else {
            let message = (try? JSONDecoder().decode(Failure.self, from: response.body))?.error
            throw SyncControlError(message: message ?? "The sync server answered with status \(response.status).", status: response.status)
        }
        return response
    }
}

/// One request and its answer. Every callback runs on `queue`, which is what
/// keeps the unchecked `Sendable` honest.
private final class Exchange: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "kura.sync-control")
    private let timeout: TimeInterval
    private var received = Data()
    private var continuation: CheckedContinuation<Data, Error>?

    init(socket: String, timeout: TimeInterval) {
        connection = NWConnection(to: .unix(path: socket), using: .tcp)
        self.timeout = timeout
    }

    func run(_ request: Data) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.continuation = continuation
                    self.connection.stateUpdateHandler = { state in self.changed(to: state, request: request) }
                    self.connection.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + self.timeout) {
                        self.finish(.failure(SyncControlError(message: "The sync server didn't answer.")))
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
            // Closing the connection also fails it, sometimes before the last bytes are
            // delivered, so whatever arrived by then is the answer.
            if received.isEmpty {
                finish(.failure(SyncControlError(message: "Can't reach the sync server (\(error.localizedDescription)).")))
            } else {
                finish(.success(received))
            }
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            if let data { self.received.append(data) }
            if let error {
                self.finish(.failure(error))
            } else if complete {
                self.finish(.success(self.received))
            } else {
                self.receive()
            }
        }
    }

    private func finish(_ result: Result<Data, Error>) {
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
