import AppKit
import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @State private var pane: Pane? = .general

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
                ForEach(Pane.allCases) { pane in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(pane.title)
                        if pane == .general, let problem = library.serverProblem {
                            Text(problem).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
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
            minHeight: Self.minimum.height, idealHeight: 650)
        .background(ResizableWindow(name: "KuraSettings", minimum: Self.minimum))
        .task { await library.refreshConfig() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await library.refreshConfig() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.showPane)) { pane = $0.object as? Pane }
    }

    @ViewBuilder private func detail(for pane: Pane) -> some View {
        switch pane {
        case .general: KuraPane().toolbar { ToolbarHeight() }
        case .devices: DevicesDetail()
        case .keyboard: KeyboardPane().toolbar { ToolbarHeight() }
        }
    }
}

struct ToolbarHeight: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Color.clear.frame(width: 1, height: 28).accessibilityHidden(true)
        }
        .sharedBackgroundVisibility(.hidden)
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
        BoxPage {
            if let config = library.config {
                BoxSection(title: "Library") {
                    BoxLine(title: "Location", subtitle: tildePath(config.libraryFolder)) {
                        HStack(spacing: 8) {
                            if config.library != nil {
                                Button("Use Default Folder", systemImage: "arrow.uturn.backward") {
                                    Task { await library.setConfig("library", to: nil) }
                                }
                                .labelStyle(.iconOnly)
                                .help("Use Default Folder")
                            }
                            Button("Show in Finder") {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: config.libraryFolder)
                            }
                            Button("Change…", action: choose)
                        }
                    }
                    BoxToggle(title: "Hide After Copying", isOn: library.setting("pick.close_after_copy", config.closeAfterCopy))
                }
            }

            BoxSection(title: "Appearance") {
                BoxLine(title: "Theme") {
                    AppearanceTiles(selection: $appearance)
                        .onChange(of: appearance) { _, new in new.apply() }
                }
                BoxLine(title: "Play GIFs") {
                    Picker("Play GIFs", selection: $playback) {
                        ForEach(GIFPlayback.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
            }

            if library.configError != nil { ProblemView(problem: .settings, compact: true) }

            BoxSection(title: "Quick Pick") {
                PasteForMeRows()
            }

            if let config = library.config, Self.hasUpdates { UpdateSection(config: config) }

            BoxSection(title: "Server") {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    BoxLine(title: "Kura Server", subtitle: running(now: context.date)) {
                        Button("Restart") { restarting = true }
                    }
                }
                if library.error != nil { ProblemView(problem: .serverStopped, compact: true) }
            }

            Text("Kura \(AppVersion.text)").font(.subheadline).foregroundStyle(.secondary)
        }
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

private struct UpdateSection: View {
    @Environment(LibraryModel.self) private var library
    @Environment(Updater.self) private var updater
    let config: KuraConfig

    var body: some View {
        BoxSection(title: "Updates") {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                BoxLine(title: status, subtitle: checked(now: context.date)) {
                    switch updater.phase {
                    case .ready, .waitingForIdle: Button("Relaunch") { updater.relaunch() }
                    default: Button("Check for Updates") { updater.checkForUpdates() }
                    }
                }
            }
            BoxToggle(
                title: "Install Updates Automatically",
                isOn: library.setting("mac.relaunch_when_hidden", config.relaunchWhenHidden))
        }
    }

    private func checked(now: Date) -> String? {
        guard [.current, .upToDate].contains(updater.phase), updater.problem == nil else { return nil }
        return updater.checkedAt.map { "Checked \(DeviceRow.ago($0, now: now))" }
    }

    private var status: String {
        switch updater.phase {
        case .current, .upToDate:
            updater.problem ?? (updater.checkedAt == nil ? "Not checked yet" : "Up to date")
        case .checking: "Checking…"
        case .failed(let problem): problem
        case .ready: "An update is ready"
        case .downloading: "Downloading update…"
        case .waitingForIdle: "Updates when hidden"
        case .relaunching: "Relaunching…"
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
