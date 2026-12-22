import Foundation
import Security

enum AppSignature {
    static func requirement(of app: URL) -> SecRequirement? {
        guard let code = staticCode(of: app) else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    static func satisfies(_ app: URL, _ requirement: SecRequirement) -> Bool {
        guard let code = staticCode(of: app) else { return false }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures | kSecCSCheckNestedCode))
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    private static func staticCode(of app: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess else { return nil }
        return code
    }
}

enum UpdateInstall {
    static func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "kura-update-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw UpdateProblem.unwritable
        }
        return folder
    }

    static func install(image: URL, over app: URL) throws {
        guard let requirement = AppSignature.requirement(of: app) else { throw UpdateProblem.notKura }
        try install(image: image, over: app, matching: requirement)
    }

    static func install(image: URL, over app: URL, matching requirement: SecRequirement) throws {
        let volume = try attach(image)
        defer { detach(volume) }
        guard let source = onlyApp(in: volume) else { throw UpdateProblem.damaged }
        let staged = app.deletingLastPathComponent().appending(path: ".\(app.lastPathComponent).new-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staged) }
        guard ran("/usr/bin/ditto", [source.path, staged.path]) else { throw UpdateProblem.notInstalled }
        guard AppSignature.satisfies(staged, requirement) else { throw UpdateProblem.notKura }
        do {
            _ = try FileManager.default.replaceItemAt(app, withItemAt: staged, backupItemName: nil, options: [])
        } catch {
            throw UpdateProblem.notInstalled
        }
    }

    private static func attach(_ image: URL) throws -> URL {
        guard
            let said = output(
                "/usr/bin/hdiutil", ["attach", "-plist", "-nobrowse", "-readonly", "-noautoopen", image.path]),
            let answer = try? PropertyListSerialization.propertyList(from: said, format: nil) as? [String: Any],
            let parts = answer["system-entities"] as? [[String: Any]],
            let mount = parts.compactMap({ $0["mount-point"] as? String }).first
        else { throw UpdateProblem.damaged }
        return URL(filePath: mount)
    }

    private static func detach(_ volume: URL) {
        if !ran("/usr/bin/hdiutil", ["detach", "-quiet", volume.path]) {
            _ = ran("/usr/bin/hdiutil", ["detach", "-quiet", "-force", volume.path])
        }
    }

    private static func onlyApp(in volume: URL) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: volume.path)) ?? []
        let apps = names.filter { $0.hasSuffix(".app") }
        guard apps.count == 1 else { return nil }
        return volume.appending(path: apps[0])
    }

    private static func output(_ tool: String, _ arguments: [String]) -> Data? {
        let task = Process()
        task.executableURL = URL(filePath: tool)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let said = try? pipe.fileHandleForReading.readToEnd()
        task.waitUntilExit()
        return task.terminationStatus == 0 ? (said ?? Data()) : nil
    }

    private static func ran(_ tool: String, _ arguments: [String]) -> Bool {
        output(tool, arguments) != nil
    }
}
