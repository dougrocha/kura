import Foundation

@MainActor
final class ServerProcess {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var process: Process?
    private var stdin: Pipe?
    var onUnexpectedExit: ((String) -> Void)?

    static func binary() -> URL? {
        if let path = ProcessInfo.processInfo.environment["KURA_BIN"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return Bundle.main.url(forAuxiliaryExecutable: "kura-server")
    }

    /// Starts the server, and returns its address and what it printed about
    /// sync before it started listening. With `sync`, it also serves sync to
    /// paired devices on port 7879; tests leave it off so they never touch that
    /// port or this Mac's device key.
    func start(library: String?, sync: Bool = false) async throws -> (url: URL, sync: SyncStatus) {
        stop()
        var syncStatus = SyncStatus.unknown
        guard let binary = Self.binary() else {
            throw Failure(message: "Can't find the kura server. Build the app with `just bundle`, or set KURA_BIN.")
        }

        var arguments = ["--bind", "127.0.0.1:0", "--exit-with-stdin", "--config-api"]
        if let library { arguments += ["--library", library] }
        if sync { arguments.append("--sync") }

        let process = Process()
        let stdin = Pipe()
        let output = Pipe()
        process.executableURL = binary
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = output
        process.standardError = output

        let lines = Self.lines(of: output.fileHandleForReading)
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in self?.exited(finished, status: status) }
        }
        try process.run()
        self.process = process
        self.stdin = stdin

        var log: [String] = []
        for await line in lines {
            if let status = SyncStatus.parse(line) { syncStatus = status }
            if let range = line.range(of: "kura-server listening on "),
                let url = URL(string: String(line[range.upperBound...]))
            {
                if syncStatus == .unknown { syncStatus = .off("This Kura server can't sync.") }
                return (url, syncStatus)
            }
            log.append(line)
        }
        throw Failure(message: log.suffix(5).joined(separator: "\n").nonEmpty ?? "The kura server exited at startup.")
    }

    func stop() {
        guard let process else { return }
        self.process = nil
        stdin = nil
        if process.isRunning { process.terminate() }
    }

    private func exited(_ finished: Process, status: Int32) {
        guard finished === process else { return }
        process = nil
        stdin = nil
        onUnexpectedExit?("The kura server stopped (exit status \(status)).")
    }

    private static func lines(of handle: FileHandle) -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(50))
        Task.detached {
            do {
                for try await line in handle.bytes.lines {
                    print("[kura] \(line)")
                    continuation.yield(line)
                }
            } catch {}
            continuation.finish()
        }
        return stream
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
