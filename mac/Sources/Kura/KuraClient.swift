import Foundation
import ImageIO
import UniformTypeIdentifiers

struct KuraImage: Codable, Identifiable, Hashable, Sendable {
    let hash: String
    let name: String
    let mimeType: String?
    let createdAt: String
    let tags: [String]
    let fileUrl: String
    let thumbnailUrl: String
    var caption: KuraCaption? = nil

    var id: String { hash }

    func subtitle(_ snippet: Snippet?) -> AttributedString? {
        if let snippet { return snippet.attributed }
        return tags.isEmpty ? nil : AttributedString(tags.joined(separator: ", "))
    }
}

struct KuraCaption: Codable, Hashable, Sendable {
    let text: String
    let source: String
    let engine: String?

    var isManual: Bool { source == CaptionSource.manual.rawValue }
}

enum CaptionSource: String, Sendable {
    case ocr, manual
}

struct SearchResponse: Decodable, Equatable, Sendable {
    let seq: UInt64
    let hits: [SearchHit]
    let images: Int

    var snippets: [String: Snippet] {
        Dictionary(hits.compactMap { hit in hit.snippet.map { (hit.hash, $0) } }) { first, _ in first }
    }
}

struct SearchHit: Decodable, Equatable, Sendable {
    let hash: String
    let snippet: Snippet?
}

struct Snippet: Decodable, Equatable, Sendable {
    struct Segment: Decodable, Equatable, Sendable {
        let text: String
        let matched: Bool
    }

    let leadingCut: Bool
    let segments: [Segment]
    let trailingCut: Bool

    var attributed: AttributedString {
        var result = AttributedString(leadingCut ? "…" : "")
        for segment in segments {
            var part = AttributedString(segment.text)
            if segment.matched { part.inlinePresentationIntent = .stronglyEmphasized }
            result += part
        }
        if trailingCut { result += AttributedString("…") }
        return result
    }
}

enum EditFailure: Equatable, Sendable {
    case nameTaken
    case invalid(String)
    case gone
    case unavailable(String)

    init(_ error: Error) {
        if let error = error as? KuraError {
            switch error.code {
            case "name_taken": self = .nameTaken
            case "invalid_input", "invalid_request": self = .invalid(error.message)
            case "not_found": self = .gone
            default: self = .unavailable(error.message)
            }
        } else {
            self = .unavailable(error.localizedDescription)
        }
    }

    func message(for name: String? = nil) -> String {
        switch self {
        case .nameTaken: name.map { "Another image is already named “\($0)”." } ?? "That name is already taken."
        case .invalid(let message), .unavailable(let message): message
        case .gone: "This image was deleted."
        }
    }
}

struct KuraConfig: Decodable, Equatable, Sendable {
    let path: String
    let library: String?
    let libraryFolder: String
    let thumbnailFolder: String
    var closeAfterCopy: Bool
    var relaunchWhenHidden: Bool
}

struct KuraError: Decodable, LocalizedError, Sendable {
    let code: String
    let message: String

    var errorDescription: String? { message }
    var isUnreachable: Bool { code == "unreachable" }
}

struct KuraClient: Sendable {
    let baseURL: URL

    func images() async throws -> [KuraImage] {
        try await get("/images")
    }

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var url = baseURL.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        return url
    }

    func thumbnailURL(_ image: KuraImage, size: String) -> URL {
        url(image.thumbnailUrl, query: [URLQueryItem(name: "size", value: size)])
    }

    func config() async throws -> KuraConfig {
        try await get("/config")
    }

    func setConfig(_ key: String, to value: String?) async throws -> KuraConfig {
        var request = URLRequest(url: url("/config"))
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["key": key, "value": value as Any? ?? NSNull()] as [String: Any])
        return try Self.decoder.decode(KuraConfig.self, from: try await send(request))
    }

    func search(_ query: String) async throws -> SearchResponse {
        try Self.decoder.decode(SearchResponse.self, from: try await send(URLRequest(url: searchURL(query))))
    }

    func searchURL(_ query: String) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = Self.basePath(of: baseURL) + "/search"
        components.percentEncodedQuery = "q=" + Self.encode(query)
        return components.url!
    }

    func rename(_ hash: String, to name: String) async throws -> KuraImage {
        try await edit("PATCH", ["images", hash], ["name": name])
    }

    func addTag(_ hash: String, _ tag: String) async throws -> KuraImage {
        try await edit("POST", ["images", hash, "tags"], ["tag": tag])
    }

    func removeTag(_ hash: String, _ tag: String) async throws -> KuraImage {
        try await edit("DELETE", ["images", hash, "tags", tag])
    }

    func delete(_ hash: String) async throws {
        _ = try await send(request("DELETE", ["images", hash]))
    }

    func setCaption(_ hash: String, source: CaptionSource, text: String, engine: String? = nil) async throws -> KuraImage {
        var body = ["text": text]
        if let engine { body["engine"] = engine }
        return try await edit("PUT", ["images", hash, "captions", source.rawValue], body)
    }

    func clearCaption(_ hash: String, source: CaptionSource) async throws -> KuraImage {
        try await edit("DELETE", ["images", hash, "captions", source.rawValue])
    }

    private func edit(_ method: String, _ components: [String], _ body: [String: String]? = nil) async throws -> KuraImage {
        var request = request(method, components)
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try Self.decoder.decode(KuraImage.self, from: try await send(request))
    }

    private func request(_ method: String, _ components: [String]) -> URLRequest {
        var request = URLRequest(url: editURL(components))
        request.httpMethod = method
        return request
    }

    /// `URL.appending(path:)` would treat a `/` in a tag as a separator.
    func editURL(_ components: [String]) -> URL {
        var url = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        url.percentEncodedPath = Self.basePath(of: baseURL) + components.map { "/" + Self.encode($0) }.joined()
        return url.url!
    }

    private static func basePath(of url: URL) -> String {
        var path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: unreserved) ?? raw
    }

    func file(_ image: KuraImage) async throws -> Data {
        try await data(image.fileUrl)
    }

    struct Added: Sendable {
        let image: KuraImage
        let created: Bool
    }

    func add(_ item: NewImage) async throws -> Added {
        switch item {
        case .file(let file):
            let type = UTType(filenameExtension: file.pathExtension)
            if let type, NewImage.isStored(type) {
                var request = uploadRequest(fileName: file.lastPathComponent)
                request.httpMethod = "POST"
                return try decodeAdded(try await URLSession.shared.upload(for: request, fromFile: file))
            }
            if VideoGIF.isVideo(file) {
                let gif = try await VideoGIF.make(from: file)
                let name = file.deletingPathExtension().lastPathComponent + ".gif"
                return try await upload(gif, fileName: name)
            }
            let data = try Data(contentsOf: file)
            return try await upload(data, fileName: file.lastPathComponent)
        case .web(let web, let fallback):
            do {
                var request = URLRequest(url: url("/imports"))
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: ["url": web.absoluteString])
                return try decodeAdded(try await URLSession.shared.data(for: request))
            } catch {
                guard let fallback else { throw error }
                return try await upload(fallback, fileName: web.lastPathComponent)
            }
        case .data(let data, let fileName):
            return try await upload(data, fileName: fileName)
        }
    }

    private func upload(_ data: Data, fileName: String?) async throws -> Added {
        var body = data
        var fileName = fileName
        if !Self.isStored(data) {
            guard let png = Self.png(from: data) else {
                throw KuraError(code: "unsupported_format", message: "Kura stores PNG, JPEG, GIF and WebP images")
            }
            body = png
            fileName = fileName.map { (($0 as NSString).deletingPathExtension as String) + ".png" }
        }
        var request = uploadRequest(fileName: fileName)
        request.httpMethod = "POST"
        return try decodeAdded(try await URLSession.shared.upload(for: request, from: body))
    }

    private static func png(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }

    private static func isStored(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(12))
        func starts(_ magic: [UInt8]) -> Bool { head.starts(with: magic) }
        return starts([0x89, 0x50, 0x4E, 0x47]) || starts([0xFF, 0xD8, 0xFF]) || starts(Array("GIF8".utf8))
            || (starts(Array("RIFF".utf8)) && head.count == 12 && Array(head[8..<12]) == Array("WEBP".utf8))
    }

    private func uploadRequest(fileName: String?) -> URLRequest {
        let query = fileName.map { [URLQueryItem(name: "file_name", value: $0)] } ?? []
        return URLRequest(url: url("/images", query: query))
    }

    private func decodeAdded(_ result: (Data, URLResponse)) throws -> Added {
        let (data, response) = result
        try Self.check(data, response)
        let status = (response as? HTTPURLResponse)?.statusCode
        return Added(image: try Self.decoder.decode(KuraImage.self, from: data), created: status == 201)
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let data = try await data(path)
        return try Self.decoder.decode(T.self, from: data)
    }

    private func data(_ path: String) async throws -> Data {
        try await send(URLRequest(url: url(path)))
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.check(data, response)
        return data
    }

    static func check(_ data: Data, _ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse { try check(data, status: http.statusCode) }
    }

    static func check(_ data: Data, status: Int) throws {
        if !(200..<300).contains(status) {
            throw (try? decoder.decode(KuraError.self, from: data))
                ?? KuraError(code: "http_\(status)", message: "Server answered \(status)")
        }
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            for fractions in [true, false] {
                let style = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: fractions)
                if let date = try? style.parse(text) { return date }
            }
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "'\(text)' is not an RFC 3339 date"))
        }
        return decoder
    }
}
