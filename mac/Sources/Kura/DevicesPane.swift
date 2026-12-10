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
    var symbol: String {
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

    var pairedBy: String {
        switch (viaTailscale, viaCode) {
        case (true, true): "Tailscale and code"
        case (true, false): "Tailscale"
        case (false, true): "Code"
        case (false, false): "Not paired"
        }
    }
}

struct ErrorLabel: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
    }
}

struct DeviceInfo: View {
    let device: DeviceRow
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(device.name, systemImage: device.symbol).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Address").foregroundStyle(.secondary)
                    Text(device.address ?? "Not known yet").monospaced().textSelection(.enabled)
                }
                GridRow {
                    Text("Fingerprint").foregroundStyle(.secondary)
                    Text(device.short).monospaced().textSelection(.enabled)
                }
                GridRow {
                    Text("Paired by").foregroundStyle(.secondary)
                    Text(device.pairedBy)
                }
            }
            .font(.callout)
            if let error = device.lastError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Remove…", role: .destructive, action: remove)
        }
        .padding(16)
        .frame(width: 280, alignment: .leading)
    }
}

#if os(macOS)
struct DevicesPane: View {
    @State private var model: DevicesModel
    @State private var removing: DeviceRow?
    @State private var adding = false
    @State private var enteringCode = false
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
                HStack(spacing: 10) {
                    Image(systemName: "laptopcomputer")
                        .font(.title2)
                        .frame(width: 32)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.thisDevice?.name ?? "This Mac").font(.headline)
                        Text(model.thisDevice.map { $0.tailscale.account?.address ?? $0.short } ?? "Loading…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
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

            Section {
                if model.devices.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No devices yet")
                        Text("Add your iPhone or another computer.").font(.callout).foregroundStyle(.secondary)
                    }
                }
                ForEach(model.devices) { device in
                    DeviceRowView(model: model, device: device) { removing = device }
                }
            } header: {
                Text("Devices")
            } footer: {
                HStack {
                    if model.isSyncing { ProgressView().controlSize(.small) }
                    Spacer()
                    if model.devices.contains(where: \.isSyncing) {
                        Button("Sync Now") { Task { await model.syncNow() } }
                            .disabled(model.isSyncing)
                    }
                    Button("Enter Code…") { enteringCode = true }
                    Button("Add Device…") { adding = true }
                        .buttonStyle(.borderedProminent)
                }
            }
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
        .sheet(isPresented: $enteringCode) { EnterCodeSheet(model: model) }
        .confirmationDialog(
            "Remove \(removing?.name ?? "this device")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { device in
            Button("Remove", role: .destructive) { Task { await model.remove(device) } }
        } message: { _ in
            Text("It stops syncing with this Mac until you pair the two again.")
        }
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
            HStack(spacing: 10) {
                Image(systemName: device.symbol)
                    .font(.title2)
                    .foregroundStyle(device.isSyncing ? .primary : .secondary)
                    .frame(width: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).font(.headline).lineLimit(1)
                    if let address = device.address {
                        Text(address)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    Text(device.status(now: context.date))
                        .foregroundStyle(device.isFailing ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .help(device.lastError ?? "")
                }
                if !device.isSyncing {
                    Button("Pair", action: pairAgain).disabled(working || asking)
                }
                Button("Details", systemImage: "info.circle") { showingInfo = true }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Details")
                    .popover(isPresented: $showingInfo, arrowEdge: .trailing) {
                        DeviceInfo(device: device) {
                            showingInfo = false
                            remove()
                        }
                    }
            }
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
        .padding(.vertical, 2)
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

private struct EnterCodeSheet: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var working = false
    @State private var failure: String?
    @FocusState private var focus: Field?

    private enum Field { case address, code }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }
    private var digits: String { code.filter(\.isNumber) }
    private var ready: Bool { !target.isEmpty && (digits.isEmpty || digits.count == 6) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enter Code").font(.headline)
            TextField("Address", text: $address, prompt: Text("arsene or 192.168.1.5:7879"))
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .address)
                .disabled(working)
                .onSubmit(pair)
                .onChange(of: address) {
                    if let link = PairLink(target) {
                        address = link.address
                        code = link.code
                    }
                }
            TextField("Code", text: $code, prompt: Text("6-digit code"))
                .font(.title3.monospaced())
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .code)
                .disabled(working)
                .onSubmit(pair)
            Text("Shown under Add Device on a Mac, or by `kura sync pair` on Linux.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure {
                ErrorLabel(message: failure)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Pair", action: pair)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready || working)
            }
        }
        .padding(20)
        .frame(width: 340)
        .onAppear { focus = .address }
    }

    private func pair() {
        guard ready, !working else { return }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                if digits.isEmpty {
                    try await model.pairOverTailscale(target)
                } else {
                    try await model.pair(target, code: digits)
                }
                dismiss()
            } catch let error as KuraError where error.needsCode && digits.isEmpty {
                failure = "\(target) needs a code."
                focus = .code
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
#endif
