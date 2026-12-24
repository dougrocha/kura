import Foundation
import Network
import Synchronization

enum SyncStatus: Equatable, Sendable {
    case unknown
    case control(String)
    case off(String)
}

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

struct ServerReady: Decodable, Equatable, Sendable {
    let url: URL
    let sync: SyncStatus?

    private static let prefix = "kura-server ready "

    static func parse(_ line: String) -> ServerReady? {
        guard line.hasPrefix(prefix) else { return nil }
        return try? JSONDecoder().decode(ServerReady.self, from: Data(line.dropFirst(prefix.count).utf8))
    }
}

struct DeviceIdentity: Decodable, Equatable, Sendable {
    let name: String
    let fingerprint: String
    let short: String
}

struct ThisDevice: Decodable, Equatable, Sendable {
    let name: String
    let fingerprint: String
    let short: String
    let port: Int
    let tailscale: TailscaleStatus
}

struct TailscaleStatus: Decodable, Equatable, Sendable {
    struct Account: Decodable, Equatable, Sendable {
        let login: String
        let address: String
    }

    enum State: Equatable, Sendable {
        case signedIn(Account)
        case off(String)
    }

    let enabled: Bool
    let state: State

    private enum Key: String, CodingKey { case enabled, off }

    init(enabled: Bool, state: State) {
        self.enabled = enabled
        self.state = state
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        if let why = try container.decodeIfPresent(String.self, forKey: .off) {
            state = .off(why)
        } else {
            state = .signedIn(try Account(from: decoder))
        }
    }

    var account: Account? {
        if case .signedIn(let account) = state { account } else { nil }
    }
}

struct DeviceRow: Decodable, Equatable, Identifiable, Sendable {
    /// Read from the server's list of `"paired"` and `"tailnet"`.
    struct Trust: Decodable, Equatable, Sendable {
        let paired: Bool
        let tailnet: Bool

        private enum By: String, Decodable { case paired, tailnet }

        init(from decoder: Decoder) throws {
            let list = try decoder.singleValueContainer().decode([By].self)
            paired = list.contains(.paired)
            tailnet = list.contains(.tailnet)
        }
    }

    enum Problem: String, Decodable, Sendable {
        case offline, refused, diverged, other

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Problem(rawValue: raw) ?? .other
        }
    }

    let name: String
    let fingerprint: String
    let short: String
    let address: String?
    let tailscaleName: String?
    let pairedAt: Date?
    let lastSynced: Date?
    let lastError: String?
    let problem: Problem?
    let trust: Trust
    var label = DeviceLabel()

    private enum CodingKeys: String, CodingKey {
        case name, fingerprint, short, address, tailscaleName, pairedAt, lastSynced, lastError, problem, trust
    }

    var id: String { fingerprint }
    var title: String { label.name ?? name }
    var viaTailscale: Bool { trust.tailnet }
    var isPaired: Bool { trust.paired }
    var isSyncing: Bool { isPaired || viaTailscale }

    var issue: Problem? { problem ?? (lastError == nil ? nil : .other) }

    nonisolated static func ago(
        _ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        let days = seconds / 86400
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86400: return "\(seconds / 3600) hr ago"
        default: break
        }
        if days == 1 { return "yesterday" }
        if days < 7 { return "\(days) days ago" }
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .month(.abbreviated).day()
        if days >= 365 { style = style.year() }
        return date.formatted(style)
    }

    nonisolated static func synced(_ date: Date, now: Date = .now) -> String {
        "Synced " + ago(date, now: now)
    }
}

struct HTTPResponse: Equatable, Sendable {
    let status: Int
    let body: Data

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

struct SyncControl: Sendable {
    let endpoint: ControlEndpoint
    var timeout: TimeInterval

    init(address: String, timeout: TimeInterval = 15) {
        endpoint = ControlEndpoint(address)
        self.timeout = timeout
    }

    func device() async throws -> ThisDevice {
        try await send("GET", "/sync/device")
    }

    func devices() async throws -> [DeviceRow] {
        try await send("GET", "/sync/devices", as: Rows.self).paired
    }

    func pairingLink() -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let request: Data
            do {
                request = try message("POST", "/sync/pairing")
            } catch {
                continuation.finish(throwing: error)
                return
            }
            let connection = NWConnection(to: endpoint.endpoint, using: .tcp)
            continuation.onTermination = { _ in connection.cancel() }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: request, completion: .contentProcessed { error in
                        if let error { continuation.finish(throwing: error) }
                    })
                    Self.readLink(from: connection, after: Data(), into: continuation)
                case .waiting(let error), .failed(let error):
                    continuation.finish(throwing: KuraError.notAnswering(error))
                default:
                    break
                }
            }
            connection.start(queue: DispatchQueue(label: "kura.pairing-link"))
        }
    }

    private static func readLink(
        from connection: NWConnection, after earlier: Data, into links: AsyncThrowingStream<String, any Error>.Continuation
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            var received = earlier + (data ?? Data())
            do {
                if let error { throw error }
                if let link = try pairingLink(in: received) {
                    links.yield(link)
                    received = Data("HTTP/1.1 200".utf8)
                }
                if complete { throw KuraError(code: "hung_up", message: "The sync server hung up.") }
                readLink(from: connection, after: received, into: links)
            } catch {
                links.finish(throwing: error)
            }
        }
    }

    static func pairingLink(in received: Data) throws -> String? {
        guard received.starts(with: Data("HTTP/1.1 200".utf8)) else {
            if let refusal = try HTTPResponse.parse(received) { try KuraClient.check(refusal.body, status: refusal.status) }
            return nil
        }
        struct Shown: Decodable { let link: String }
        for line in received.split(separator: UInt8(ascii: "\n")) where line.first == UInt8(ascii: "{") {
            if let shown = try? JSONDecoder().decode(Shown.self, from: Data(line)) { return shown.link }
        }
        return nil
    }

    func setTailscale(_ enabled: Bool) async throws -> ThisDevice {
        try await send("PUT", "/sync/settings", body: ["tailscale": enabled])
    }

    func pair(_ target: String) async throws -> DeviceIdentity {
        try await patient.send("POST", "/sync/pair", body: ["address": target])
    }

    func remove(_ fingerprint: String) async throws {
        let response = try await exchange("DELETE", "/sync/devices/\(fingerprint)")
        if response.status != 404 { try KuraClient.check(response.body, status: response.status) }
    }

    private static let serverRoundWait: TimeInterval = 30

    private var patient: SyncControl {
        var patient = self
        patient.timeout = Self.serverRoundWait + 5
        return patient
    }

    func syncNow() async throws -> [DeviceRow] {
        try await patient.send("POST", "/sync/now", as: Rows.self).paired
    }

    private struct Rows: Decodable { let paired: [DeviceRow] }

    private func send<T: Decodable>(
        _ method: String, _ path: String, as type: T.Type = T.self, body: (any Encodable)? = nil
    ) async throws -> T {
        let response = try await request(method, path, body: body)
        do {
            return try KuraClient.decoder.decode(T.self, from: response.body)
        } catch {
            throw KuraError(code: "bad_response", message: "The sync server sent an answer the app doesn't understand.")
        }
    }

    private func request(_ method: String, _ path: String, body: (any Encodable)? = nil) async throws -> HTTPResponse {
        let response = try await exchange(method, path, body: body)
        try KuraClient.check(response.body, status: response.status)
        return response
    }

    private func exchange(_ method: String, _ path: String, body: (any Encodable)? = nil) async throws -> HTTPResponse {
        try await Exchange(to: endpoint.endpoint, timeout: timeout).run(message(method, path, body: body))
    }

    private func message(_ method: String, _ path: String, body: (any Encodable)? = nil) throws -> Data {
        let payload = try body.map { try JSONEncoder().encode($0) } ?? Data()
        var head = "\(method) \(path) HTTP/1.1\r\nHost: kura\r\nConnection: close\r\nAccept: application/json\r\n"
        if body != nil { head += "Content-Type: application/json\r\n" }
        if let token = endpoint.token { head += "Authorization: Bearer \(token)\r\n" }
        head += "Content-Length: \(payload.count)\r\n\r\n"
        return Data(head.utf8) + payload
    }
}

struct ControlEndpoint: Equatable, Sendable {
    let endpoint: NWEndpoint
    let token: String?

    init(_ address: String) {
        guard let url = URL(string: address), url.scheme == "tcp", let host = url.host(), let port = url.port,
            let port = NWEndpoint.Port(rawValue: UInt16(port))
        else {
            endpoint = .unix(path: address)
            token = nil
            return
        }
        endpoint = .hostPort(host: NWEndpoint.Host(host), port: port)
        token = url.user(percentEncoded: false)
    }
}

private final class Exchange: Sendable {
    private struct State {
        var received = Data()
        var continuation: CheckedContinuation<HTTPResponse, Error>?
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "kura.sync-control")
    private let timeout: TimeInterval
    private let state = Mutex(State())

    init(to endpoint: NWEndpoint, timeout: TimeInterval) {
        connection = NWConnection(to: endpoint, using: .tcp)
        self.timeout = timeout
    }

    func run(_ request: Data) async throws -> HTTPResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.state.withLock { $0.continuation = continuation }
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
            finish(.failure(KuraError.notAnswering(error)))
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            let received = self.state.withLock { state in
                if let data { state.received.append(data) }
                return state.received
            }
            if let error {
                self.finish(.failure(error))
                return
            }
            do {
                if let response = try HTTPResponse.parse(received) {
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
        guard let continuation = state.withLock({ state in state.continuation.take() }) else { return }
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

extension KuraError {
    fileprivate static func notAnswering(_ error: NWError) -> KuraError {
        KuraError(code: "unreachable", message: "Kura's sync server isn't answering. \(error.localizedDescription)")
    }
}
