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

/// `GET /sync/device`. `pair` and the other routes that name a device answer
/// with just its identity, so `port` and `tailscale` are absent there.
struct SyncDevice: Decodable, Equatable, Sendable {
    let name: String
    let fingerprint: String
    let short: String
    /// The port this device's sync server listens on.
    var port: Int? = nil
    var tailscale: TailscaleStatus? = nil
}

/// Whether syncing over Tailscale is on, and either who this device is signed in
/// as or why it isn't: `{enabled, login, name, address, ips}` or `{enabled, off}`.
struct TailscaleStatus: Decodable, Equatable, Sendable {
    struct Account: Decodable, Equatable, Sendable {
        let login: String
        /// This device's name on the tailnet.
        let name: String
        /// What another device types to reach this one, such as `arsene:7879`.
        let address: String
        let ips: [String]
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

/// One device in `GET /sync/devices`: paired with a code, vouched for by
/// Tailscale, or removed.
struct DeviceRow: Decodable, Equatable, Identifiable, Sendable {
    let name: String
    let fingerprint: String
    let short: String
    /// Null for a device only Tailscale vouches for.
    let pairedAt: Date?
    let address: String?
    let lastSynced: Date?
    let lastError: String?
    /// Why it is trusted: "code", "tailnet". Empty when it isn't.
    let trust: [String]
    /// It was removed and isn't syncing. It can be brought back.
    let blocked: Bool

    var id: String { fingerprint }
    var viaTailscale: Bool { trust.contains("tailnet") }
    var viaCode: Bool { trust.contains("code") }
    var isSyncing: Bool { !blocked && !trust.isEmpty }
    var isFailing: Bool { isSyncing && lastError != nil }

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

    /// How it's trusted, as a row shows it: "Tailscale", "code" or "Tailscale, code".
    var trustLabel: String {
        [viaTailscale ? "Tailscale" : nil, viaCode ? "code" : nil].compactMap(\.self).joined(separator: ", ")
    }

    /// A row's detail line: "Synced 2 minutes ago · Tailscale", the last error, or "Not syncing".
    @MainActor func subtitle(now: Date = .now) -> String {
        if !isSyncing { return "Not syncing" }
        if let lastError { return lastError }
        let when = lastSynced.map { Self.synced($0, now: now) } ?? "Not synced yet"
        return "\(when) · \(trustLabel)"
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

    func devices() async throws -> [DeviceRow] {
        try await send("GET", "/sync/devices", as: Rows.self).paired
    }

    func nearby() async throws -> [NearbyDevice] {
        try await send("GET", "/sync/nearby", as: Found.self).nearby
    }

    func pairing() async throws -> PairingCode {
        try await send("POST", "/sync/pairing")
    }

    /// Turns syncing over Tailscale on or off, and returns this device as `device()` does.
    func setTailscale(_ enabled: Bool) async throws -> SyncDevice {
        try await send("PUT", "/sync/settings", body: ["tailscale": enabled])
    }

    /// Pairs with the device at `address` (or named so). Without a `code` that is
    /// for a device of yours on Tailscale, and any other answers `code_needed`.
    func pair(address: String, code: String? = nil) async throws -> SyncDevice {
        try await send("POST", "/sync/pair", body: PairRequest(address: address, code: code))
    }

    /// Removes a device and keeps it out. A device that is already gone counts as removed.
    func remove(_ fingerprint: String) async throws {
        let response = try await exchange("DELETE", "/sync/devices/\(fingerprint)")
        if response.status != 404 { try KuraClient.check(response.body, status: response.status) }
    }

    /// Asks for a pull round and waits for it, then returns the devices
    /// as the round left them. The server waits up to 30 s for the round.
    func syncNow() async throws -> [DeviceRow] {
        try await SyncControl(socket: socket, timeout: 35).send("POST", "/sync/now", as: Rows.self).paired
    }

    private struct Rows: Decodable { let paired: [DeviceRow] }
    private struct PairRequest: Encodable {
        let address: String
        let code: String?
    }
    private struct Found: Decodable { let nearby: [NearbyDevice] }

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
        let payload = try body.map { try JSONEncoder().encode($0) } ?? Data()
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

extension KuraError {
    /// `POST /sync/pair` answers this for a device that isn't yours on Tailscale.
    var needsCode: Bool { code == "code_needed" }
}
