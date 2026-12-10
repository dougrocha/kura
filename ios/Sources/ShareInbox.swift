import Foundation

enum ShareInbox {
    static var root: URL? {
        let group = Bundle.main.object(forInfoDictionaryKey: "KuraAppGroup") as? String
        return group.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    }

    static var inbox: URL? { root?.appending(path: "Inbox", directoryHint: .isDirectory) }
    static var staging: URL? { root?.appending(path: "Staging", directoryHint: .isDirectory) }
}
