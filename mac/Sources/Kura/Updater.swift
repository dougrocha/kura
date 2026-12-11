import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class Updater {
    enum Phase: Equatable {
        case current
        case upToDate
        case available
        case downloading
        case ready
        case waitingForIdle
        case relaunching
    }

    private(set) var phase = Phase.current
    private(set) var isHidden = false
    /// When Kura last looked for a newer build.
    private(set) var checkedAt: Date?
    @ObservationIgnored var relaunchWhenHidden: () -> Bool = { true }

    private let bundleURL = Bundle.main.bundleURL
    private let launchedBuild = Updater.build(at: Bundle.main.bundleURL)

    private var found: Bool { phase != .current && phase != .upToDate }

    func start() {
        guard launchedBuild != nil else { return }
        Task {
            while !found {
                try? await Task.sleep(for: .seconds(30))
                checkDisk()
            }
        }
        Task {
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didHideNotification)
            where phase == .waitingForIdle || (phase == .ready && relaunchWhenHidden()) {
                relaunch(activate: false)
            }
        }
    }

    func checkForUpdates() {
        isHidden = false
        guard !found, !checkDisk() else { return }
        phase = .upToDate
        Task {
            try? await Task.sleep(for: .seconds(3))
            if phase == .upToDate { phase = .current }
        }
    }

    func download() {
        guard phase == .available else { return }
        phase = .downloading
        Task {
            try? await Task.sleep(for: .milliseconds(Int.random(in: 1200...2000)))
            if phase == .downloading { phase = .ready }
        }
    }

    func dismiss() {
        if phase == .upToDate { phase = .current } else { isHidden = true }
    }

    @discardableResult private func checkDisk() -> Bool {
        checkedAt = .now
        guard !found, let launchedBuild, let onDisk = Self.build(at: bundleURL), onDisk != launchedBuild else {
            return found
        }
        phase = .available
        isHidden = false
        return true
    }

    func relaunchWhenIdle() {
        phase = .waitingForIdle
        isHidden = false
    }

    func relaunch(activate: Bool = true) {
        phase = .relaunching
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(filePath: "/bin/sh")
        task.arguments = [
            "-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; open \(activate ? "" : "-g ")\"$0\"",
            bundleURL.path,
        ]
        do {
            try task.run()
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                NSApp.terminate(nil)
            }
        } catch {
            phase = .ready
        }
    }

    /// From disk, not `Bundle.main`, which keeps the Info.plist it launched with.
    private static func build(at url: URL) -> String? {
        let plist = url.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
            let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return info["CFBundleVersion"] as? String
    }
}

struct UpdatePill: View {
    @Environment(Updater.self) private var updater
    @State private var optionHeld = false

    var body: some View {
        Group {
            if updater.phase != .current && !updater.isHidden {
                HStack(spacing: 10) {
                    StatusIcon(phase: updater.phase)
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .contentTransition(.interpolate)
                        .lineLimit(1)
                    if updater.phase == .available {
                        PillButton(title: "Download") { updater.download() }
                    } else if updater.phase == .ready {
                        PillButton(title: optionHeld ? "Later" : "Relaunch") {
                            if optionHeld { updater.relaunchWhenIdle() } else { updater.relaunch() }
                        }
                        .help("Hold ⌥ to relaunch when Kura is hidden")
                    } else if updater.phase == .waitingForIdle {
                        PillButton(title: "Relaunch") { updater.relaunch() }
                            .help("Kura also relaunches by itself the next time you hide it (⌘H)")
                    }
                    if updater.phase != .relaunching {
                        Button { updater.dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                                .background(.quaternary, in: .circle)
                        }
                        .buttonStyle(.plain)
                        .help("Hide")
                    }
                }
                .padding(.leading, 13)
                .padding(.trailing, 9)
                .padding(.vertical, 11)
                .glassEffect(.regular, in: .capsule)
                .padding(12)
                .transition(.opacity.combined(with: .offset(y: 8)))
            }
        }
        .animation(.smooth, value: updater.phase)
        .animation(.smooth(duration: 0.15), value: optionHeld)
        .onModifierKeysChanged(mask: .option) { _, keys in optionHeld = keys.contains(.option) }
    }

    private var title: String {
        switch updater.phase {
        case .current, .available: "Kura update available"
        case .downloading: "Downloading update…"
        case .upToDate: "Kura is up to date"
        case .ready: "Kura is ready to update"
        case .waitingForIdle: "Kura will relaunch when hidden"
        case .relaunching: "Relaunching"
        }
    }
}

private struct PillButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 22)
                .background(.quaternary, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }
}

private struct StatusIcon: View {
    let phase: Updater.Phase

    var body: some View {
        ZStack {
            switch phase {
            case .downloading, .relaunching:
                ProgressView().controlSize(.small)
            case .upToDate:
                Circle().fill(.primary)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.background)
            default:
                Circle().fill(.primary)
                Image(systemName: phase == .waitingForIdle ? "clock" : "arrow.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.background)
            }
        }
        .frame(width: 20, height: 20)
        .transition(.opacity)
    }
}
