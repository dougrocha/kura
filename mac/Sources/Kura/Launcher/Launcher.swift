import Observation
import SwiftUI

struct LauncherItem: Identifiable, Equatable {
    let id: String
    var title: String
    var subtitle: AttributedString?
    var image: ThumbnailSource?
    var animated = false
    var gif: LauncherGIF?
}

struct LauncherGIF: Equatable {
    let image: KuraImage
    let client: KuraClient?

    static func == (a: Self, b: Self) -> Bool { a.image == b.image }
}

enum LauncherLayout: Equatable {
    case list
    case grid(columns: Int)
}

enum LauncherOutcome {
    case close(then: (@MainActor () -> Void)? = nil)
    case stay(message: String? = nil)
    case push(any LauncherPage)
}

struct LauncherShortcut: Equatable, Sendable {
    let key: Character
    let modifiers: EventModifiers

    static func command(_ key: Character, shift: Bool = false) -> Self {
        Self(key: key, modifiers: shift ? [.command, .shift] : .command)
    }

    static let primary = Self(key: "\r", modifiers: [])
    static let secondary = Self(key: "\r", modifiers: .command)
    static let actions = command("k")

    var label: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        switch key {
        case "\r": return text + "↩"
        case "\u{7F}", "\u{8}": return text + "⌫"
        default: return text + key.uppercased()
        }
    }
}

struct LauncherAction: Identifiable {
    var id: String { title }
    let title: String
    let systemImage: String
    var shortcut: LauncherShortcut?
    var isDestructive = false
    let perform: @MainActor () async throws -> LauncherOutcome
}

@MainActor
protocol LauncherPage: AnyObject {
    var title: String { get }
    var placeholder: String { get }
    var query: String { get set }
    var layout: LauncherLayout { get }
    var items: [LauncherItem] { get }
    var emptyTitle: String { get }
    func actions(for item: LauncherItem) -> [LauncherAction]
    func reset()
}

enum LauncherCommand: Equatable {
    case move(GridMove)
    case primary
    case secondary
    case toggleActions
    case escape
    case shortcut(LauncherShortcut)
    case none

    static func from(key: KeyEquivalent, modifiers: EventModifiers, layout: LauncherLayout) -> Self {
        let modifiers = modifiers.intersection([.command, .shift, .option, .control])
        switch key {
        case .upArrow: return .move(.up)
        case .downArrow: return .move(.down)
        case .leftArrow: return layout == .list ? .none : .move(.left)
        case .rightArrow: return layout == .list ? .none : .move(.right)
        case .escape: return .escape
        case .return: return modifiers.contains(.command) ? .secondary : .primary
        default: break
        }
        guard modifiers.contains(.command) || modifiers.contains(.control) else { return .none }
        let character = Character(key.character.lowercased())
        if character == "k" && modifiers == .command { return .toggleActions }
        return .shortcut(LauncherShortcut(key: character, modifiers: modifiers))
    }
}

@MainActor
@Observable
final class Launcher {
    private(set) var stack: [any LauncherPage]
    private(set) var highlighted = 0
    private(set) var actionsOpen = false
    private(set) var actionHighlighted = 0
    private(set) var message: String?
    private(set) var isRunning = false
    private(set) var focusRequests = 0

    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored private var closedAt: Date?
    static let memory: TimeInterval = 30

    init(root: any LauncherPage) {
        stack = [root]
    }

    var page: any LauncherPage { stack[stack.count - 1] }

    var query: String {
        get { page.query }
        set {
            page.query = newValue
            highlighted = 0
            message = nil
        }
    }

    var current: LauncherItem? {
        let items = page.items
        return items.isEmpty ? nil : items[min(highlighted, items.count - 1)]
    }

    var actions: [LauncherAction] {
        current.map(page.actions(for:)) ?? []
    }

    func opened(at now: Date = .now) {
        if let closedAt, now.timeIntervalSince(closedAt) < Self.memory {
        } else {
            stack.removeSubrange(1...)
            page.reset()
            highlighted = 0
        }
        actionsOpen = false
        message = nil
    }

    func focusSearch() {
        focusRequests += 1
    }

    func closed(at now: Date = .now) {
        closedAt = now
        actionsOpen = false
    }

    @discardableResult
    func handle(_ command: LauncherCommand) -> Bool {
        if command != .none { message = nil }
        switch command {
        case .none:
            return false
        case .move(let move):
            if actionsOpen {
                if move == .up || move == .down {
                    let step = move == .up ? -1 : 1
                    actionHighlighted = min(max(actionHighlighted + step, 0), max(actions.count - 1, 0))
                }
            } else {
                let columns = if case .grid(let columns) = page.layout { columns } else { 1 }
                highlighted = GridMove.apply(move, from: highlighted, count: page.items.count, columns: columns)
            }
        case .primary:
            run(actionsOpen ? actionHighlighted : 0)
        case .secondary:
            run(1)
        case .toggleActions:
            actionsOpen = current != nil && !actionsOpen
            actionHighlighted = 0
        case .escape:
            if actionsOpen {
                actionsOpen = false
            } else if !page.query.isEmpty {
                query = ""
            } else if stack.count > 1 {
                stack.removeLast()
                highlighted = 0
            } else {
                close()
            }
        case .shortcut(let shortcut):
            guard let index = actions.firstIndex(where: { $0.shortcut == shortcut }) else { return false }
            run(index)
        }
        return true
    }

    func highlight(_ index: Int) {
        highlighted = min(max(index, 0), max(page.items.count - 1, 0))
        actionsOpen = false
    }

    func run(_ index: Int) {
        let actions = actions
        guard actions.indices.contains(index), !isRunning else { return }
        let action = actions[index]
        actionsOpen = false
        isRunning = true
        Task {
            defer { isRunning = false }
            do {
                switch try await action.perform() {
                case .close(let then):
                    close()
                    then?()
                case .stay(let message):
                    self.message = message
                case .push(let next):
                    next.reset()
                    stack.append(next)
                    highlighted = 0
                }
            } catch {
                message = "\(action.title) failed: \(error.localizedDescription)"
            }
        }
    }
}

enum GridMove {
    case left, right, up, down

    static func apply(_ move: GridMove, from index: Int, count: Int, columns: Int) -> Int {
        guard count > 0 else { return 0 }
        let index = min(max(index, 0), count - 1)
        switch move {
        case .left: return max(index - 1, 0)
        case .right: return min(index + 1, count - 1)
        case .up: return index - columns >= 0 ? index - columns : index
        case .down:
            if index + columns < count { return index + columns }
            return (index / columns) < ((count - 1) / columns) ? count - 1 : index
        }
    }
}
