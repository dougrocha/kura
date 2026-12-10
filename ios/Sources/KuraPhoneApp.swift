import SwiftUI

@main
struct KuraPhoneApp: App {
    @State private var library = LibraryModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(library)
                .task { await library.run() }
                .onChange(of: phase) { _, now in
                    if now == .active {
                        Task {
                            await library.reviveIfNeeded()
                            await library.importShared()
                            await library.refresh()
                        }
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
        var health = URLRequest(url: client.url("/health"))
        health.timeoutInterval = 2
        var answers = (try? await URLSession.shared.data(for: health)) != nil
        if answers, case .control(let address) = sync {
            answers = (try? await SyncControl(address: address, timeout: 2).device()) != nil
        }
        if !answers { await restartServer() }
    }
}
