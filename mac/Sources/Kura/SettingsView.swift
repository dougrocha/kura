import AppKit
import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @State private var pane: Pane? = .library
    @State private var search = ""
    @State private var deviceCount: Int?

    enum Pane: String, CaseIterable, Identifiable {
        case library, general, keyboard, devices

        var id: Self { self }

        var title: String {
            switch self {
            case .library: "Library"
            case .general: "General"
            case .keyboard: "Keyboard"
            case .devices: "Devices"
            }
        }

        var symbol: String {
            switch self {
            case .library: "photo.stack"
            case .general: "gearshape.fill"
            case .keyboard: "keyboard.fill"
            case .devices: "laptopcomputer.and.iphone"
            }
        }

        var color: Color {
            switch self {
            case .library: .indigo
            case .general: .gray
            case .keyboard: .blue
            case .devices: .green
            }
        }

        var keywords: String {
            switch self {
            case .library: "kura images synced restart address server folder version"
            case .general: "updates version check install relaunch copy close hide return double-click library folder finder"
            case .keyboard: "keybindings keybinds shortcuts hotkey quick pick keys record"
            case .devices: "sync pair add device code qr remove iphone mac tailscale"
            }
        }
    }

    private var panes: [Pane] {
        let words = search.lowercased().split(separator: " ")
        return Pane.allCases.filter { pane in
            let text = "\(pane.title) \(pane.keywords)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $pane) {
                if panes.contains(.library) {
                    LibrarySummaryRow(compact: true).tag(Pane.library)
                }
                Section {
                    ForEach(panes.filter { $0 != .library }) { pane in
                        Label {
                            Text(pane.title)
                        } icon: {
                            SettingsIcon(symbol: pane.symbol, color: pane.color)
                        }
                        .badge(pane == .devices ? deviceCount ?? 0 : 0)
                        .tag(pane)
                    }
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: "Search")
            .navigationSplitViewColumnWidth(220)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                if let pane {
                    detail(for: pane)
                } else {
                    ContentUnavailableView.search(text: search)
                }
            }
            .navigationTitle(pane?.title ?? "Settings")
        }
        .frame(width: 720, height: 500)
        .onChange(of: search) { if let first = panes.first, !panes.contains(pane ?? first) { pane = first } }
        .task { await library.refreshConfig() }
        .task(id: RecountWhenChanged(sync: library.sync, pane: pane)) { await countDevices() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                await library.refreshConfig()
                await countDevices()
            }
        }
    }

    @ViewBuilder private func detail(for pane: Pane) -> some View {
        switch pane {
        case .library: LibraryDetail()
        case .devices: DevicesDetail()
        case .keyboard: KeyboardPane()
        case .general:
            if let config = library.config {
                GeneralPane(config: config)
            } else if library.isStarting {
                ProgressView("Starting…")
            } else {
                ContentUnavailableView(
                    "Settings Unavailable",
                    systemImage: "gearshape",
                    description: Text(
                        library.serverStartedAt == nil && library.client != nil
                            ? "This library was opened outside Kura."
                            : "Kura can't open the library."
                    )
                )
            }
        }
    }

    private struct RecountWhenChanged: Equatable {
        let sync: SyncStatus
        let pane: Pane?
    }

    private func countDevices() async {
        guard let address = library.controlAddress else {
            deviceCount = nil
            return
        }
        if let devices = try? await SyncControl(address: address).devices() {
            deviceCount = devices.count
        }
    }
}

private struct GeneralPane: View {
    @Environment(LibraryModel.self) private var library
    let config: KuraConfig

    var body: some View {
        Form {
            UpdatesSection(config: config)

            Section("Copying") {
                Toggle(isOn: library.setting("pick.close_after_copy", config.closeAfterCopy)) {
                    Text("Close after copying")
                    Text("Return or double-click hides Kura.")
                }
            }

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
                Text("Changing it doesn't move existing images.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
                Text("Kura relaunches once it's hidden.")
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
