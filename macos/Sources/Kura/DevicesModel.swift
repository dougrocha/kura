import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
@Observable
final class DevicesModel {
    let control: SyncControl
    private(set) var thisDevice: ThisDevice?
    private(set) var devices: [DeviceRow] = []
    private(set) var isSyncing = false
    private(set) var error: Problem?
    private(set) var joined: Joined?
    #if os(iOS)
    private(set) var tailnet = TailnetStatus(state: .checking)
    #endif
    @ObservationIgnored private var known: Set<String>?
    @ObservationIgnored private var rows: [DeviceRow] = []
    private let refreshes: Bool
    private let labels: DeviceLabels

    struct Joined: Equatable {
        let device: DeviceRow
        var notice: String { device.isPaired ? "Paired with \(device.title)" : "Now syncing with \(device.title)" }
    }

    init(control: SyncControl, thisDevice: ThisDevice? = nil, devices: [DeviceRow] = [],
         refreshes: Bool = true, labels: DeviceLabels = DeviceLabels()) {
        self.control = control
        self.refreshes = refreshes
        self.labels = labels
        self.thisDevice = thisDevice
        rows = devices
        self.devices = labelled(devices)
    }

    #if os(macOS)
    var tailnet: TailnetStatus {
        switch thisDevice?.tailscale.state {
        case .signedIn(let account):
            TailnetStatus(
                state: thisDevice?.tailscale.enabled == true ? .syncing(login: account.login) : .syncOff(login: account.login),
                name: account.address)
        case .off(let why): TailnetStatus(state: why.contains("isn't installed") ? .notInstalled : .off)
        case nil: TailnetStatus(state: .checking)
        }
    }
    #else
    func refreshTailnet() async {
        guard let address = Tailnet.current() else {
            tailnet = TailnetStatus(state: UIApplication.shared.canOpenURL(TailnetStatus.app) ? .off : .notInstalled)
            return
        }
        var name = tailnet.name
        if name == nil { name = await Tailnet.name(of: address) }
        tailnet = TailnetStatus(state: .syncing(login: nil), name: name)
    }
    #endif

    func setLabel(_ label: DeviceLabel, for fingerprint: String) {
        labels.set(label, for: fingerprint)
        devices = labelled(rows)
    }

    private func labelled(_ rows: [DeviceRow]) -> [DeviceRow] {
        let all = labels.all
        return rows.map { row in
            var row = row
            row.label = all[row.fingerprint] ?? DeviceLabel()
            return row
        }
    }

    func keepRefreshing() async {
        while !Task.isCancelled, refreshes {
            await refresh()
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func refresh() async {
        do {
            thisDevice = try await control.device()
            apply(try await control.devices())
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = .devices
        }
    }

    func syncNow() async {
        isSyncing = true
        defer { isSyncing = false }
        do {
            apply(try await control.syncNow())
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = .devices
        }
    }

    func setTailscale(_ enabled: Bool) async {
        do {
            thisDevice = try await control.setTailscale(enabled)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = .devices
        }
        await refresh()
    }

    func remove(_ device: DeviceRow) async {
        do {
            try await control.remove(device.fingerprint)
            labels.remove(device.fingerprint)
        } catch {
            self.error = .devices
        }
        await refresh()
    }

    nonisolated static func target(from entry: String) -> String? {
        let target = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        return target.isEmpty ? nil : target
    }

    @discardableResult
    func pair(_ target: String, label: DeviceLabel = DeviceLabel()) async throws -> DeviceIdentity {
        #if os(iOS)
        if SampleDevices.enabled { return try await SampleDevices.pair(target) }
        #endif
        let device = try await control.pair(target)
        if !label.isEmpty { labels.set(label, for: device.fingerprint) }
        await refresh()
        #if os(macOS)
        if let row = devices.first(where: { $0.fingerprint == device.fingerprint }) { joined = Joined(device: row) }
        #endif
        return device
    }

    func dismissJoined() {
        joined = nil
    }

    #if os(macOS)
    private static func pairedAgain(from old: [DeviceRow], to new: [DeviceRow]) -> DeviceRow? {
        new.last { device in
            guard device.isPaired, let before = old.first(where: { $0.fingerprint == device.fingerprint }) else { return false }
            return !before.isPaired || before.pairedAt != device.pairedAt || (before.issue == .refused && device.issue == nil)
        }
    }
    #endif

    private func apply(_ rows: [DeviceRow]) {
        if let known, let new = rows.last(where: { !known.contains($0.fingerprint) }) {
            joined = Joined(device: labelled([new])[0])
        }
        #if os(macOS)
        if known != nil, let again = Self.pairedAgain(from: self.rows, to: rows) {
            joined = Joined(device: labelled([again])[0])
        }
        #endif
        known = Set(rows.map(\.fingerprint))
        self.rows = rows
        devices = labelled(rows)
    }
}

struct TailnetStatus: Equatable {
    enum State: Equatable {
        case syncing(login: String?)
        case syncOff(login: String)
        case off
        case notInstalled
        case checking
    }

    var state: State
    var name: String?

    static let app = URL(string: "tailscale://")!
}

extension DeviceRow {
    var symbol: String { label.icon ?? Self.symbol(for: name) }

    static func symbol(for name: String) -> String {
        let name = name.lowercased()
        if name.contains("iphone") { return "iphone" }
        if name.contains("ipad") { return "ipad" }
        if name.contains("mac") { return "laptopcomputer" }
        return "desktopcomputer"
    }

    var isPhone: Bool { Self.symbol(for: name) == "iphone" }

    var state: DeviceState {
        guard isSyncing else { return .unpaired }
        switch issue {
        case .refused: return .refused(by: name)
        case .diverged: return .diverged
        case .other: return .failed(lastError)
        case .offline: return .offline(since: lastSynced)
        case nil: return lastSynced.map(DeviceState.synced) ?? .neverSynced
        }
    }
}

enum DeviceState: Equatable {
    case synced(Date)
    case neverSynced
    case offline(since: Date?)
    case unpaired
    case refused(by: String)
    case diverged
    case failed(String?)

    enum Action {
        case tryAgain

        var title: String { "Try Again" }
    }

    func words(now: Date = .now) -> String {
        switch self {
        case .synced(let date): DeviceRow.synced(date, now: now)
        case .neverSynced: "Not synced yet"
        case .offline(let date): date.map { "Offline, \(DeviceRow.synced($0, now: now).lowercased())" } ?? "Offline"
        case .unpaired: "Not paired"
        case .refused: "Unpaired. Pair again to sync."
        case .diverged, .failed: "Sync failed"
        }
    }

    var tone: StatusDot.Tone {
        switch self {
        case .synced: .green
        case .diverged, .failed: .red
        case .neverSynced, .offline, .unpaired, .refused: .grey
        }
    }

    var action: Action? {
        switch self {
        case .diverged, .failed: .tryAgain
        case .synced, .neverSynced, .offline, .unpaired, .refused: nil
        }
    }

    var explanation: String? {
        switch self {
        case .refused(let name): "\(name) removed \(DeviceWords.thisDevice), so syncing stopped. Pair again from \(name) to resume."
        case .diverged: "Both devices changed the same images. Kura paused syncing with this device. Run kura sync repair on a computer, then try again."
        case .failed: "Open Kura on that device. Kura keeps trying."
        case .offline: "Kura syncs again when it can reach it."
        case .synced, .neverSynced, .unpaired: nil
        }
    }
}

enum DeviceWords {
    #if os(macOS)
    static let thisDevice = "this Mac"
    #else
    static let thisDevice = "this iPhone"
    #endif
    #if os(macOS)
    static let removeButton = "Remove Device…"
    #else
    static let removeButton = "Remove Device"
    #endif
    static let adminURL = URL(string: "https://login.tailscale.com/admin/machines")!
    static func removeMessage(_ device: DeviceRow) -> String {
        let stops = "It stops syncing until you pair again."
        guard device.viaTailscale else { return stops }
        return stops + " It can still sync over Tailscale until you remove it there too."
    }
    static let phoneNote = "Syncs while Kura is open on it."

    static func removeTitle(_ device: DeviceRow?) -> String {
        "Remove \(device?.title ?? "Device")?"
    }
}

/// What went wrong, in words for people: a short title and one sentence about what to do.
struct Problem: Equatable {
    let symbol: String
    let title: String
    let detail: String
    var needsYou = false

    static let unreachable = Problem(
        symbol: "wifi.exclamationmark", title: "Can't Reach That Device",
        detail: "Open Kura on it, and keep both devices on the same Wi-Fi or on Tailscale.")

    static func pairing(_ error: Error) -> Problem {
        switch (error as? KuraError)?.code {
        case "unreachable": .unreachable
        case "refused":
            Problem(
                symbol: "qrcode", title: "That Link Is Closed",
                detail: "Open Pair in Kura on your other device again, then use what it shows.", needsYou: true)
        case "old_link":
            Problem(
                symbol: "arrow.down.circle", title: "Update Kura on Your Other Device",
                detail: "It shows a link from an older Kura. Update it, then pair again.", needsYou: true)
        case "invalid_input":
            Problem(
                symbol: "qrcode", title: "Couldn't Use That Address or Link",
                detail: "Use the QR code or the whole link from Pair in Kura on your other device.")
        case "link_needed": .linkNeeded
        case "tailscale_off":
            Problem(
                symbol: "network.slash", title: "Turn On Tailscale",
                detail: "That device is on Tailscale. Turn on Tailscale on \(DeviceWords.thisDevice), then try again.",
                needsYou: true)
        case "not_accepted":
            Problem(
                symbol: "person.crop.circle.badge.xmark", title: "That Device Said No",
                detail: "Use the same Tailscale account on both and turn on Tailscale sync there, or scan its QR code.",
                needsYou: true)
        default:
            Problem(
                symbol: "exclamationmark.circle", title: "Couldn't Pair",
                detail: "Try again. If it keeps happening, open Kura again on both devices.")
        }
    }

    static let camera = Problem(
        symbol: "camera", title: "Camera Isn't Available", detail: "Close other apps using the camera, then try again.")

    static let devices = Problem(
        symbol: "arrow.triangle.2.circlepath", title: "Couldn't Update Devices", detail: "Kura keeps trying.")

    static let qrCode = Problem(
        symbol: "qrcode", title: "Couldn't Show a QR Code", detail: "Restart Kura Server in General, then try again.")

    #if os(macOS)
    static let linkNeeded = Problem(
        symbol: "person.crop.circle.badge.questionmark", title: "Not One of Your Devices on Tailscale",
        detail: "Open Pair on that device and paste its link here, or scan this Mac's QR code with it.", needsYou: true)
    #else
    static let linkNeeded = Problem(
        symbol: "person.crop.circle.badge.questionmark", title: "Not a Tailscale Address",
        detail: "Kura connects by address over Tailscale. Without it, scan the QR code from Pair on that device.", needsYou: true)
    #endif

    static let serverStopped = Problem(
        symbol: "exclamationmark.circle", title: "Kura Server Stopped", detail: "Click Restart to start it again.")

    static let settings = Problem(
        symbol: "exclamationmark.circle", title: "Couldn't Save That Setting", detail: "Try again. Your other settings didn't change.")

    static let library = Problem(
        symbol: "exclamationmark.circle", title: "Can't Open Library", detail: "Close Kura and open it again.")
}
