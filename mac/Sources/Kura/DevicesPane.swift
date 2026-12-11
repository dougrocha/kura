import SwiftUI

#if os(macOS)
struct DevicesDetail: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        switch library.sync {
        case .control(let address):
            DevicesPane(control: SyncControl(address: address)).id(address)
        case .off(let why):
            ContentUnavailableView("Sync Is Off", systemImage: "laptopcomputer.and.iphone", description: Text(why))
        case .unknown:
            if library.error != nil {
                ContentUnavailableView(
                    "Sync Isn't Available", systemImage: "laptopcomputer.and.iphone",
                    description: Text("Kura's server isn't running."))
            } else {
                ProgressView("Starting…")
            }
        }
    }
}
#endif

@MainActor
@Observable
final class DevicesModel {
    let control: SyncControl
    private(set) var thisDevice: ThisDevice?
    private(set) var devices: [DeviceRow] = []
    private(set) var nearby: [NearbyDevice] = []
    private(set) var isBrowsing = false
    private(set) var isSyncing = false
    private(set) var error: String?
    private(set) var joined: String?
    @ObservationIgnored private var known: Set<String>?

    init(control: SyncControl, thisDevice: ThisDevice? = nil, devices: [DeviceRow] = [], nearby: [NearbyDevice] = []) {
        self.control = control
        self.thisDevice = thisDevice
        self.devices = devices
        self.nearby = nearby
    }

    func refresh() async {
        do {
            thisDevice = try await control.device()
            apply(try await control.devices())
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func browse() async {
        guard !isBrowsing else { return }
        isBrowsing = true
        defer { isBrowsing = false }
        do {
            nearby = try await control.nearby().filter { !$0.paired }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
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
            self.error = error.localizedDescription
        }
    }

    func setTailscale(_ enabled: Bool) async {
        do {
            thisDevice = try await control.setTailscale(enabled)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
        await refresh()
    }

    func remove(_ device: DeviceRow) async {
        do {
            try await control.remove(device.fingerprint)
        } catch {
            self.error = error.localizedDescription
        }
        await refresh()
    }

    func pairOverTailscale(_ address: String) async throws {
        _ = try await control.pairOverTailscale(address: address)
        await paired(address, at: address)
    }

    func pair(_ address: String, code: String) async throws {
        let target = codeAddress(for: address)
        _ = try await control.pair(address: target, code: code.filter(\.isNumber))
        await paired(address, at: target)
    }

    /// Pairs a device we already know over Tailscale. True when it needs a code instead.
    func pairKnown(_ name: String) async -> Bool {
        do {
            try await pairOverTailscale(name)
            return false
        } catch let error as KuraError where error.needsCode {
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func paired(_ name: String, at target: String) async {
        nearby.removeAll { $0.address == target || $0.name == name }
        let before = Set(devices.map(\.fingerprint))
        await refresh()
        if joined == nil, let new = devices.first(where: { !before.contains($0.fingerprint) }) {
            joined = "Paired with \(new.name)"
        }
    }

    private func codeAddress(for text: String) -> String {
        nearby.first { $0.name.caseInsensitiveCompare(text) == .orderedSame }?.address ?? text
    }

    func dismissJoined() {
        joined = nil
    }

    private func apply(_ rows: [DeviceRow]) {
        if let known {
            let new = Self.joined(rows, since: known).map(\.name)
            if !new.isEmpty { joined = "Now syncing with \(new.formatted(.list(type: .and)))" }
        }
        known = Set(rows.map(\.fingerprint))
        devices = rows
    }

    nonisolated static func joined(_ rows: [DeviceRow], since known: Set<String>) -> [DeviceRow] {
        rows.filter { $0.viaTailscale && !$0.viaCode && !known.contains($0.fingerprint) }
    }
}

extension DeviceRow {
    var symbol: String { Self.symbol(for: name) }

    static func symbol(for name: String) -> String {
        let name = name.lowercased()
        if name.contains("iphone") { return "iphone" }
        if name.contains("ipad") { return "ipad" }
        if name.contains("mac") { return "laptopcomputer" }
        return "desktopcomputer"
    }

    var isPhone: Bool { symbol == "iphone" }

    /// One rule for every surface (Mac row, Mac popover, iPhone row and page): four states, each with one
    /// wording, one dot colour and at most one button that fixes it. Synced, Offline, Not paired (Pair) and
    /// Sync failed (Try Again). A device that removed this one is simply not paired; its reason says why.
    var state: String {
        if !isSyncing { return "Not paired" }
        switch issue {
        case .refused: return "Not paired"
        case .diverged, .other: return "Sync failed"
        case .offline: return "Offline"
        case nil: return lastSynced == nil ? "Not synced yet" : "Synced"
        }
    }

    /// The row's line: "Synced 3 min ago", "Offline, synced 3 days ago", or the state.
    func status(now: Date = .now) -> String {
        guard isSyncing, issue == .offline || (issue == nil && lastSynced != nil), let lastSynced else { return state }
        let synced = Self.synced(lastSynced, now: now)
        return issue == .offline ? "Offline, \(synced.lowercased())" : synced
    }

    /// Why the device needs the owner, in one line, when the state alone doesn't say.
    var explanation: String? {
        guard isSyncing else { return nil }
        switch issue {
        case .refused: return "\(name) removed \(DeviceWords.thisDevice)."
        case .diverged: return "Both sides hold different edits. Run kura sync repair, then try again."
        case .other: return lastError
        case .offline, nil: return nil
        }
    }

    var tone: StatusDot.Tone {
        guard isSyncing else { return .grey }
        switch issue {
        case .diverged, .other: return .red
        case .refused, .offline: return .grey
        case nil: return lastSynced == nil ? .grey : .green
        }
    }

    enum Action { case pair, tryAgain }

    var action: Action? {
        guard isSyncing else { return .pair }
        switch issue {
        case .refused: return .pair
        case .diverged, .other: return .tryAgain
        case .offline, nil: return nil
        }
    }

    var hasProblem: Bool { action != nil }

    var lastSyncedText: String {
        lastSynced?.formatted(.dateTime.month(.abbreviated).day().hour().minute()) ?? "Never"
    }

    /// What only matters when something is wrong: where the device is and which key it holds.
    var details: [DeviceFact] {
        [DeviceFact(label: "Address", value: address ?? "Unknown"), DeviceFact(label: "Fingerprint", value: short, monospaced: true)]
    }
}

extension DeviceRow.Action {
    var title: String { self == .pair ? "Pair" : "Try Again" }
}

struct DeviceFact: Identifiable {
    let label: String
    let value: String
    var monospaced = false

    var id: String { label }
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
    static let codePrompt = "6-digit code, optional"
    static let phoneNote = "Syncs while Kura is open on it."
    static var pairHint: Text {
        Text("Code: Add Device on a Mac, or `kura sync pair`.")
    }

    static func removeTitle(_ device: DeviceRow?) -> String {
        "Remove \(device?.name ?? "Device")?"
    }
}

/// A fingerprint as `kura` prints it ("a7dd d29a 61bd"), the same everywhere it appears.
struct FingerprintText: View {
    let short: String

    init(_ short: String) {
        self.short = short
    }

    var body: some View {
        Text(short).monospaced().textSelection(.enabled)
    }
}

struct ErrorLabel: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
    }
}

/// Why syncing needs the owner, and the one button that fixes it. Offline is not a problem.
struct DeviceProblem: View {
    let device: DeviceRow
    let pair: () -> Void
    let tryAgain: () -> Void

    init(device: DeviceRow, pair: @escaping () -> Void, tryAgain: @escaping () -> Void) {
        self.device = device
        self.pair = pair
        self.tryAgain = tryAgain
    }

    /// The reason names this device by kind ("this iPhone"), so its name isn't needed.
    init(device: DeviceRow, thisDevice _: String, pair: @escaping () -> Void, tryAgain: @escaping () -> Void) {
        self.init(device: device, pair: pair, tryAgain: tryAgain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let why = device.explanation {
                Text(why).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let action = device.action {
                Button(action.title, action: action == .pair ? pair : tryAgain)
            }
        }
    }
}

/// The row's own words ("Synced 3 min ago", "Offline, synced 3 days ago", "Not paired"), wherever the state shows.
struct DeviceStatus: View {
    let device: DeviceRow

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(spacing: 6) {
                if device.tone != .grey { StatusDot(tone: device.tone) }
                if device.tone == .red {
                    Text(device.status(now: context.date)).foregroundStyle(.red)
                } else {
                    Text(device.status(now: context.date))
                }
            }
        }
    }
}

/// One style for every device and state: the words and the dot say how it is doing.
struct DeviceGlyph: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.title2)
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
    }
}

struct DeviceLine<Accessory: View>: View {
    let device: DeviceRow
    @ViewBuilder let accessory: Accessory

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(spacing: 12) {
                glyph
                titles(device.status(now: context.date))
                Spacer(minLength: 4)
                accessory
            }
        }
    }

    private var glyph: some View {
        DeviceGlyph(symbol: device.symbol)
            .frame(width: RowIcon.side)
            .overlay(alignment: .bottomTrailing) {
                // Only green and red say something; a grey dot would only repeat the words.
                if device.tone != .grey { StatusDot(tone: device.tone).offset(x: 2, y: 2) }
            }
    }

    private func titles(_ status: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(device.name).font(.headline).lineLimit(1)
            Text(status)
                .font(.subheadline)
                .foregroundStyle(device.tone.text)
                .lineLimit(1)
        }
    }
}

/// "Now syncing with Linux box" or "Paired with MacBook Pro": a glass capsule that clears itself.
private struct JoinedNotice: ViewModifier {
    let model: DevicesModel

    func body(content: Content) -> some View {
        #if os(macOS)
        let edge = Alignment.top
        #else
        let edge = Alignment.bottom
        #endif
        return content
            .overlay(alignment: edge) {
                if let joined = model.joined {
                    HStack(spacing: 8) {
                        StatusDot(tone: .green)
                        Text(joined).font(.subheadline)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .capsule)
                    .padding(12)
                    .transition(.opacity)
                }
            }
            .animation(.snappy, value: model.joined)
            .task(id: model.joined) {
                guard let joined = model.joined else { return }
                AccessibilityNotification.Announcement(joined).post()
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { model.dismissJoined() }
            }
    }
}

private struct RemoveConfirmation: ViewModifier {
    @Binding var removing: DeviceRow?
    let model: DevicesModel
    let done: () -> Void
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.confirmationDialog(
            DeviceWords.removeTitle(removing),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { device in
            Button("Remove", role: .destructive) {
                Task { await model.remove(device) }
                done()
            }
            if device.viaTailscale {
                Button("Open Tailscale Admin") { openURL(DeviceWords.adminURL) }
            }
        } message: { device in
            Text(DeviceWords.removeMessage(device))
        }
    }
}

extension View {
    func joinedNotice(_ model: DevicesModel) -> some View { modifier(JoinedNotice(model: model)) }

    func removeConfirmation(
        _ removing: Binding<DeviceRow?>, model: DevicesModel, then done: @escaping () -> Void = {}
    ) -> some View {
        modifier(RemoveConfirmation(removing: removing, model: model, done: done))
    }
}

/// Asks for Add Device, optionally in Enter Code mode with a device's name filled in.
struct AddRequest: Identifiable, Hashable {
    let id = UUID()
    var name: String?
}

#if os(macOS)
struct DeviceInfo: View {
    let device: DeviceRow
    let pairAgain: () -> Void
    let remove: () -> Void
    var tryAgain: () -> Void = {}
    @State private var showingDetails = false

    /// The row's glyph, name and status line, then why it needs you, the one fix, and Details.
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DeviceLine(device: device) { EmptyView() }
            if let why = device.explanation ?? (device.isPhone ? DeviceWords.phoneNote : nil) {
                Text(why).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Details", isExpanded: $showingDetails) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(device.details + [DeviceFact(label: "Last synced", value: device.lastSyncedText)]) { fact in
                        GridRow {
                            Text(fact.label).foregroundStyle(.secondary)
                            if fact.monospaced { FingerprintText(fact.value) } else { Text(fact.value).textSelection(.enabled) }
                        }
                    }
                }
                .padding(.top, 6)
            }
            HStack {
                if let action = device.action {
                    Button(action.title, action: action == .pair ? pairAgain : tryAgain)
                }
                Spacer()
                Button("Remove…", role: .destructive, action: remove)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .frame(width: 280, alignment: .leading)
        // As tall as what it holds, so the popover has no empty half.
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DevicesPane: View {
    @State private var model: DevicesModel
    @State private var removing: DeviceRow?
    @State private var adding: AddRequest?
    private let polling: Bool

    init(model: DevicesModel, polling: Bool = true) {
        _model = State(initialValue: model)
        self.polling = polling
    }

    init(control: SyncControl) {
        self.init(model: DevicesModel(control: control))
    }

    var body: some View {
        Form {
            Section {
                if model.devices.isEmpty {
                    Text("No devices yet").foregroundStyle(.secondary)
                } else {
                    ForEach(model.devices) { device in
                        DeviceRowView(
                            model: model, device: device, remove: { removing = device },
                            askForCode: { adding = AddRequest(name: $0) })
                    }
                }
                if let message = model.error {
                    ErrorLabel(message: message).font(.footnote)
                }
            } header: {
                // The window already says Devices; the header row only holds the page's action.
                HStack {
                    Spacer()
                    Button("Add Device…") { adding = AddRequest() }
                }
            }

            Section {
                LabeledContent("Name", value: model.thisDevice?.name ?? "This Mac")
                LabeledContent("Fingerprint") { FingerprintText(model.thisDevice?.short ?? "") }
            } header: {
                SectionTitle("This Mac")
            }
        }
        .formStyle(.grouped)
        .buttonStyle(.bordered)
        .joinedNotice(model)
        .task {
            guard polling else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .sheet(item: $adding) { PairingCodeSheet(model: model, enterCodeFor: $0.name) }
        .removeConfirmation($removing, model: model)
    }
}

private struct DeviceRowView: View {
    let model: DevicesModel
    let device: DeviceRow
    let remove: () -> Void
    let askForCode: (String) -> Void
    @State private var showingInfo = false
    @State private var working = false

    var body: some View {
        DeviceLine(device: device) {
            if working { ProgressView().controlSize(.small) }
            if let action = device.action {
                Button(action.title) { run(action) }.disabled(working)
            }
        }
        // The whole row opens its details; the Pair or Try Again button keeps its own click.
        .contentShape(.rect)
        .onTapGesture { showingInfo = true }
        .popover(isPresented: $showingInfo, arrowEdge: .trailing) {
            DeviceInfo(
                device: device,
                pairAgain: {
                    showingInfo = false
                    run(.pair)
                },
                remove: {
                    showingInfo = false
                    remove()
                },
                tryAgain: {
                    showingInfo = false
                    run(.tryAgain)
                })
        }
        .help(device.lastError ?? "Click for details")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Details") { showingInfo = true }
    }

    private func run(_ action: DeviceRow.Action) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            switch action {
            case .pair: if await model.pairKnown(device.name) { askForCode(device.name) }
            case .tryAgain: await model.syncNow()
            }
        }
    }
}
#endif
