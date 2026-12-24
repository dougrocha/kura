import AppKit
import SwiftUI

enum PasteForMe {
    static let key = "pick.paste_for_me"
    static let page = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    @MainActor static var ready: Bool { Paster.canPaste && wanted(allowed: true) }

    static func wanted(allowed: Bool, in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? allowed
    }

    static func installed(_ path: String = Bundle.main.bundleURL.path) -> Bool {
        !path.hasPrefix("/Volumes/") && !path.contains("/AppTranslocation/")
    }

    static func overrides(_ system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        (system.majorVersion, system.minorVersion) >= (27, 3)
    }

    static func steps(overrides: Bool) -> [String] {
        overrides
            ? ["Click + and choose Kura", "Click Override System Protections", "Click OK on each warning, then allow it"]
            : ["Turn on Kura in the list"]
    }

    @MainActor static func ask() {
        Paster.askForPermission()
        if overrides() { openPage() }
    }

    static func openPage() {
        NSWorkspace.shared.open(page)
    }
}

struct PasteForMeRows: View {
    private let mayPaste: @MainActor () -> Bool
    @State private var allowed: Bool
    @State private var wanted: Bool

    init(mayPaste: @escaping @MainActor () -> Bool = { Paster.canPaste }) {
        self.mayPaste = mayPaste
        _allowed = State(initialValue: mayPaste())
        _wanted = State(initialValue: PasteForMe.wanted(allowed: mayPaste()))
    }

    private var subtitle: String {
        if !PasteForMe.installed() { return "Move Kura to Applications first" }
        return wanted && !allowed ? "Waiting for macOS" : "Presses \u{2318}V after you pick an image"
    }

    var body: some View {
        BoxLine(title: "Paste for Me", subtitle: subtitle) {
            Toggle("Paste for Me", isOn: $wanted)
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                .disabled(!PasteForMe.installed())
        }
        .onChange(of: wanted) { _, on in
            UserDefaults.standard.set(on, forKey: PasteForMe.key)
            if on, !allowed { PasteForMe.ask() }
        }
        .task {
            while !Task.isCancelled {
                allowed = mayPaste()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        if wanted, !allowed, PasteForMe.installed() {
            PasteSteps(steps: PasteForMe.steps(overrides: PasteForMe.overrides()))
        }
    }
}

struct PasteSteps: View {
    let steps: [String]

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    Text(steps.count == 1 ? step : "\(index + 1). \(step)")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Open System Settings") { PasteForMe.openPage() }.fixedSize()
        }
    }
}
