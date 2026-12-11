import SwiftUI
#if os(macOS)
import AppKit
#endif

#if os(iOS)
/// The library's error and the one button that fixes it. Nothing when all is well. The Mac shows it in its Server card.
struct LibraryErrorSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if let error = library.error {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    ErrorLabel(message: "Can't open library")
                    Text(error).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Try Again") { Task { await library.retry() } }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

/// Kura's version: the last section of the iPhone's Settings. The Mac shows it in its update card.
struct AboutSection: View {
    var body: some View {
        Section("About") {
            LabeledContent("Version", value: AppVersion.text)
        }
    }
}
#endif

/// System, Light or Dark. One setting with one key and the same words on the Mac and the iPhone.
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

    #if os(macOS)
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }

    /// Sets the whole app, Quick Pick and Settings included.
    @MainActor func apply() {
        NSApp.appearance = appearanceName.flatMap(NSAppearance.init(named:))
    }

    @MainActor static func applySaved() {
        (UserDefaults.standard.string(forKey: key).flatMap(Appearance.init(rawValue:)) ?? .system).apply()
    }
    #endif
}

enum AppVersion {
    static var text: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        return (info?["CFBundleVersion"] as? String).map { "\(short) (\($0))" } ?? short
    }
}

extension LibraryModel {
    /// "13 images", "1 image", "No images", or "Starting…".
    var countLabel: String {
        if isStarting { return "Starting…" }
        return switch images.count {
        case 0: "No images"
        case 1: "1 image"
        case let count: "\(count.formatted()) images"
        }
    }
}

/// An 8-pt dot that says how a thing is doing. Always pair it with words.
struct StatusDot: View {
    enum Tone { case green, grey, red }
    let tone: Tone

    var body: some View {
        Circle()
            .fill(tone == .green ? Color.green : tone == .red ? Color.red : Color.gray)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

extension StatusDot.Tone {
    /// Status words are secondary, and red only next to a red dot.
    var text: AnyShapeStyle { self == .red ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary) }
}

extension LibraryModel {
    var controlAddress: String? {
        if case .control(let address) = sync { address } else { nil }
    }
}

struct SettingsIcon: View {
    #if os(macOS)
    static let side: CGFloat = 22
    #else
    static let side: CGFloat = 30
    #endif

    let symbol: String
    let color: Color
    var size: CGFloat = SettingsIcon.side

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(color.gradient)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
    }
}

enum RowIcon {
    #if os(macOS)
    static let side: CGFloat = 28
    #else
    static let side: CGFloat = 30
    #endif
}
