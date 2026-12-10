import AppKit
import ApplicationServices

@MainActor
enum Paster {
    static var canPaste: Bool { AXIsProcessTrusted() }

    /// Shows the system's "Kura would like to control this computer" prompt
    /// (once; after that, macOS only lists Kura in Settings).
    static func askForPermission() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func paste(after delay: Duration = .milliseconds(80)) {
        guard canPaste else { return askForPermission() }
        Task {
            try? await Task.sleep(for: delay)
            let source = CGEventSource(stateID: .combinedSessionState)
            let v = CGKeyCode(9)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: down)
                event?.flags = .maskCommand
                event?.post(tap: .cghidEventTap)
            }
        }
    }
}
