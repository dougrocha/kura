import Foundation

struct Release: Equatable, Sendable {
    let tag: String
    let build: Int
    let size: Int
    let sha256: String
}

enum Latest: Equatable, Sendable {
    case release(Release)
    case nothingForThisMac
    case unreadable
}

enum Releases {
    static let file = "kura-macos-arm64.dmg"
    static let answerMost = 1 << 20
    static let imageMost = 512 << 20
    private static let digestKind = "sha256:"

    private struct Answer: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int
            let digest: String?
        }

        let tagName: String
        let assets: [Asset]
    }

    static func read(_ text: Data) -> Latest {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let answer = try? decoder.decode(Answer.self, from: text), let build = build(ofTag: answer.tagName) else {
            return .unreadable
        }
        guard let asset = answer.assets.first(where: { $0.name == file }) else { return .nothingForThisMac }
        guard asset.size > 0, asset.size <= imageMost, let sha256 = sha256(ofDigest: asset.digest) else { return .unreadable }
        return .release(Release(tag: answer.tagName, build: build, size: asset.size, sha256: sha256))
    }

    static func build(ofTag tag: String) -> Int? {
        guard tag.hasPrefix("v") else { return nil }
        let numbers = tag.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3, numbers.allSatisfy(isNumber) else { return nil }
        return Int(numbers[2])
    }

    static func sha256(ofDigest digest: String?) -> String? {
        guard let digest, digest.hasPrefix(digestKind) else { return nil }
        let hex = digest.dropFirst(digestKind.count)
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return String(hex)
    }

    private static func isNumber(_ text: Substring) -> Bool {
        !text.isEmpty && text.count <= 9 && text.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

struct UpdateFeed: Equatable, Sendable {
    let latest: URL
    let downloads: URL

    static let key = "KURA_UPDATE_FEED"

    static let github = UpdateFeed(
        latest: URL(string: "https://api.github.com/repos/dougrocha/kura/releases/latest")!,
        downloads: URL(string: "https://github.com/dougrocha/kura/releases/download")!)

    static func chosen(by environment: [String: String] = ProcessInfo.processInfo.environment) -> UpdateFeed {
        guard let said = environment[key], let base = URL(string: said), base.host() == "127.0.0.1" else { return .github }
        return UpdateFeed(latest: base.appending(path: "latest"), downloads: base.appending(path: "download"))
    }

    var isSafe: Bool {
        [latest, downloads].allSatisfy { $0.scheme == "https" || $0.host() == "127.0.0.1" }
    }

    func image(of release: Release) -> URL {
        downloads.appending(path: release.tag).appending(path: Releases.file)
    }
}
