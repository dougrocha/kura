import AppKit
import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @State private var pane: Pane?
    @State private var needingAction = 0
    /// `config` stands in for the server's, for screenshots.
    private let sample: KuraConfig?

    init(pane: Pane = .kura, config: KuraConfig? = nil) {
        _pane = State(initialValue: pane)
        sample = config
    }

    enum Pane: CaseIterable, Identifiable {
        case kura, devices, keyboard

        var id: Self { self }

        var title: String {
            switch self {
            case .kura: "Kura"
            case .devices: "Devices"
            case .keyboard: "Shortcuts"
            }
        }
    }

    static let windowID = "settings"
    static let sidebarWidth: CGFloat = 215
    static let paneWidth: CGFloat = 560
    /// The smallest window that still shows a whole row of every page.
    static let minimum = CGSize(width: 680, height: 460)

    var body: some View {
        NavigationSplitView {
            List(selection: $pane) {
                SidebarStatus().tag(Pane.kura)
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
            .frame(minWidth: Self.sidebarWidth)
            .navigationSplitViewColumnWidth(min: Self.sidebarWidth, ideal: Self.sidebarWidth, max: Self.sidebarWidth)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            detail(for: pane ?? .kura)
                .navigationTitle((pane ?? .kura).title)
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
    }

    @ViewBuilder private func detail(for pane: Pane) -> some View {
        switch pane {
        case .kura: KuraDetail(config: sample)
        case .devices: DevicesDetail()
        case .keyboard: KeyboardPane()
        }
    }

    /// The Devices badge: how many devices show a Pair or Try Again button.
    private func countDevices() async {
        guard let address = library.controlAddress else { return needingAction = 0 }
        let control = SyncControl(address: address)
        while !Task.isCancelled {
            if let devices = try? await control.devices() {
                needingAction = devices.count { $0.action != nil }
            }
            try? await Task.sleep(for: .seconds(10))
        }
    }
}

/// The sidebar's first row and the Kura page's link: Kura's icon, name and whether it runs.
private struct SidebarStatus: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        HStack(spacing: 8) {
            AppIconImage(size: 28)
            VStack(alignment: .leading, spacing: 0) {
                Text("Kura")
                Text(library.serverState).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

extension LibraryModel {
    /// "Running", "Starting" or "Stopped".
    var serverState: String {
        if error != nil { return "Stopped" }
        return isStarting ? "Starting" : "Running"
    }
}

struct KuraDetail: View {
    @Environment(LibraryModel.self) private var library
    var config: KuraConfig?

    var body: some View {
        if let address = library.controlAddress {
            KuraPane(model: DevicesModel(control: SyncControl(address: address)), config: config).id(address)
        } else {
            KuraPane(model: nil, config: config)
        }
    }
}

/// The Kura page: the server, updates, the library, copying, and Tailscale.
struct KuraPane: View {
    @Environment(LibraryModel.self) private var library
    @State private var model: DevicesModel?
    @State private var restarting = false
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    private let sample: KuraConfig?
    private let polling: Bool

    init(model: DevicesModel?, config: KuraConfig? = nil, polling: Bool = true) {
        _model = State(initialValue: model)
        sample = config
        self.polling = polling
    }

    /// A build run from source has no updates to check.
    nonisolated static let hasUpdates = Bundle.main.infoDictionary?["CFBundleVersion"] != nil

    var body: some View {
        Form {
            Section {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    SettingRow("Server", running(now: context.date)) {
                        Button("Restart…") { restarting = true }
                    }
                }
                if let error = library.error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
                if let config = sample ?? library.config {
                    SettingRow("Library", libraryLine(config)) {
                        Button("Show in Finder") {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: config.libraryFolder)
                        }
                        Button("Change…", action: choose)
                        if config.library != nil {
                            Button("Use Default") { Task { await library.setConfig("library", to: nil) } }
                        }
                    }
                    Toggle("Hide after copying", isOn: library.setting("pick.close_after_copy", config.closeAfterCopy))
                }
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: appearance) { _, new in new.apply() }
            } header: {
                SectionTitle("General")
            }

            if let config = sample ?? library.config, Self.hasUpdates { UpdateCard(config: config) }

            ConfigErrorSection()

            if let model { TailscaleSection(model: model) }
        }
        .formStyle(.grouped)
        .buttonStyle(.bordered)
        .confirmationDialog("Restart Kura Server?", isPresented: $restarting) {
            Button("Restart") { Task { await library.restartServer() } }
        } message: {
            Text("Syncing pauses for a moment.")
        }
        .task {
            guard polling, let model else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func running(now: Date) -> String {
        // The sidebar already says Running; this line says for how long.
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

    /// "13 images in ~/Pictures/kura".
    private func libraryLine(_ config: KuraConfig) -> String {
        let folder = tildePath(config.libraryFolder)
        return library.isStarting ? folder : "\(library.countLabel) in \(folder)"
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

/// Whether Kura is up to date, and how it updates. Only in builds that update.
private struct UpdateCard: View {
    @Environment(LibraryModel.self) private var library
    @Environment(Updater.self) private var updater
    let config: KuraConfig

    var body: some View {
        Section {
            HStack(spacing: 12) {
                AppIconImage(size: RowIcon.side)
                    .overlay(alignment: .bottomTrailing) {
                        if !updater.phase.needsYou {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white, .green)
                                .background(Circle().fill(.background).padding(1))
                                .offset(x: 3, y: 3)
                        }
                    }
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
            }
            .padding(.vertical, 2)
            Toggle(isOn: library.setting("mac.relaunch_when_hidden", config.relaunchWhenHidden)) {
                Text("Install automatically")
                Text("Updates while Kura is hidden")
            }
        } header: {
            SectionTitle("Updates")
        }
    }

    private var title: String {
        switch updater.phase {
        case .current, .upToDate: "Kura is up to date"
        case .available: "An update is ready"
        case .downloading: "Downloading update…"
        case .ready: "An update is ready"
        case .waitingForIdle: "Updates when hidden"
        case .relaunching: "Relaunching…"
        }
    }

    private func subtitle(now: Date) -> String {
        guard let checked = updater.checkedAt else { return "Version \(AppVersion.text)" }
        return "Last checked \(DeviceRow.ago(checked, now: now))"
    }
}

private extension Updater.Phase {
    var needsYou: Bool { self == .available || self == .ready }
}

private struct ConfigErrorSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if let message = library.configError {
            Section { ErrorLabel(message: message) }
        }
    }
}

/// Keeps the Settings window's size between launches and stops it shrinking below `minimum`.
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

/// A title with a grey line under it, and its buttons centred on the right, as in System Settings.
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

/// A section heading: bold, as in System Settings.
struct SectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title).font(.headline).foregroundStyle(.primary)
    }
}
