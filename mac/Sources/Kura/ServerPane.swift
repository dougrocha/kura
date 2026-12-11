import SwiftUI
#if os(macOS)
import AppKit
#endif

#if os(iOS)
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

struct AboutSection: View {
    var body: some View {
        Section("About") {
            LabeledContent("Version", value: AppVersion.text)
        }
    }
}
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

enum AppVersion {
    static var text: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        return (info?["CFBundleVersion"] as? String).map { "\(short) (\($0))" } ?? short
    }
}

extension LibraryModel {
    var countLabel: String {
        if isStarting { return "Starting…" }
        return switch images.count {
        case 0: "No images"
        case 1: "1 image"
        case let count: "\(count.formatted()) images"
        }
    }
}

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
