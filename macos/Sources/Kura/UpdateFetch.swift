import CryptoKit
import Foundation

struct UpdateProblem: Error, Equatable, Sendable {
    let text: String

    static let offline = UpdateProblem(text: "Couldn't reach GitHub to check for updates")
    static let notSecure = UpdateProblem(text: "Couldn't check for updates over a secure connection")
    static let unavailable = UpdateProblem(text: "GitHub couldn't say whether there's an update")
    static let unreadable = UpdateProblem(text: "GitHub's answer about updates made no sense")
    static let cutOff = UpdateProblem(text: "The update stopped downloading partway")
    static let unwritable = UpdateProblem(text: "Couldn't save the update. Your disk may be full")
    static let damaged = UpdateProblem(text: "The update arrived damaged, so it wasn't installed")
    static let notKura = UpdateProblem(text: "The update isn't signed as this Kura, so it wasn't installed")
    static let notInstalled = UpdateProblem(text: "Couldn't install the update")
}

struct UpdateFetch: Sendable {
    let feed: UpdateFeed
    let build: Int
    var answerSeconds: TimeInterval = 60
    var imageSeconds: TimeInterval = 3600
    var silenceSeconds: TimeInterval = 60

    private static let agent = "Kura"
    private static let connectSeconds: TimeInterval = 10

    func newer() async throws -> Release? {
        guard feed.isSafe else { throw UpdateProblem.notSecure }
        switch Releases.read(try await answer(feed.latest)) {
        case .unreadable: throw UpdateProblem.unreadable
        case .nothingForThisMac: return nil
        case .release(let release): return release.build > build ? release : nil
        }
    }

    func image(of release: Release, into folder: URL) async throws -> URL {
        guard feed.isSafe else { throw UpdateProblem.notSecure }
        let session = Self.session(silence: silenceSeconds, whole: imageSeconds)
        defer { session.finishTasksAndInvalidate() }
        let to = folder.appending(path: Releases.file)
        do {
            let asked = Self.request(feed.image(of: release), within: silenceSeconds)
            let (arrived, response) = try await session.download(for: asked, delegate: SecureRedirects())
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                try? FileManager.default.removeItem(at: arrived)
                throw UpdateProblem.unavailable
            }
            try FileManager.default.moveItem(at: arrived, to: to)
        } catch let problem as UpdateProblem {
            throw problem
        } catch let error as URLError {
            throw Self.problem(for: error, whileReading: true)
        } catch {
            throw UpdateProblem.unwritable
        }
        guard Self.size(of: to) == release.size, Self.sha256(of: to) == release.sha256 else {
            try? FileManager.default.removeItem(at: to)
            throw UpdateProblem.damaged
        }
        return to
    }

    static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try? handle.read(upToCount: 1 << 20), !part.isEmpty { hash.update(data: part) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func answer(_ url: URL) async throws -> Data {
        let session = Self.session(silence: Self.connectSeconds, whole: answerSeconds)
        defer { session.finishTasksAndInvalidate() }
        do {
            let asked = Self.request(url, within: answerSeconds)
            let (data, response) = try await session.data(for: asked, delegate: SecureRedirects())
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateProblem.unavailable }
            guard data.count <= Releases.answerMost else { throw UpdateProblem.unreadable }
            return data
        } catch let problem as UpdateProblem {
            throw problem
        } catch let error as URLError {
            throw Self.problem(for: error, whileReading: false)
        } catch {
            throw UpdateProblem.offline
        }
    }

    private static func size(of file: URL) -> Int? {
        (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    private static func session(silence: TimeInterval, whole: TimeInterval) -> URLSession {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = silence
        settings.timeoutIntervalForResource = whole
        settings.httpAdditionalHeaders = ["User-Agent": agent, "Accept": "application/vnd.github+json"]
        settings.waitsForConnectivity = false
        return URLSession(configuration: settings)
    }

    private static func request(_ url: URL, within seconds: TimeInterval) -> URLRequest {
        URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: seconds)
    }

    private static func problem(for error: URLError, whileReading: Bool) -> UpdateProblem {
        switch error.code {
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .appTransportSecurityRequiresSecureConnection:
            .notSecure
        default:
            whileReading ? .cutOff : .offline
        }
    }
}

final class SecureRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard task.originalRequest?.url?.scheme != "https" || request.url?.scheme == "https" else { return nil }
        return request
    }
}
