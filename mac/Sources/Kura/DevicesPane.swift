import SwiftUI

#if os(macOS)
struct DevicesDetail: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        switch library.sync {
        case .control(let socket):
            DevicesPane(control: SyncControl(address: socket)).id(socket)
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

    @MainActor func status(now: Date = .now) -> String {
        if !isSyncing { return "Not paired" }
        if isFailing { return "Can't reach" }
        return lastSynced.map { Self.synced($0, now: now) } ?? "Not synced yet"
    }

    /// What a device's details show, in order, on both apps.
    @MainActor func facts(now: Date = .now) -> [DeviceFact] {
        let lastSync = lastSynced.map { Self.ago($0, now: now) }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return [
            DeviceFact(label: "Address", value: address ?? "Unknown"),
            DeviceFact(label: "Last Sync", value: lastSync ?? "Never"),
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
    static let removeMessage = "Stops syncing until you pair again."
    static let emptyTitle = "No Devices"
    static let emptyMessage = "Pair a phone or computer."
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

/// One device in the Devices list: glyph, name, address, status, then the platform's details button.
struct DeviceLine<Accessory: View>: View {
    let device: DeviceRow
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 8) {
            RowLabel(title: device.name, subtitle: device.address, prominent: true) {
                DeviceGlyph(symbol: device.symbol, dimmed: !device.isSyncing)
            }
            Spacer(minLength: 4)
            TimelineView(.periodic(from: .now, by: 15)) { context in
                Text(device.status(now: context.date))
                    .font(.subheadline)
                    .foregroundStyle(device.isFailing ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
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
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(device.name, systemImage: device.symbol).font(.headline)
            TimelineView(.periodic(from: .now, by: 15)) { context in
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(device.facts(now: context.date)) { fact in
                        GridRow {
                            Text(fact.label).foregroundStyle(.secondary)
                            Text(fact.value).monospaced(fact.monospaced).textSelection(.enabled)
                        }
                    }
                }
            }
            if let error = device.lastError {
                Text(error)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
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
        } message: { _ in
            Text(DeviceWords.removeMessage)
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
                        DeviceInfo(device: device) {
                            showingInfo = false
                            remove()
                        }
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
