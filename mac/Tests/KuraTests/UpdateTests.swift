import Foundation
import Testing

@testable import Kura

struct UpdateTests {
    private static let build = 213
    private static let bytes = Data("not an app".utf8)

    private func shop(latest: String, image: Data = bytes, promised: Int? = nil, trickle: TimeInterval = 0) throws -> Shop {
        try Shop(latest: Data(latest.utf8), image: image, promised: promised, trickle: trickle)
    }

    private func offer(build: Int, image: Data = bytes, file: String = Releases.file) -> String {
        Shop.latest(tag: "v0.1.\(build)", size: image.count, sha256: Shop.sha256(of: image), file: file)
    }

    @Test func onlyANewerBuildIsAnUpdate() async throws {
        for build in [Self.build + 1, Self.build, Self.build - 1, 1] {
            let shop = try shop(latest: offer(build: build))
            defer { shop.close() }
            let newer = try await UpdateFetch(feed: shop.feed, build: Self.build).newer()
            #expect(newer?.build == (build > Self.build ? build : nil))
            #expect(newer?.tag == (build > Self.build ? "v0.1.\(build)" : nil))
            #expect(shop.asked == 1)
        }
    }

    @Test func aReleaseWithoutAMacAppIsNothingNewer() async throws {
        let shop = try shop(latest: offer(build: Self.build + 1, file: "kura-windows-x86_64.exe"))
        defer { shop.close() }
        #expect(try await UpdateFetch(feed: shop.feed, build: Self.build).newer() == nil)
    }

    @Test func aReleaseThatMakesNoSenseIsRefused() async throws {
        let digest = Shop.sha256(of: Self.bytes)
        let odd = Shop.latest(tag: "v0.1.214/../x", size: Self.bytes.count, sha256: digest)
        let short = Shop.latest(tag: "v0.1", size: Self.bytes.count, sha256: digest)
        let huge = Shop.latest(tag: "v0.1.214", size: Releases.imageMost + 1, sha256: digest)
        let bare = Shop.latest(tag: "v0.1.214", size: Self.bytes.count, sha256: nil)
        for latest in [odd, short, huge, bare, "{}", "<html>"] {
            let shop = try shop(latest: latest)
            defer { shop.close() }
            await #expect(throws: UpdateProblem.unreadable) {
                try await UpdateFetch(feed: shop.feed, build: Self.build).newer()
            }
        }
    }

    @Test func noAnswerAndNoGitHubAreToldApart() async throws {
        let shop = try shop(latest: offer(build: Self.build))
        let elsewhere = UpdateFeed(
            latest: shop.feed.latest.deletingLastPathComponent().appending(path: "elsewhere"),
            downloads: shop.feed.downloads)
        await #expect(throws: UpdateProblem.unavailable) {
            try await UpdateFetch(feed: elsewhere, build: Self.build).newer()
        }
        shop.close()
        await #expect(throws: UpdateProblem.offline) {
            try await UpdateFetch(feed: elsewhere, build: Self.build).newer()
        }
    }

    @Test func onlyGitHubOverHTTPSAndThisMacAreAsked() async throws {
        let elsewhere = UpdateFeed(
            latest: URL(string: "http://kura.example/latest")!, downloads: URL(string: "http://kura.example/download")!)
        await #expect(throws: UpdateProblem.notSecure) { try await UpdateFetch(feed: elsewhere, build: 1).newer() }
        #expect(!elsewhere.isSafe)
        #expect(UpdateFeed.github.isSafe)
        #expect(UpdateFeed.github.latest.scheme == "https" && UpdateFeed.github.downloads.scheme == "https")
        #expect(UpdateFeed.chosen(by: ["KURA_UPDATE_FEED": "http://kura.example/"]) == .github)
        #expect(UpdateFeed.chosen(by: [:]) == .github)
        let mine = UpdateFeed.chosen(by: ["KURA_UPDATE_FEED": "http://127.0.0.1:9/"])
        #expect(mine.latest.absoluteString == "http://127.0.0.1:9/latest" && mine.isSafe)
    }

    @Test func theDownloadIsTheFileTheReleaseNames() {
        let release = Release(tag: "v0.1.214", build: 214, size: 1, sha256: String(repeating: "a", count: 64))
        #expect(
            UpdateFeed.github.image(of: release).absoluteString
                == "https://github.com/dougrocha/kura/releases/download/v0.1.214/kura-macos-arm64.dmg")
    }

    @Test func anUpdateThatArrivesDamagedIsRefused() async throws {
        let shop = try shop(latest: offer(build: Self.build + 1), image: Data("NOT AN APP".utf8))
        defer { shop.close() }
        let fetch = UpdateFetch(feed: shop.feed, build: Self.build)
        let release = try #require(try await fetch.newer())
        let folder = try UpdateInstall.scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: UpdateProblem.damaged) { try await fetch.image(of: release, into: folder) }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["nothing was cleaned up"]
        #expect(left.isEmpty)
    }

    @Test func anUpdateThatStopsPartwayIsRefused() async throws {
        let shop = try shop(latest: offer(build: Self.build + 1), promised: Self.bytes.count + 100)
        defer { shop.close() }
        let fetch = UpdateFetch(feed: shop.feed, build: Self.build)
        let release = try #require(try await fetch.newer())
        let folder = try UpdateInstall.scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: UpdateProblem.cutOff) { try await fetch.image(of: release, into: folder) }
    }

    @Test func aSlowUpdateThatKeepsComingIsKept() async throws {
        let shop = try shop(latest: offer(build: Self.build + 1), trickle: 0.2)
        defer { shop.close() }
        let fetch = UpdateFetch(feed: shop.feed, build: Self.build, answerSeconds: 1)
        let release = try #require(try await fetch.newer())
        let folder = try UpdateInstall.scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let arrived = try await fetch.image(of: release, into: folder)
        #expect(UpdateFetch.sha256(of: arrived) == release.sha256)
    }

    @Test func anUpdateArrivesIsCheckedAndTakesTheOldAppsPlace() async throws {
        let room = try Workroom()
        defer { room.clean() }
        let new = try room.app(version: "214")
        let old = try room.copy(of: new, to: "old/Kura.app")
        let requirement = try #require(AppSignature.requirement(of: old))
        try room.mark(old)
        let image = try room.image(of: new, named: "new.dmg")
        let shop = try shop(latest: offer(build: Self.build + 1, image: image.bytes), image: image.bytes)
        defer { shop.close() }

        let fetch = UpdateFetch(feed: shop.feed, build: Self.build)
        let release = try #require(try await fetch.newer())
        #expect(release.size == image.bytes.count)
        let folder = try UpdateInstall.scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let arrived = try await fetch.image(of: release, into: folder)
        #expect(UpdateFetch.sha256(of: arrived) == release.sha256)
        #expect(shop.asked == 2)

        try UpdateInstall.install(image: arrived, over: old, matching: requirement)
        #expect(!FileManager.default.fileExists(atPath: room.marker(in: old).path))
        #expect(AppSignature.satisfies(old, requirement))
        #expect(room.mounted.isEmpty)
    }

    @Test func anUpdateSignedAsAnotherAppLeavesTheOldOneWorking() throws {
        let room = try Workroom()
        defer { room.clean() }
        let old = try room.app(at: "old/Kura.app", version: "213")
        let requirement = try #require(AppSignature.requirement(of: old))
        try room.mark(old)
        let other = try room.app(at: "other/Kura.app", version: "214")
        let image = try room.image(of: other, named: "other.dmg")

        #expect(!AppSignature.satisfies(other, requirement))
        #expect(throws: UpdateProblem.notKura) {
            try UpdateInstall.install(image: image.path, over: old, matching: requirement)
        }
        #expect(FileManager.default.fileExists(atPath: room.marker(in: old).path))
        #expect(room.mounted.isEmpty)
    }

    @Test @MainActor func onlyABuildMadeForAReleaseAsksGitHub() throws {
        let room = try Workroom()
        defer { room.clean() }
        let own = try #require(Bundle(url: try room.app(version: "20261221")))
        #expect(Updater(bundle: own).fetch == nil)
        let released = try #require(Bundle(url: try room.app(at: "released/Kura.app", version: "213", build: 213)))
        #expect(Updater(bundle: released).fetch?.build == 213)
        #expect(Updater(bundle: released).fetch?.feed == .github)
    }
}
