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

    private func paired(_ name: String, at target: String) async {
        nearby.removeAll { $0.address == target || $0.name == name }
        await refresh()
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

    func status(now: Date = .now) -> String {
        if !isSyncing { return "Not paired" }
        switch issue {
        case .refused: return "Pair again"
        case .diverged: return "Needs repair"
        case .other: return "Sync failed"
        case .offline, nil: return lastSynced.map { Self.synced($0, now: now) } ?? "Not synced yet"
        }
    }

    var lastSyncedLine: String {
        guard let lastSynced else { return "Not synced yet" }
        let day = lastSynced.formatted(.dateTime.month(.abbreviated).day())
        return "Last synced \(day) at \(lastSynced.formatted(date: .omitted, time: .shortened))"
    }

    var facts: [DeviceFact] {
        [
            DeviceFact(label: "Address", value: address ?? "Unknown"),
            DeviceFact(
                label: "Last Sync", value: lastSynced?.formatted(date: .abbreviated, time: .standard) ?? "Never"),
            DeviceFact(label: "Fingerprint", value: short, monospaced: true),
        ]
    }
}

struct DeviceFact: Identifiable {
    let label: String
    let value: String
    var monospaced = false

    var id: String { label }
}

enum DeviceWords {
    static let removeButton = "Remove Device…"
    static func removeMessage(_ device: DeviceRow) -> String {
        let stops = "Stops syncing with this device until you pair again."
        guard device.viaTailscale else { return stops }
        return stops + " Your other devices still trust it over Tailscale: remove it from Tailscale too, at login.tailscale.com/admin/machines."
    }
    static let emptyTitle = "No Devices"
    static let emptyMessage = "Pair a phone or computer."
    static let phoneNote = "iPhone syncs while Kura is open on it."
    static let repairHint = "Run `kura sync repair` on a Mac or Linux device to fix it."
    static var pairHint: Text { Text("Mac: Settings › Devices › Add Device. Linux: `kura sync pair`.") }

    static func removeTitle(_ device: DeviceRow?) -> String {
        "Remove \(device?.name ?? "Device")?"
    }
}

struct ErrorLabel: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
    }
}

/// Why syncing needs the owner, and what to do. Offline is not a problem.
struct DeviceProblem: View {
    let device: DeviceRow
    let thisDevice: String
    let pairAgain: () -> Void

    var body: some View {
        switch device.issue {
        case .refused:
            VStack(alignment: .leading, spacing: 8) {
                Text("This device doesn't trust \(thisDevice) anymore. Pair again.")
                Button("Pair Again", action: pairAgain)
            }
        case .diverged:
            Text("\(device.name) and \(thisDevice) hold different edits from the same device. \(DeviceWords.repairHint)")
        case .other:
            VStack(alignment: .leading, spacing: 4) {
                Text("Sync failed")
                if let error = device.lastError {
                    Text(error).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        case .offline, nil:
            EmptyView()
        }
    }
}

struct DeviceGlyph: View {
    let symbol: String
    var dimmed = false

    var body: some View {
        Image(systemName: symbol)
            .font(.title2)
            .foregroundStyle(dimmed ? .secondary : .primary)
            .accessibilityHidden(true)
    }
}

struct DeviceLine<Accessory: View>: View {
    let device: DeviceRow
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 8) {
            RowLabel(title: device.name, subtitle: device.address, prominent: true) {
                DeviceGlyph(symbol: device.symbol, dimmed: !device.isSyncing)
            }
            Spacer(minLength: 4)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(device.status(now: context.date))
                    .font(.subheadline)
                    .foregroundStyle(device.needsAction ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .fixedSize()
            }
            accessory
        }
    }
}

struct InfoButton: View {
    let action: () -> Void

    var body: some View {
        Button("Details", systemImage: "info.circle", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .imageScale(.large)
            .help("Details")
    }
}

#if os(macOS)
struct DeviceInfo: View {
    let device: DeviceRow
    let thisDevice: String
    let pairAgain: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(device.name, systemImage: device.symbol).font(.headline)
            Text(device.lastSyncedLine).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(device.facts) { fact in
                    GridRow {
                        Text(fact.label).foregroundStyle(.secondary)
                        Text(fact.value).monospaced(fact.monospaced).textSelection(.enabled)
                    }
                }
            }
            if device.needsAction {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Problem").font(.subheadline).foregroundStyle(.secondary)
                    DeviceProblem(device: device, thisDevice: thisDevice, pairAgain: pairAgain)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if device.isPhone {
                Text(DeviceWords.phoneNote).font(.footnote).foregroundStyle(.secondary)
            }
            Button(DeviceWords.removeButton, role: .destructive, action: remove)
        }
        .padding(16)
        .frame(width: 280, alignment: .leading)
    }
}

struct DevicesPane: View {
    @State private var model: DevicesModel
    @State private var removing: DeviceRow?
    @State private var adding = false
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
            Section("This Mac") {
                RowLabel(
                    title: model.thisDevice?.name ?? "This Mac",
                    subtitle: model.thisDevice?.tailscale.account?.address,
                    prominent: true
                ) {
                    DeviceGlyph(symbol: model.thisDevice.map { DeviceRow.symbol(for: $0.name) } ?? "laptopcomputer")
                }
            }

            if let message = model.error {
                Section { ErrorLabel(message: message) }
            }

            if let joined = model.joined {
                Section {
                    HStack {
                        Label(joined, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") { model.dismissJoined() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Dismiss")
                    }
                }
            }

            if model.devices.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label(DeviceWords.emptyTitle, systemImage: "laptopcomputer.and.iphone")
                    } description: {
                        Text(DeviceWords.emptyMessage)
                    } actions: {
                        addButton
                    }
                }
            } else {
                Section {
                    ForEach(model.devices) { device in
                        DeviceRowView(model: model, device: device) { removing = device }
                    }
                } header: {
                    Text("Devices")
                } footer: {
                    HStack {
                        Spacer()
                        addButton
                    }
                }
            }

            TailscaleSection(model: model)
        }
        .formStyle(.grouped)
        .task {
            guard polling else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .sheet(isPresented: $adding) { PairingCodeSheet(model: model) }
        .confirmationDialog(
            DeviceWords.removeTitle(removing),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { device in
            Button("Remove", role: .destructive) { Task { await model.remove(device) } }
        } message: { device in
            Text(DeviceWords.removeMessage(device))
        }
    }

    private var addButton: some View {
        Button("Add Device…") { adding = true }
            .buttonStyle(.borderedProminent)
    }
}

private struct DeviceRowView: View {
    let model: DevicesModel
    let device: DeviceRow
    let remove: () -> Void
    @State private var showingInfo = false
    @State private var asking = false
    @State private var code = ""
    @State private var working = false
    @State private var failure: String?

    private var ready: Bool { code.filter(\.isNumber).count == 6 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeviceLine(device: device) {
                if working { ProgressView().controlSize(.small) }
                if !device.isSyncing {
                    Button("Pair", action: pairAgain).disabled(working || asking)
                }
                InfoButton { showingInfo = true }
                    .popover(isPresented: $showingInfo, arrowEdge: .trailing) {
                        DeviceInfo(
                            device: device, thisDevice: model.thisDevice?.name ?? "this Mac",
                            pairAgain: {
                                showingInfo = false
                                pairAgain()
                            },
                            remove: {
                                showingInfo = false
                                remove()
                            })
                    }
            }
            .help(device.lastError ?? "")
            if asking {
                HStack {
                    TextField("Code", text: $code, prompt: Text("6-digit code from \(device.name)"))
                        .monospaced()
                        .textFieldStyle(.roundedBorder)
                        .disabled(working)
                        .onSubmit { if ready { pair(code: code) } }
                    Button("Cancel") {
                        asking = false
                        code = ""
                        failure = nil
                    }
                    Button("Pair") { pair(code: code) }
                        .disabled(!ready || working)
                }
            }
            if let failure {
                ErrorLabel(message: failure)
            }
        }
    }

    private func pairAgain() {
        attempt({ try await model.pairOverTailscale(device.name) }, ifCodeNeeded: { asking = true })
    }

    private func pair(code: String) {
        attempt({ try await model.pair(device.name, code: code) })
    }

    private func attempt(
        _ pairing: @escaping () async throws -> Void, ifCodeNeeded: (() -> Void)? = nil
    ) {
        guard !working else { return }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                try await pairing()
                asking = false
            } catch let error as KuraError where error.needsCode && ifCodeNeeded != nil {
                ifCodeNeeded?()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
#endif
