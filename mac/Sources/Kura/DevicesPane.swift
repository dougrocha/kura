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
    @ObservationIgnored private var rows: [DeviceRow] = []
    private let refreshes: Bool
    private let labels: DeviceLabels

    init(control: SyncControl, thisDevice: ThisDevice? = nil, devices: [DeviceRow] = [], nearby: [NearbyDevice] = [],
         refreshes: Bool = true, labels: DeviceLabels = DeviceLabels()) {
        self.control = control
        self.refreshes = refreshes
        self.labels = labels
        self.thisDevice = thisDevice
        self.nearby = nearby
        rows = devices
        self.devices = labelled(devices)
    }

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
            labels.remove(device.fingerprint)
        } catch {
            self.error = error.localizedDescription
        }
        await refresh()
    }

    func pairOverTailscale(_ address: String) async throws {
        _ = try await control.pairOverTailscale(address: address)
        await paired(address, at: address)
    }

    func pair(_ address: String, code: String, label: DeviceLabel = DeviceLabel()) async throws {
        let target = codeAddress(for: address)
        let them = try await control.pair(address: target, code: code.filter(\.isNumber))
        labels.applyPartial(label, for: them.fingerprint)
        await paired(address, at: target)
    }

    func pairKnown(_ device: DeviceRow) async -> Bool {
        if SampleDevices.enabled { return true }
        do {
            _ = try await control.pairOverTailscale(fingerprint: device.fingerprint)
            await refresh()
            return false
        } catch let error as KuraError where error.needsCode {
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func pairAgain(_ device: DeviceRow, code: String) async throws {
        _ = try await control.pair(fingerprint: device.fingerprint, code: code.filter(\.isNumber))
        await refresh()
    }

    private func paired(_ name: String, at target: String) async {
        nearby.removeAll { $0.address == target || $0.name == name }
        let before = Set(devices.map(\.fingerprint))
        await refresh()
        if joined == nil, let new = devices.first(where: { !before.contains($0.fingerprint) }) {
            joined = "Paired with \(new.title)"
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
        self.rows = rows
        devices = labelled(rows)
    }

    nonisolated static func joined(_ rows: [DeviceRow], since known: Set<String>) -> [DeviceRow] {
        rows.filter { $0.viaTailscale && !$0.viaCode && !known.contains($0.fingerprint) }
    }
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

    var lastSyncedText: String {
        lastSynced?.formatted(.dateTime.month(.abbreviated).day().hour().minute()) ?? "Never"
    }

    var details: [DeviceFact] {
        [DeviceFact(label: "Address", value: address ?? "Unknown"), DeviceFact(label: "Fingerprint", value: short, monospaced: true)]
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
        case pair, tryAgain

        var title: String { self == .pair ? "Pair" : "Try Again" }
    }

    func words(now: Date = .now) -> String {
        switch self {
        case .synced(let date): DeviceRow.synced(date, now: now)
        case .neverSynced: "Not synced yet"
        case .offline(let date): date.map { "Offline, \(DeviceRow.synced($0, now: now).lowercased())" } ?? "Offline"
        case .unpaired: "Not paired"
        case .refused: "Removed \(DeviceWords.thisDevice)"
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
        case .unpaired, .refused: .pair
        case .diverged, .failed: .tryAgain
        case .synced, .neverSynced, .offline: nil
        }
    }

    var explanation: String? {
        switch self {
        case .refused: "Pair again to resume syncing."
        case .diverged: "Both sides hold different edits. Run kura sync repair, then try again."
        case .failed(let message): message
        case .synced, .neverSynced, .offline, .unpaired: nil
        }
    }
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
    static let codeRequiredPrompt = "6-digit code"
    static let phoneNote = "Syncs while Kura is open on it."
    static var pairHint: Text {
        Text("Code: Add Device on a Mac, or `kura sync pair`.")
    }

    static func removeTitle(_ device: DeviceRow?) -> String {
        "Remove \(device?.title ?? "Device")?"
    }
}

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

struct DeviceProblem: View {
    let device: DeviceRow
    let pair: () -> Void
    let tryAgain: () -> Void

    init(device: DeviceRow, pair: @escaping () -> Void, tryAgain: @escaping () -> Void) {
        self.device = device
        self.pair = pair
        self.tryAgain = tryAgain
    }

    init(device: DeviceRow, thisDevice _: String, pair: @escaping () -> Void, tryAgain: @escaping () -> Void) {
        self.init(device: device, pair: pair, tryAgain: tryAgain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let why = device.state.explanation {
                Text(why).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let action = device.state.action {
                Button(action.title, action: action == .pair ? pair : tryAgain)
            }
        }
    }
}

struct DeviceStatus: View {
    let device: DeviceRow

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(spacing: 6) {
                if device.state.tone != .grey { StatusDot(tone: device.state.tone) }
                if device.state.tone == .red {
                    Text(device.state.words(now: context.date)).foregroundStyle(.red)
                } else {
                    Text(device.state.words(now: context.date))
                }
            }
        }
    }
}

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
                titles(device.state.words(now: context.date))
                Spacer(minLength: 4)
                accessory
            }
        }
    }

    private var glyph: some View {
        DeviceGlyph(symbol: device.symbol)
            .frame(width: RowIcon.side)
            .overlay(alignment: .bottomTrailing) {
                if device.state.tone != .grey { StatusDot(tone: device.state.tone).offset(x: 2, y: 2) }
            }
    }

    private func titles(_ status: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(device.title).font(.headline).lineLimit(1)
            Text(status)
                .font(.subheadline)
                .foregroundStyle(device.state.tone.text)
                .lineLimit(1)
        }
    }
}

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

struct AddRequest: Identifiable {
    let id = UUID()
    var device: DeviceRow?
}

#if os(macOS)
struct DeviceInfo: View {
    let device: DeviceRow
    let pairAgain: () -> Void
    let remove: () -> Void
    var tryAgain: () -> Void = {}
    @State private var showingDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DeviceLine(device: device) { EmptyView() }
            if let why = device.state.explanation ?? (device.isPhone ? DeviceWords.phoneNote : nil) {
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
                if let action = device.state.action {
                    Button(action.title, action: action == .pair ? pairAgain : tryAgain)
                }
                Spacer()
                Button(action: remove) { Text("Remove…").foregroundStyle(.red) }
            }
            .buttonStyle(.bordered)
            .padding(.top, -4)
        }
        .padding(16)
        .frame(width: 280, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DevicesPane: View {
    @State private var model: DevicesModel
    @State private var removing: DeviceRow?
    @State private var adding: AddRequest?

    init(model: DevicesModel) {
        _model = State(initialValue: model)
    }

    init(control: SyncControl) {
        self.init(model: DevicesModel.forApp(control: control))
    }

    var body: some View {
        Form {
            Section {
                if model.devices.isEmpty {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No devices yet").font(.headline)
                            Text("Pair your iPhone or another Mac to sync pictures.").foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Button("Add Device…") { adding = AddRequest() }
                    }
                } else {
                    ForEach(model.devices) { device in
                        DeviceRowView(
                            model: model, device: device, remove: { removing = device },
                            askForCode: { adding = AddRequest(device: $0) })
                    }
                }
                if let message = model.error {
                    ErrorLabel(message: message).font(.footnote)
                }
            } header: {
                if !model.devices.isEmpty {
                    HStack {
                        Spacer()
                        Button("Add Device…") { adding = AddRequest() }
                    }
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
        .task { await model.keepRefreshing() }
        .sheet(item: $adding) { PairingCodeSheet(model: model, enterCodeFor: $0.device) }
        .removeConfirmation($removing, model: model)
    }
}

private struct DeviceRowView: View {
    let model: DevicesModel
    let device: DeviceRow
    let remove: () -> Void
    let askForCode: (DeviceRow) -> Void
    @State private var showingInfo = false
    @State private var working = false

    var body: some View {
        DeviceLine(device: device) {
            if working { ProgressView().controlSize(.small) }
            if let action = device.state.action {
                Button(action.title) { run(action) }.disabled(working)
            }
            Button { showingInfo = true } label: {
                Image(systemName: "info.circle").imageScale(.large)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Details")
        }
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

    private func run(_ action: DeviceState.Action) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            switch action {
            case .pair: if await model.pairKnown(device) { askForCode(device) }
            case .tryAgain: await model.syncNow()
            }
        }
    }
}
#endif
