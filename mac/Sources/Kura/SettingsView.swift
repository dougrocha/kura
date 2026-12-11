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
            case .general: 460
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
                // A build run from source has no updates to check.
                if Bundle.main.infoDictionary?["CFBundleVersion"] != nil { UpdatesSection(config: config) }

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
                    SectionTitle("Library")
                } footer: {
                    Text("Existing images stay where they are.")
                }

                Section {
                    Toggle(isOn: library.setting("pick.close_after_copy", config.closeAfterCopy)) {
                        Text("Hide after copying")
                        Text("Return or double-click copies, then hides Kura")
                    }
                } header: {
                    SectionTitle("Copying")
                }

                Section {
                    LabeledContent("Version", value: Self.version)
                } header: {
                    SectionTitle("About")
                }
            }

            ConfigErrorSection()
        }
        .formStyle(.grouped)
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        return (info?["CFBundleVersion"] as? String).map { "\(short) (\($0))" } ?? short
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
        Section {
            LabeledContent {
                Button("Check Now") { updater.checkForUpdates() }
            } label: {
                Text("Updates")
                Text(status)
            }

            Toggle(isOn: library.setting("mac.relaunch_when_hidden", config.relaunchWhenHidden)) {
                Text("Install automatically")
                Text("Installs when Kura is hidden")
            }
        } header: {
            SectionTitle("Updates")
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
        case .current: "Up to date"
        }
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

/// A section heading: small and grey, as on the iPhone.
struct SectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
    }
}
