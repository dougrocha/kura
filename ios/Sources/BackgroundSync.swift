import BackgroundTasks
import UIKit

@MainActor
enum BackgroundSync {
    private static let refresh = identifier("refresh")
    private static let catchUp = identifier("catchup")
    private static let handover = Duration.seconds(5)

    static func register(_ library: LibraryModel) {
        for identifier in [refresh, catchUp] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                nonisolated(unsafe) let task = task
                MainActor.assumeIsolated { run(task, library) }
            }
        }
    }

    static func leave(_ library: LibraryModel) {
        schedule()
        let stay = Stay()
        let work = Task {
            _ = await sync(library)
            stay.end()
        }
        stay.begin { work.cancel() }
    }

    private static func run(_ task: BGTask, _ library: LibraryModel) {
        schedule()
        let work = Task {
            await library.wake()
            task.setTaskCompleted(success: await sync(library))
        }
        task.expirationHandler = { work.cancel() }
    }

    private static func schedule() {
        let short = BGAppRefreshTaskRequest(identifier: refresh)
        short.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        let long = BGProcessingTaskRequest(identifier: catchUp)
        long.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        long.requiresNetworkConnectivity = true
        for request in [short, long] { try? BGTaskScheduler.shared.submit(request) }
    }

    private static func sync(_ library: LibraryModel) async -> Bool {
        guard case .control(let address) = library.sync else { return false }
        while !Task.isCancelled {
            do {
                _ = try await SyncControl(address: address).syncNow()
                try await Task.sleep(for: handover)
                return true
            } catch let error as KuraError where error.code == "sync_round_running" {
                continue
            } catch {
                return false
            }
        }
        return false
    }

    private static func identifier(_ name: String) -> String {
        "\(Bundle.main.bundleIdentifier ?? "kura").\(name)"
    }
}

@MainActor
private final class Stay {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    func begin(expired: @escaping @MainActor @Sendable () -> Void) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Sync") {
            expired()
            self.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

extension LibraryModel {
    fileprivate func wake() async {
        Task { await run() }
        for _ in 0..<50 where sync == .unknown && error == nil {
            try? await Task.sleep(for: .milliseconds(200))
        }
        await reviveIfNeeded()
        await importShared()
    }
}
