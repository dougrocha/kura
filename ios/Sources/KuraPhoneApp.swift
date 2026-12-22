import SwiftUI

struct LaunchConfiguration {
    var openImage: String?
}

extension LaunchConfiguration {
    init(environment: [String: String]) {
        self.init(openImage: environment["KURA_OPEN_IMAGE"])
    }
}

@main
struct KuraPhoneApp: App {
    @State private var library: LibraryModel
    @Environment(\.scenePhase) private var phase
    @AppStorage(Appearance.key, store: ShareInbox.defaults) private var appearance = Appearance.system

    init() {
        let library = LibraryModel()
        _library = State(initialValue: library)
        BackgroundSync.register(library)
    }

    var body: some Scene {
        WindowGroup {
            LibraryView(launch: LaunchConfiguration(environment: ProcessInfo.processInfo.environment))
                .environment(library)
                .onChange(of: appearance, initial: true) { _, new in new.applyToWindows() }
                .onChange(of: phase) { _, now in if now == .active { appearance.applyToWindows() } }
                .task { await library.run() }
                .onChange(of: phase) { _, now in
                    if now == .active {
                        Task {
                            await library.reviveIfNeeded()
                            await library.importShared()
                            await library.refresh()
                        }
                    } else if now == .background {
                        BackgroundSync.leave(library)
                    }
                }
        }
    }
}

extension LibraryModel {
    /// iOS closes the sockets of an app it suspended, which leaves the server inside
    /// the app unreachable when it comes back.
    func reviveIfNeeded() async {
        guard let client else { return }
        async let health = Self.answers(URLRequest(url: client.url("/health"), timeoutInterval: 1))
        async let control = controlAnswers()
        let (healthy, controlled) = await (health, control)
        if !healthy || !controlled { await restartServer() }
    }

    private func controlAnswers() async -> Bool {
        guard case .control(let address) = sync else { return true }
        return (try? await SyncControl(address: address, timeout: 1).device()) != nil
    }

    private nonisolated static func answers(_ request: URLRequest) async -> Bool {
        (try? await URLSession.shared.data(for: request)) != nil
    }
}

extension Appearance {
    /// Sheets follow their window's style, but not a color scheme set on the view underneath them.
    @MainActor func applyToWindows() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.overrideUserInterfaceStyle = interfaceStyle }
        }
    }
}
