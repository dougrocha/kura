import AppKit
import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @State private var pane: Pane? = .general
    @State private var needingAction = 0

    enum Pane: CaseIterable, Identifiable {
        case general, devices, keyboard

        var id: Self { self }

        var title: String {
            switch self {
            case .general: "General"
            case .devices: "Devices"
            case .keyboard: "Shortcuts"
            }
        }
    }

    static let windowID = "settings"
    static let sidebarWidth: CGFloat = 215
    static let sidebarRange: ClosedRange<CGFloat> = 190...260
    static let paneWidth: CGFloat = 560
    static let paneMaxWidth: CGFloat = 680
    static let minimum = CGSize(width: 680, height: 460)

    var body: some View {
        NavigationSplitView {
            List(selection: $pane) {
                SidebarStatus().tag(Pane.general)
                Label {
                    Text("Devices")
                } icon: {
                    SettingsIcon(symbol: "laptopcomputer.and.iphone", color: .green)
                }
                .badge(needingAction)
                .tag(Pane.devices)
                Label {
                    Text("Shortcuts")
                } icon: {
                    SettingsIcon(symbol: "command", color: .blue)
                }
                .tag(Pane.keyboard)
            }
            .sidebarStaysOpen(width: Self.sidebarWidth, in: Self.sidebarRange)
        } detail: {
            detail(for: pane ?? .general)
                .frame(maxWidth: Self.paneMaxWidth)
                .frame(maxWidth: .infinity)
                .navigationTitle((pane ?? .general).title)
        }
        .frame(
            minWidth: Self.minimum.width, idealWidth: Self.sidebarWidth + Self.paneWidth,
            minHeight: Self.minimum.height, idealHeight: 560)
        .background(ResizableWindow(name: "KuraSettings", minimum: Self.minimum))
        .task { await library.refreshConfig() }
        .task(id: library.controlAddress) { await countDevices() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await library.refreshConfig() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.showPane)) { pane = $0.object as? Pane }
    }

    @ViewBuilder private func detail(for pane: Pane) -> some View {
        switch pane {
        case .general: KuraPane()
        case .devices: DevicesDetail()
        case .keyboard: KeyboardPane()
        }
    }

    private func countDevices() async {
        guard let address = library.controlAddress else { return needingAction = 0 }
        let control = SyncControl(address: address)
        while !Task.isCancelled {
            if let devices = try? await control.devices() {
                needingAction = devices.count { $0.state.action != nil }
            }
            try? await Task.sleep(for: .seconds(10))
        }
    }
}

private struct SidebarStatus: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 0) {
                Text("General")
                if let problem = library.serverProblem {
                    Text(problem).font(.caption).foregroundStyle(.secondary)
                }
            }
        } icon: {
            SettingsIcon(symbol: "gearshape", color: .gray)
        }
    }
}

extension LibraryModel {
    var serverProblem: String? {
        if error != nil { return "Stopped" }
        return isStarting ? "Starting" : nil
    }
}

struct KuraPane: View {
    @Environment(LibraryModel.self) private var library
    @State private var restarting = false
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @AppStorage(GIFPlayback.key) private var playback = GIFPlayback.selected

    nonisolated static let hasUpdates = Bundle.main.infoDictionary?["CFBundleVersion"] != nil

    var body: some View {
        Form {
            if let config = library.config, Self.hasUpdates { UpdateCard(config: config) }

            if let config = library.config {
                Section {
                    SettingRow("Location", tildePath(config.libraryFolder)) {
                        Menu("Show in Finder") {
                            Button("Change…", action: choose)
                            if config.library != nil {
                                Button("Use Default Folder") { Task { await library.setConfig("library", to: nil) } }
                            }
                        } primaryAction: {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: config.libraryFolder)
                        }
                        .menuStyle(.button)
                    }
                    Toggle(isOn: library.setting("pick.close_after_copy", config.closeAfterCopy)) {
                        Text("Hide after copying")
                        Text(config.closeAfterCopy ? "Kura hides when you copy an image." : "Kura stays open when you copy an image.")
                    }
                } header: {
                    SectionTitle("Library")
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Color scheme")
                    AppearanceTiles(selection: $appearance)
                }
                .padding(.vertical, 2)
                .onChange(of: appearance) { _, new in new.apply() }
                Picker(selection: $playback) {
                    ForEach(GIFPlayback.allCases) { Text($0.title).tag($0) }
                } label: {
                    Text("Play GIFs")
                    Text(playback.summary)
                }
            } header: {
                SectionTitle("Appearance")
            }

            ConfigErrorSection()

            Section {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    SettingRow("Kura Server", running(now: context.date)) {
                        Button("Restart") { restarting = true }.buttonStyle(.bordered)
                    }
                }
                if library.error != nil {
                    ProblemView(problem: .serverStopped, compact: true)
                }
            } header: {
                SectionTitle("Server")
            }
        }
        .formStyle(.grouped)
        .buttonStyle(.bordered)
        .confirmationDialog("Restart Kura Server?", isPresented: $restarting) {
            Button("Restart") { Task { await library.restartServer() } }
        } message: {
            Text("Syncing pauses for a moment.")
        }
    }

    private func running(now: Date) -> String {
        if library.error != nil { return "Stopped" }
        if library.isStarting { return "Starting…" }
        guard let started = library.serverStartedAt else { return "Running on this Mac" }
        let minutes = Int(now.timeIntervalSince(started) / 60)
        return switch minutes {
        case ..<1: "Just started"
        case ..<60: "Running for \(minutes) min"
        case ..<1440: "Running for \(minutes / 60) hr"
        case ..<2880: "Running for 1 day"
        default: "Running for \(minutes / 1440) days"
        }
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

private struct UpdateCard: View {
    @Environment(LibraryModel.self) private var library
    @Environment(Updater.self) private var updater
    let config: KuraConfig
    @State private var showingOptions = false

    var body: some View {
        Section {
            HStack(spacing: 12) {
                AppIconImage(size: RowIcon.side)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline)
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(subtitle(now: context.date)).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if updater.phase.needsYou {
                    Button("Install") { updater.relaunch() }
                } else {
                    Button("Check Now") { updater.checkForUpdates() }
                }
                Button { showingOptions = true } label: {
                    Image(systemName: "info.circle").imageScale(.large)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Update options")
            }
            .padding(.vertical, 2)
        }
        .sheet(isPresented: $showingOptions) {
            VStack(alignment: .trailing, spacing: 16) {
                Form {
                    Toggle(isOn: library.setting("mac.relaunch_when_hidden", config.relaunchWhenHidden)) {
                        Text("Install updates automatically")
                        Text("Waits until Kura is hidden, then relaunches.")
                    }
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(height: 70)
                Button("Done") { showingOptions = false }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            .frame(width: 420)
        }
    }

    private var title: String {
        switch updater.phase {
        case .current, .upToDate: "Kura \(AppVersion.text)"
        case .available: "An update is ready"
        case .downloading: "Downloading update…"
        case .ready: "An update is ready"
        case .waitingForIdle: "Updates when hidden"
        case .relaunching: "Relaunching…"
        }
    }

    private func subtitle(now: Date) -> String {
        let checked = updater.checkedAt.map { "checked \(DeviceRow.ago($0, now: now))" }
        guard [.current, .upToDate].contains(updater.phase) else { return checked.map { "Last \($0)" } ?? "" }
        return ["Up to date", checked].compactMap(\.self).joined(separator: " · ")
    }
}

private extension Updater.Phase {
    var needsYou: Bool { self == .available || self == .ready }
}

private struct ConfigErrorSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if library.configError != nil {
            Section { ProblemView(problem: .settings, compact: true) }
        }
    }
}

private struct ResizableWindow: NSViewRepresentable {
    let name: String
    let minimum: CGSize

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.contentMinSize = minimum
            window.setFrameUsingName(name)
            window.setFrameAutosaveName(name)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private func tildePath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}

extension LibraryModel {
    fileprivate func setting(_ key: String, _ value: Bool) -> Binding<Bool> {
        Binding(get: { value }, set: { new in Task { await self.setConfig(key, to: new ? "true" : "false") } })
    }
}

struct SettingRow<Controls: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let controls: Controls

    init(_ title: String, _ subtitle: String, @ViewBuilder controls: () -> Controls) {
        self.title = title
        self.subtitle = subtitle
        self.controls = controls()
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            HStack { controls }.fixedSize()
        }
    }
}

struct SectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title).font(.headline).foregroundStyle(.primary)
    }
}
