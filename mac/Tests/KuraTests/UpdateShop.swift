import CryptoKit
import Foundation
import Synchronization

@testable import Kura

final class Shop: Sendable {
    private let descriptor: Int32
    private let count = Mutex<Int>(0)
    let feed: UpdateFeed

    var asked: Int { count.withLock { $0 } }

    init(latest: Data, image: Data, promised: Int? = nil, trickle: TimeInterval = 0) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(listener, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
        var named = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let known = withUnsafeMutablePointer(to: &named) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) }
        }
        guard known == 0 else { throw POSIXError(.EADDRINUSE) }
        let port = UInt16(bigEndian: named.sin_port)
        descriptor = listener
        feed = UpdateFeed(
            latest: URL(string: "http://127.0.0.1:\(port)/latest")!,
            downloads: URL(string: "http://127.0.0.1:\(port)/download")!)
        Thread.detachNewThread {
            while true {
                let guest = accept(listener, nil, nil)
                if guest < 0 { return }
                self.count.withLock { $0 += 1 }
                var buffer = [UInt8](repeating: 0, count: 4096)
                let read = Foundation.read(guest, &buffer, buffer.count)
                let asked = String(decoding: buffer.prefix(max(read, 0)), as: UTF8.self)
                if asked.hasPrefix("GET /latest ") {
                    Shop.answer(guest, "200 OK", latest, latest.count)
                } else if asked.hasPrefix("GET /download/v"), asked.contains("/\(Releases.file) ") {
                    Shop.answer(guest, "200 OK", image, promised ?? image.count, trickle)
                } else {
                    Shop.answer(guest, "404 Not Found", Data(), 0)
                }
                Foundation.close(guest)
            }
        }
    }

    func close() {
        Foundation.close(descriptor)
    }

    static func latest(tag: String, size: Int, sha256: String?, file: String = Releases.file) -> String {
        let digest = sha256.map { "\"sha256:\($0)\"" } ?? "null"
        return """
            {"tag_name":"\(tag)","draft":false,"assets":[{"name":"kura-other.zip","size":5,"digest":null},\
            {"name":"\(file)","size":\(size),"digest":\(digest)}]}
            """
    }

    static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func answer(_ guest: Int32, _ status: String, _ body: Data, _ promised: Int, _ trickle: TimeInterval = 0) {
        let head = "HTTP/1.1 \(status)\r\ncontent-type: application/octet-stream\r\ncontent-length: \(promised)\r\nconnection: close\r\n\r\n"
        var whole = Data(head.utf8)
        whole.append(body)
        let step = trickle > 0 ? max(whole.count / 8, 1) : whole.count
        whole.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let wrote = write(guest, bytes.baseAddress!.advanced(by: sent), min(step, bytes.count - sent))
                if wrote <= 0 { return }
                sent += wrote
                if trickle > 0, sent < bytes.count { Thread.sleep(forTimeInterval: trickle) }
            }
        }
    }
}

struct Workroom {
    let folder: URL
    let volume: String

    init() throws {
        let name = UUID().uuidString.prefix(8)
        folder = FileManager.default.temporaryDirectory.appending(path: "kura-update-test-\(name)")
        volume = "KuraTest-\(name)"
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func clean() {
        try? FileManager.default.removeItem(at: folder)
    }

    func app(at path: String = "want/Kura.app", version: String, build: Int? = nil) throws -> URL {
        let app = folder.appending(path: path)
        let binaries = app.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/bin/echo"), to: binaries.appending(path: "Runner"))
        var info = [
            "CFBundleIdentifier": "com.kura.updatetest", "CFBundleExecutable": "Runner", "CFBundleName": "Kura",
            "CFBundleVersion": version, "CFBundleShortVersionString": "0.1.0",
        ]
        if let build { info[Updater.buildKey] = String(build) }
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: app.appending(path: "Contents/Info.plist"))
        try ran("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return app
    }

    func copy(of app: URL, to path: String) throws -> URL {
        let to = folder.appending(path: path)
        try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ran("/usr/bin/ditto", [app.path, to.path])
        return to
    }

    func marker(in app: URL) -> URL {
        app.appending(path: "Contents/Resources/from-the-older-app")
    }

    func mark(_ app: URL) throws {
        let at = marker(in: app)
        try FileManager.default.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("older".utf8).write(to: at)
    }

    struct Image {
        let path: URL
        let bytes: Data
    }

    func image(of app: URL, named: String) throws -> Image {
        let room = folder.appending(path: "room-\(named)")
        try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        try ran("/usr/bin/ditto", [app.path, room.appending(path: "Kura.app").path])
        try FileManager.default.createSymbolicLink(
            at: room.appending(path: "Applications"), withDestinationURL: URL(filePath: "/Applications"))
        try Data("steps".utf8).write(to: room.appending(path: "Open Anyway.txt"))
        let path = folder.appending(path: named)
        try ran(
            "/usr/bin/hdiutil",
            ["create", "-quiet", "-fs", "HFS+", "-volname", volume, "-srcfolder", room.path, "-format", "UDZO", path.path])
        return Image(path: path, bytes: try Data(contentsOf: path))
    }

    var mounted: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []).filter { $0.hasPrefix(volume) }
    }

    private func ran(_ tool: String, _ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(filePath: tool)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw POSIXError(.EINVAL) }
    }
}
