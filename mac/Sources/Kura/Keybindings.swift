import AppKit
import Carbon.HIToolbox
import SwiftUI

struct KeyCombo: Codable, Equatable, Hashable, Sendable {
    var keyCode: UInt16
    var key: String
    var modifiers: UInt

    init(keyCode: Int, key: String, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = UInt16(keyCode)
        self.key = key
        self.modifiers = modifiers.intersection(Self.relevant).rawValue
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.relevant)
        let code = Int(event.keyCode)
        let key = Self.specialKeys[code]?.name
            ?? event.charactersIgnoringModifiers?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else { return nil }
        self.init(keyCode: code, key: key, modifiers: flags)
    }

    static let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var carbonModifiers: UInt32 {
        var result = 0
        if flags.contains(.command) { result |= cmdKey }
        if flags.contains(.option) { result |= optionKey }
        if flags.contains(.control) { result |= controlKey }
        if flags.contains(.shift) { result |= shiftKey }
        return UInt32(result)
    }

    var glyphs: [String] {
        Self.modifierGlyphs(flags) + [Self.specialKeys[Int(keyCode)]?.symbol ?? key.uppercased()]
    }

    static func modifierGlyphs(_ flags: NSEvent.ModifierFlags) -> [String] {
        var result: [String] = []
        if flags.contains(.control) { result.append("⌃") }
        if flags.contains(.option) { result.append("⌥") }
        if flags.contains(.shift) { result.append("⇧") }
        if flags.contains(.command) { result.append("⌘") }
        return result
    }

    var label: String { glyphs.joined() }

    /// Shortcuts macOS owns in every app.
    var isReserved: Bool {
        flags == .command && ["q", "w", "c", "v", ","].contains(key)
    }

    var shortcut: KeyboardShortcut? {
        let equivalent: KeyEquivalent
        switch Int(keyCode) {
        case kVK_Delete: equivalent = .delete
        case kVK_ForwardDelete: equivalent = .deleteForward
        case kVK_Return: equivalent = .return
        case kVK_Escape: equivalent = .escape
        case kVK_Space: equivalent = .space
        case kVK_Tab: equivalent = .tab
        case kVK_UpArrow: equivalent = .upArrow
        case kVK_DownArrow: equivalent = .downArrow
        case kVK_LeftArrow: equivalent = .leftArrow
        case kVK_RightArrow: equivalent = .rightArrow
        default:
            guard key.count == 1, let character = key.first else { return nil }
            equivalent = KeyEquivalent(character)
        }
        var modifiers: SwiftUI.EventModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return KeyboardShortcut(equivalent, modifiers: modifiers)
    }

    private static let specialKeys: [Int: (name: String, symbol: String)] = [
        kVK_Delete: ("delete", "⌫"), kVK_ForwardDelete: ("forwarddelete", "⌦"), kVK_Return: ("return", "↩"),
        kVK_Escape: ("escape", "⎋"), kVK_Space: ("space", "Space"), kVK_Tab: ("tab", "⇥"),
        kVK_UpArrow: ("up", "↑"), kVK_DownArrow: ("down", "↓"), kVK_LeftArrow: ("left", "←"),
        kVK_RightArrow: ("right", "→"),
        kVK_F1: ("f1", "F1"), kVK_F2: ("f2", "F2"), kVK_F3: ("f3", "F3"), kVK_F4: ("f4", "F4"),
        kVK_F5: ("f5", "F5"), kVK_F6: ("f6", "F6"), kVK_F7: ("f7", "F7"), kVK_F8: ("f8", "F8"),
        kVK_F9: ("f9", "F9"), kVK_F10: ("f10", "F10"), kVK_F11: ("f11", "F11"), kVK_F12: ("f12", "F12"),
    ]
}

enum KeyCommand: String, CaseIterable, Identifiable, Sendable {
    case quickPick, addImages, find, reload, rename, delete

    var id: Self { self }

    var title: String {
        switch self {
        case .quickPick: "Quick Pick"
        case .addImages: "Add Images"
        case .find: "Find"
        case .reload: "Reload"
        case .rename: "Rename Image"
        case .delete: "Delete Image"
        }
    }

    var symbol: String {
        switch self {
        case .quickPick: "magnifyingglass"
        case .addImages: "plus.rectangle.on.rectangle"
        case .find: "text.magnifyingglass"
        case .reload: "arrow.clockwise"
        case .rename: "pencil"
        case .delete: "trash"
        }
    }

    var isGlobal: Bool { self == .quickPick }

    var defaultCombo: KeyCombo {
        switch self {
        case .quickPick: KeyCombo(keyCode: kVK_ANSI_K, key: "k", modifiers: [.control, .option])
        case .addImages: KeyCombo(keyCode: kVK_ANSI_O, key: "o", modifiers: .command)
        case .find: KeyCombo(keyCode: kVK_ANSI_F, key: "f", modifiers: .command)
        case .reload: KeyCombo(keyCode: kVK_ANSI_R, key: "r", modifiers: .command)
        case .rename: KeyCombo(keyCode: kVK_ANSI_E, key: "e", modifiers: .command)
        case .delete: KeyCombo(keyCode: kVK_Delete, key: "delete", modifiers: .command)
        }
    }
}

@MainActor
@Observable
final class Keybindings {
    private var overrides: [KeyCommand: KeyCombo?]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var onChange: (KeyCommand) -> Void = { _ in }

    var quickPickEnabled: Bool {
        didSet {
            defaults.set(quickPickEnabled, forKey: Self.quickPickKey)
            onChange(.quickPick)
        }
    }

    private static let key = "keybindings"
    private static let quickPickKey = "quickPickEnabled"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        quickPickEnabled = defaults.bool(forKey: Self.quickPickKey)
        let stored = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: KeyCombo?].self, from: $0) } ?? [:]
        overrides = Dictionary(uniqueKeysWithValues: stored.compactMap { name, combo in
            KeyCommand(rawValue: name).map { ($0, combo) }
        })
    }

    func combo(for command: KeyCommand) -> KeyCombo? {
        if let override = overrides[command] { return override }
        return command.defaultCombo
    }

    func shortcut(for command: KeyCommand) -> KeyboardShortcut? {
        combo(for: command)?.shortcut
    }

    func label(for command: KeyCommand) -> String? {
        combo(for: command)?.label
    }

    func isDefault(_ command: KeyCommand) -> Bool {
        overrides[command] == nil
    }

    func conflict(for combo: KeyCombo, excluding command: KeyCommand) -> KeyCommand? {
        KeyCommand.allCases.first { $0 != command && self.combo(for: $0) == combo }
    }

    func set(_ command: KeyCommand, to combo: KeyCombo?) {
        overrides[command] = combo == command.defaultCombo ? nil : .some(combo)
        save()
        onChange(command)
    }

    func reset(_ command: KeyCommand) {
        overrides[command] = nil
        save()
        onChange(command)
    }

    func resetAll() {
        overrides = [:]
        save()
        KeyCommand.allCases.forEach(onChange)
    }

    private func save() {
        let stored = Dictionary(uniqueKeysWithValues: overrides.map { ($0.key.rawValue, $0.value) })
        defaults.set(try? JSONEncoder().encode(stored), forKey: Self.key)
    }
}
