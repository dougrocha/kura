import AppKit
import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @State private var tab = Tab.general

    private enum Tab: Hashable {
        case general, devices, keyboard

        /// Each tab's content height, so the window never shows an empty area below it.
        var height: CGFloat {
            switch self {
            case .general: 500
            case .devices: 600
            case .keyboard: 440
            }
        }
    }

    var body: some View {
        TabView(selection: $tab) {
            SwiftUI.Tab("General", systemImage: "gearshape", value: Tab.general) {
                GeneralPane(config: library.config)
            }
            SwiftUI.Tab("Devices", systemImage: "laptopcomputer.and.iphone", value: Tab.devices) {
                DevicesDetail()
            }
            SwiftUI.Tab("Keyboard", systemImage: "keyboard", value: Tab.keyboard) {
                KeyboardPane()
            }
        }
        .frame(width: 560, height: tab.height)
        .task { await library.refreshConfig() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await library.refreshConfig() }
        }
    }
}

struct GeneralPane: View {
    @Environment(LibraryModel.self) private var library
    let config: KuraConfig?

    var body: some View {
        Form {
            Section { SummaryCard() }

            if let config {
                UpdatesSection(config: config)

                Section {
                    LabeledContent {
                        HStack {
                            Button("Show in Finder") {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: config.libraryFolder)
                            }
                            Button("Change…", action: choose)
                            if config.library != nil {
                                Button("Use Default") { Task { await library.setConfig("library", to: nil) } }
                            }
                        }
                    } label: {
                        Text("Folder")
                        Text(tildePath(config.libraryFolder))
                            .truncationMode(.middle)
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("Library")
                } footer: {
                    Text("Existing images stay where they are.")
                }

                Section("Copying") {
                    Toggle(isOn: library.setting("pick.close_after_copy", config.closeAfterCopy)) {
                        Text("Hide after copying")
                        Text("Return or double-click copies, then hides Kura")
                    }
                }
            }

            ConfigErrorSection()
        }
        .formStyle(.grouped)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        panel.message = "Choose a folder for your Kura library."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await library.setConfig("library", to: tildePath(url.path(percentEncoded: false))) }
    }
}

private struct UpdatesSection: View {
    @Environment(LibraryModel.self) private var library
    @Environment(Updater.self) private var updater
    let config: KuraConfig

    var body: some View {
        Section("Updates") {
            LabeledContent {
                Button("Check Now") { updater.checkForUpdates() }
            } label: {
                Text("Kura \(Self.info("CFBundleShortVersionString") ?? "dev")")
                Text(status)
            }

            Toggle(isOn: library.setting("mac.relaunch_when_hidden", config.relaunchWhenHidden)) {
                Text("Install automatically")
                Text("Installs when Kura is hidden")
            }
        }
    }

    private var status: String {
        switch updater.phase {
        case .available: "Update available"
        case .downloading: "Downloading update…"
        case .ready: "Update ready"
        case .waitingForIdle: "Relaunches when hidden"
        case .relaunching: "Relaunching…"
        case .upToDate: "Up to date"
        case .current: Self.info("CFBundleVersion").map { "Build \($0)" } ?? "Running from source"
        }
    }

    private static func info(_ key: String) -> String? {
        Bundle.main.infoDictionary?[key] as? String
    }
}

private struct ConfigErrorSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if let message = library.configError {
            Section { ErrorLabel(message: message) }
        }
    }
}

private func tildePath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}

extension LibraryModel {
    fileprivate func setting(_ key: String, _ value: Bool) -> Binding<Bool> {
        Binding(get: { value }, set: { new in Task { await self.setConfig(key, to: new ? "true" : "false") } })
    }
}
