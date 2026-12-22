import AppKit
import Testing

@testable import Kura

@MainActor
struct PasteForMeTests {
    private let image = KuraImage(
        hash: "a", name: "sleepy cat", mimeType: "image/png", createdAt: "", tags: [], fileUrl: "/a", thumbnailUrl: "")

    private func titles(pasting: Bool) -> [String] {
        ImagesPage(library: LibraryModel(snapshots: nil)).actions(on: image, pasting: pasting).map(\.title)
    }

    @Test func returnCopiesUntilKuraMayPaste() {
        #expect(titles(pasting: false) == ["Copy", "Show in Kura"])
        #expect(titles(pasting: true) == ["Paste", "Copy", "Show in Kura"])
    }

    @Test func pastingIsOffUntilChosenButStaysOnWhereItWasAllowed() {
        let name = "kura-paste-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(!PasteForMe.wanted(allowed: false, in: defaults))
        #expect(PasteForMe.wanted(allowed: true, in: defaults))
        defaults.set(false, forKey: PasteForMe.key)
        #expect(!PasteForMe.wanted(allowed: true, in: defaults))
    }

    @Test func theStepsMatchTheSystem() {
        func overrides(_ major: Int, _ minor: Int) -> Bool {
            PasteForMe.overrides(OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0))
        }
        #expect([overrides(26, 4), overrides(27, 2), overrides(27, 3), overrides(28, 0)] == [false, false, true, true])
        #expect(PasteForMe.steps(overrides: false) == ["Turn on Kura in the list"])
        #expect(PasteForMe.steps(overrides: true).count == 3)
    }

    @Test func aCopyOutsideApplicationsIsToldApart() {
        #expect(PasteForMe.installed("/Applications/Kura.app"))
        #expect(!PasteForMe.installed("/Volumes/Kura/Kura.app"))
        #expect(!PasteForMe.installed("/private/var/folders/x9/AppTranslocation/0D4C/d/Kura.app"))
    }

    @Test func theCopiedNoticeNeverTakesFocusOrClicks() {
        let panel = CopiedPanel.make("Copied sleepy cat")
        #expect(!panel.canBecomeKey)
        #expect(panel.ignoresMouseEvents)
        #expect(panel.frame.width > 100 && panel.frame.width < 480)
    }
}
