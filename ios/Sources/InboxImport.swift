import Foundation

@MainActor private enum Importing {
    static var active = false
}

extension LibraryModel {
    func importShared() async {
        guard let inbox = ShareInbox.inbox, !Importing.active else { return }
        Importing.active = true
        defer { Importing.active = false }
        let manager = FileManager.default
        var imported = false
        for folder in (try? manager.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? [] {
            for _ in 0..<150 where client == nil { try? await Task.sleep(for: .milliseconds(200)) }
            guard let client else { return }
            var kept = false
            for file in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                do {
                    _ = try await client.add(.file(file))
                    imported = true
                } catch is KuraError {
                } catch {
                    kept = true
                }
            }
            if !kept { try? manager.removeItem(at: folder) }
        }
        if imported { await load() }
    }
}
