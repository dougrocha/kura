import AppKit
import Carbon.HIToolbox
import Foundation
import Testing

@testable import Kura

@MainActor
struct KeybindingsTests {
    private let defaults = UserDefaults(suiteName: "KeybindingsTests-\(UUID())")!
    private let shiftCmdK = KeyCombo(keyCode: kVK_ANSI_K, key: "k", modifiers: [.command, .shift])

    @Test func macOSKeepsItsOwnShortcuts() {
        let q = KeyCombo(keyCode: kVK_ANSI_Q, key: "q", modifiers: .command)
        #expect(q.isReserved)
        #expect(!shiftCmdK.isReserved)
        #expect(!KeyCommand.addImages.defaultCombo.isReserved)
    }

    @Test func aChangedShortcutSurvivesARelaunch() {
        Keybindings(defaults: defaults).set(.find, to: shiftCmdK)
        #expect(Keybindings(defaults: defaults).combo(for: .find) == shiftCmdK)
    }

    @Test func aClearedShortcutStaysClearedAfterARelaunch() {
        Keybindings(defaults: defaults).set(.reload, to: nil)
        let keys = Keybindings(defaults: defaults)
        #expect(keys.combo(for: .reload) == nil)
        #expect(!keys.isDefault(.reload))
    }

    @Test func settingTheDefaultAgainCountsAsDefault() {
        let keys = Keybindings(defaults: defaults)
        keys.set(.find, to: shiftCmdK)
        keys.set(.find, to: KeyCommand.find.defaultCombo)
        #expect(keys.isDefault(.find))
    }

    @Test func aComboAnotherCommandUsesIsAConflict() {
        let keys = Keybindings(defaults: defaults)
        #expect(keys.conflict(for: KeyCommand.find.defaultCombo, excluding: .reload) == .find)
        #expect(keys.conflict(for: KeyCommand.find.defaultCombo, excluding: .find) == nil)
    }

    @Test func changingQuickPickReregistersOnlyForQuickPick() {
        let keys = Keybindings(defaults: defaults)
        var changed: [KeyCommand] = []
        keys.onChange = { changed.append($0) }
        keys.set(.quickPick, to: shiftCmdK)
        keys.reset(.quickPick)
        #expect(changed == [.quickPick, .quickPick])
    }

    @Test func quickPickIsOffUntilTurnedOnAndStaysOnAfterARelaunch() {
        let keys = Keybindings(defaults: defaults)
        #expect(!keys.quickPickEnabled)
        var changed: [KeyCommand] = []
        keys.onChange = { changed.append($0) }
        keys.quickPickEnabled = true
        #expect(changed == [.quickPick])
        #expect(Keybindings(defaults: defaults).quickPickEnabled)
    }

    @Test func glyphsSplitModifiersFromTheKey() {
        #expect(KeyCommand.quickPick.defaultCombo.glyphs == ["⌃", "⌥", "K"])
        #expect(shiftCmdK.glyphs == ["⇧", "⌘", "K"])
    }

    @Test func labelsUseMacModifierOrder() {
        #expect(KeyCommand.quickPick.defaultCombo.label == "⌃⌥K")
        #expect(KeyCommand.delete.defaultCombo.label == "⌘⌫")
        #expect(shiftCmdK.label == "⇧⌘K")
    }

    @Test func carbonModifiersMatchTheFlags() {
        #expect(KeyCommand.quickPick.defaultCombo.carbonModifiers == UInt32(controlKey | optionKey))
    }

    /// The app's commands and Quick Pick's keys, written as the glyphs each shows: no two alike.
    @Test func noTwoDefaultShortcutsCollide() {
        let labels = KeyCommand.allCases.map(\.defaultCombo.label) + ImagesPage.shortcuts.map(\.label)
        let repeated = Dictionary(grouping: labels, by: { $0 }).filter { $0.value.count > 1 }.keys
        #expect(repeated.isEmpty, "Used twice: \(repeated.sorted())")
        #expect(ImagesPage.showShortcut.label != KeyCommand.addImages.defaultCombo.label)
    }
}
