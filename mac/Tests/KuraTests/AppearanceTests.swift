import AppKit
import SwiftUI
import Testing
@testable import Kura

@MainActor
struct AppearanceTests {
    @Test func eachChoiceMapsToOneAppearance() {
        #expect(Appearance.system.appearanceName == nil)
        #expect(Appearance.light.appearanceName == .aqua)
        #expect(Appearance.dark.appearanceName == .darkAqua)
        #expect(Appearance.system.colorScheme == nil)
        #expect(Appearance.light.colorScheme == .light)
        #expect(Appearance.dark.colorScheme == .dark)
    }

    @Test func theSavedValueIsTheSameOnBothApps() {
        #expect(Appearance.key == "appearance")
        #expect(Appearance.allCases.map(\.rawValue) == ["system", "light", "dark"])
        #expect(Appearance.allCases.map(\.title) == ["System", "Light", "Dark"])
        #expect(Appearance(rawValue: "sepia") == nil)
    }
}
