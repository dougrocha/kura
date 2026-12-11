import AppKit
import CryptoKit
import Foundation
import Network
import SwiftUI

@testable import Kura

/// Pictures, devices and a tiny local server for the screenshots. Nothing here
/// touches a real library, server or device.
enum Samples {
    static func hash(_ name: String) -> String {
        SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func picture(_ index: Int, side: Int, frame: Int? = nil) -> CGImage {
        let hue = CGFloat(index) / 9
        let space = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let top = NSColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1).cgColor
        let bottom = NSColor(hue: (hue + 0.1).truncatingRemainder(dividingBy: 1), saturation: 0.85, brightness: 0.55, alpha: 1).cgColor
        let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
        let s = CGFloat(side)
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
        context.setFillColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        if let frame {
            let t = CGFloat(frame) / 12 * 2 * .pi
            let r = s * 0.14
            context.fillEllipse(in: CGRect(x: s / 2 + cos(t) * s * 0.3 - r, y: s / 2 + sin(t) * s * 0.3 - r, width: 2 * r, height: 2 * r))
        } else if index.isMultiple(of: 2) {
            context.fillEllipse(in: CGRect(x: s * 0.25, y: s * 0.25, width: s * 0.5, height: s * 0.5))
        } else {
            context.fill(CGRect(x: s * 0.2, y: s * 0.3, width: s * 0.6, height: s * 0.4))
        }
        return context.makeImage()!
    }

    static func png(_ image: CGImage) -> Data {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    }

    struct Library {
        let images: [KuraImage]
        let files: [String: (type: String, data: Data)]
        let thumbnails: URL
    }

    /// Pictures and two GIFs, with thumbnails in the folder the app reads them from.
    static func library(in folder: URL) throws -> Library {
        let thumbnails = folder.appending(path: "cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
        let still: [(String, [String])] = [
            ("This is fine", ["fire", "mood"]), ("Galaxy brain", ["brain"]), ("Distracted boyfriend", []),
            ("Surprised Pikachu", ["shock"]), ("Stonks", ["money"]), ("Drake yes", ["drake"]), ("Doge", ["dog"]),
            ("Big brain", ["brain"]), ("Success kid", []), ("Mocking spongebob", []), ("Monkey puppet", []),
        ]
        var images: [KuraImage] = []
        var files: [String: (type: String, data: Data)] = [:]
        func add(_ name: String, tags: [String], index: Int, gif: Bool) throws {
            let hash = Self.hash(name)
            let big = picture(index, side: 1000, frame: gif ? 0 : nil)
            try png(big).write(to: thumbnails.appending(path: "\(hash)-1000.png"))
            try png(picture(index, side: 256, frame: gif ? 0 : nil)).write(to: thumbnails.appending(path: "\(hash)-256.png"))
            if gif {
                files[hash] = ("image/gif", try VideoGIF.gif((0..<12).map { picture(index, side: 360, frame: $0) }, delay: 0.08))
            } else {
                files[hash] = ("image/png", png(big))
            }
            images.append(KuraImage(
                hash: hash, name: name, mimeType: gif ? "image/gif" : "image/png", createdAt: "2026-12-0\(1 + index % 9)T10:00:00Z",
                tags: tags, fileUrl: "/images/\(hash)/file", thumbnailUrl: "/images/\(hash)/thumbnail",
                caption: index == 1 ? KuraCaption(text: "This is fine.", source: "ocr", engine: "vision") : nil))
        }
        try add("Cat typing", tags: ["cat", "work"], index: 0, gif: true)
        for (offset, item) in still.enumerated() { try add(item.0, tags: item.1, index: offset + 1, gif: false) }
        try add("Dancing banana", tags: ["fruit"], index: 7, gif: true)
        return Library(images: images, files: files, thumbnails: thumbnails)
    }

    /// A fingerprint's short form, as the server prints it: the first 12 hex digits in groups of four.
    static func short(_ fingerprint: String) -> String {
        stride(from: 0, to: 12, by: 4).map { String(fingerprint.dropFirst($0).prefix(4)) }.joined(separator: " ")
    }

    static func device(_ name: String, address: String?, synced: TimeInterval?, trust: [String],
                       problem: String? = nil, error: String? = nil) -> DeviceRow {
        let fields: [String: Any?] = [
            "name": name, "fingerprint": hash(name), "short": short(hash(name)), "address": address,
            "last_synced": synced.map { Date(timeIntervalSinceNow: -$0).formatted(.iso8601) },
            "last_error": error, "problem": problem, "trust": trust,
        ]
        let json = try! JSONSerialization.data(withJSONObject: fields.compactMapValues { $0 })
        return try! KuraClient.decoder.decode(DeviceRow.self, from: json)
    }

    static let devices = [
        device("Alex's iPhone", address: "100.64.0.12:7890", synced: 40, trust: ["tailnet", "code"]),
        device("Studio Mac", address: "192.168.1.40:7890", synced: 3 * 86400 + 600, trust: ["code"], problem: "offline",
               error: "connection refused"),
        device("Alex's iPad", address: "100.64.0.31:7890", synced: 86400, trust: ["code"], problem: "refused"),
        device("home-server", address: "192.168.1.7:7890", synced: 7200, trust: ["code"], problem: "diverged"),
        device("Old Laptop", address: "192.168.1.52:7890", synced: nil, trust: []),
    ]

    static func thisDevice(tailscale: Bool) -> ThisDevice {
        let state = tailscale
            ? #"{"enabled": true, "login": "alex@example.com", "address": "alexs-macbook-pro.tail1234.ts.net"}"#
            : #"{"enabled": false, "off": "Tailscale isn't running. Open it and sign in."}"#
        let json = #"{"name": "Alex's MacBook Pro", "fingerprint": "\#(hash("me"))", "short": "\#(short(hash("me")))", "port": 7890, "tailscale": \#(state)}"#
        return try! KuraClient.decoder.decode(ThisDevice.self, from: Data(json.utf8))
    }

    static let config = try! KuraClient.decoder.decode(KuraConfig.self, from: Data(
        #"{"path": "~/.config/kura/config.toml", "library": null, "library_folder": "/Users/alex/Pictures/kura", "close_after_copy": true, "relaunch_when_hidden": true}"#.utf8))
}

/// Answers the few requests the views make, on localhost, from memory.
final class FakeKura: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var routes: [String: (type: String, body: Data)] = [:]
    let port: UInt16

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { _ in }
        port = try await withCheckedThrowingContinuation { continuation in
            nonisolated(unsafe) var done = false
            listener.stateUpdateHandler = { state in
                guard !done else { return }
                switch state {
                case .ready: done = true; continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error): done = true; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var control: String { "tcp://127.0.0.1:\(port)" }

    func set(_ path: String, type: String = "application/json", _ body: Data) {
        lock.withLock { routes[path] = (type, body) }
    }

    func set(_ path: String, json: String) { set(path, Data(json.utf8)) }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            let line = data.map { String(decoding: $0, as: UTF8.self) }?.components(separatedBy: "\r\n").first ?? ""
            let parts = line.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1].split(separator: "?").first ?? "") : ""
            let route = self.lock.withLock { self.routes[path] }
            let status = route == nil ? "404 Not Found" : "200 OK"
            let body = route?.body ?? Data(#"{"code": "not_found", "message": "No such route"}"#.utf8)
            let head = "HTTP/1.1 \(status)\r\nContent-Type: \(route?.type ?? "application/json")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
