import SwiftUI
#if os(macOS)
import AppKit
#endif

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let key = "appearance"

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    #if os(iOS)
    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
    #endif

    #if os(macOS)
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }

    @MainActor func apply() {
        NSApp.appearance = appearanceName.flatMap(NSAppearance.init(named:))
    }

    @MainActor static func applySaved() {
        (UserDefaults.standard.string(forKey: key).flatMap(Appearance.init(rawValue:)) ?? .system).apply()
    }
    #endif
}

enum GIFPlayback: String, CaseIterable, Identifiable {
    case always, selected, never

    static let key = "playGIFs"

    var id: Self { self }

    var title: String {
        switch self {
        case .always: "Always"
        case .selected: "When Selected"
        case .never: "Never"
        }
    }
}
