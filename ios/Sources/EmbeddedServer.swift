import Foundation

@MainActor
final class EmbeddedServer {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Reply: Decodable {
        let error: String?
    }

    static var defaultLibrary: URL {
        URL.applicationSupportDirectory.appending(path: "Kura", directoryHint: .isDirectory)
    }

    func start(library: String?, sync: Bool = false) async throws -> (url: URL, sync: SyncStatus) {
        let ready = try await Self.ready(library: library.map { URL(filePath: $0) } ?? Self.defaultLibrary)
        return (ready.url, ready.sync ?? .off("Syncing from the iPhone isn't built yet."))
    }

    private static func ready(library: URL) async throws -> ServerReady {
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let path = library.path(percentEncoded: false)
        let reply = await Task.detached {
            guard let raw = kura_start(path) else { return #"{"error":"Kura's server gave no answer."}"# }
            defer { kura_free(raw) }
            return String(cString: raw)
        }.value
        let data = Data(reply.utf8)
        if let why = try? JSONDecoder().decode(Reply.self, from: data).error {
            throw Failure(message: why)
        }
        return try JSONDecoder().decode(ServerReady.self, from: data)
    }
}
