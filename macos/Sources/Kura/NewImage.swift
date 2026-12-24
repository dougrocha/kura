import Foundation
import UniformTypeIdentifiers

enum NewImage: Sendable, Equatable {
    case file(URL)
    case web(URL, fallback: Data?)
    case data(Data, fileName: String?)

    var label: String {
        switch self {
        case .file(let url): url.lastPathComponent
        case .web(let url, _): url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? (url.host() ?? url.absoluteString) : url.lastPathComponent
        case .data(_, let fileName): fileName ?? "pasted image"
        }
    }

    static let storedTypes: [UTType] = [.png, .jpeg, .gif, .webP]

    static let acceptedTypes: [UTType] = [.fileURL, .url, .image]

    static func isStored(_ type: UTType) -> Bool {
        storedTypes.contains { type.conforms(to: $0) }
    }

    @MainActor static func load(_ providers: [NSItemProvider]) async -> [NewImage] {
        var items: [NewImage] = []
        for provider in providers {
            if let item = await load(provider) { items.append(item) }
        }
        return items
    }

    @MainActor static func load(_ provider: NSItemProvider) async -> NewImage? {
        if let url = await url(provider, .fileURL), url.isFileURL {
            return .file(url)
        }
        let image = await imageData(provider)
        if let url = await url(provider, .url), ["http", "https"].contains(url.scheme?.lowercased()) {
            return .web(url, fallback: image)
        }
        return image.map { .data($0, fileName: provider.suggestedName) }
    }

    @MainActor private static func url(_ provider: NSItemProvider, _ type: UTType) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(type.identifier),
            let data = try? await data(provider, type)
        else { return nil }
        return URL(dataRepresentation: data, relativeTo: nil)
    }

    /// AppKit adds TIFF to nearly every image drag.
    @MainActor private static func imageData(_ provider: NSItemProvider) async -> Data? {
        let types = provider.registeredContentTypes.filter { $0.conforms(to: .image) }
        guard let type = types.first(where: isStored) ?? types.first else { return nil }
        return try? await data(provider, type)
    }

    @MainActor private static func data(_ provider: NSItemProvider, _ type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadDataRepresentation(for: type) { data, error in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                }
            }
        }
    }
}

struct AddSummary {
    var added: [String] = []
    var existing: [String] = []
    var failed: [(label: String, reason: String)] = []

    var message: String {
        var parts: [String] = []
        switch added.count {
        case 0: break
        case 1: parts.append("Added \(added[0])")
        default: parts.append("Added \(added.count) images")
        }
        switch existing.count {
        case 0: break
        case 1 where added.isEmpty && failed.isEmpty: parts.append("\(existing[0]) is already in Kura")
        default: parts.append("\(existing.count) already in Kura")
        }
        switch failed.count {
        case 0: break
        case 1: parts.append("Couldn't add \(failed[0].label): \(failed[0].reason)")
        default: parts.append("Couldn't add \(failed.count): \(failed[0].reason)")
        }
        return parts.joined(separator: " · ")
    }
}
