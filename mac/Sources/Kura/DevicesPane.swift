import SwiftUI

/// The Devices settings pane: this Mac's sync identity and every device it
/// syncs with, the ones you removed, and a way to add another.
struct DevicesDetail: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        switch library.sync {
        case .control(let socket):
            DevicesPane(control: SyncControl(socket: socket)).id(socket)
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

@MainActor
@Observable
final class DevicesModel {
    let control: SyncControl
    private(set) var thisDevice: SyncDevice?
    private(set) var devices: [DeviceRow] = []
    private(set) var nearby: [NearbyDevice] = []
    private(set) var isBrowsing = false
    private(set) var isSyncing = false
    private(set) var error: String?
    /// "Now syncing with X (Tailscale)", until it is dismissed.
    private(set) var joined: String?
    /// The fingerprints of the last list, or nil before there was one.
    @ObservationIgnored private var known: Set<String>?

    init(control: SyncControl, thisDevice: SyncDevice? = nil, devices: [DeviceRow] = [], nearby: [NearbyDevice] = []) {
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

    /// Removes a device and keeps it out.
    func remove(_ device: DeviceRow) async {
        do {
            try await control.remove(device.fingerprint)
        } catch {
            self.error = error.localizedDescription
        }
        async let refreshed: Void = refresh()
        async let browsed: Void = browse()
        _ = await (refreshed, browsed)
    }

    /// Pairs with `address`, a name or an address. Without a `code` that is for a
    /// device of yours on Tailscale, and it throws `code_needed` for any other.
    /// With one, a name is dialed where it was found nearby.
    func pair(_ address: String, code: String? = nil) async throws {
        let digits = code?.filter(\.isNumber) ?? ""
        let target = digits.isEmpty ? address : codeAddress(for: address)
        _ = try await control.pair(address: target, code: digits.isEmpty ? nil : digits)
        nearby.removeAll { $0.address == target || $0.name == address }
        await refresh()
    }

    /// Where to dial `text` with a code: the nearby device of that name, else `text`.
    private func codeAddress(for text: String) -> String {
        nearby.first { $0.name.caseInsensitiveCompare(text) == .orderedSame }?.address ?? text
    }

    func dismissJoined() {
        joined = nil
    }

    private func apply(_ rows: [DeviceRow]) {
        if let known {
            let new = Self.joined(rows, since: known).map(\.name)
            if !new.isEmpty { joined = "Now syncing with \(new.formatted(.list(type: .and))) (Tailscale)" }
        }
        known = Set(rows.map(\.fingerprint))
        devices = rows
    }

    /// The rows that weren't in `known` and sync only because Tailscale vouches for them.
    nonisolated static func joined(_ rows: [DeviceRow], since known: Set<String>) -> [DeviceRow] {
        rows.filter { $0.viaTailscale && !$0.viaCode && !known.contains($0.fingerprint) }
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
            Section {
                HStack(spacing: 12) {
                    SettingsIcon(symbol: "laptopcomputer", color: .green, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("This Mac").font(.headline)
                        if let device = model.thisDevice {
                            Text("\(device.name)  \(device.short)")
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        } else {
                            Text("Loading…").foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }

            if let message = model.error {
                Section { ErrorLabel(message: message) }
            }

            if let joined = model.joined {
                Section {
                    HStack {
                        Label(joined, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Spacer()
                        Button {
                            model.dismissJoined()
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.borderless)
                        .help("Dismiss")
                    }
                }
            }

            Section {
                if model.devices.isEmpty {
                    Text("No other devices yet").foregroundStyle(.secondary)
                }
                ForEach(model.devices) { device in
                    DeviceRowView(model: model, device: device) { removing = device }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button("Sync Now") { Task { await model.syncNow() } }
                            .disabled(!model.devices.contains(where: \.isSyncing) || model.isSyncing)
                        Button("Add Device…") { adding = true }
                        if model.isSyncing { ProgressView().controlSize(.small) }
                    }
                    Text("Devices signed in to your Tailscale appear here and sync on their own.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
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
        .task { if polling { await model.browse() } }
        .sheet(isPresented: $adding) {
            AddDeviceSheet(model: model)
        }
        .confirmationDialog(
            "Remove \(removing?.name ?? "this device")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { device in
            Button("Remove", role: .destructive) { Task { await model.remove(device) } }
        } message: { device in
            Text("\(device.name) and this Mac stop syncing, even over Tailscale. You can bring it back with Sync Again.")
        }
    }
}

/// A red warning line, for something that went wrong.
struct ErrorLabel: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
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
            HStack(spacing: 12) {
                SettingsIcon(symbol: "laptopcomputer", color: device.isSyncing ? .green : .gray, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name)
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        Text(device.subtitle(now: context.date))
                            .font(.callout)
                            .foregroundStyle(device.isFailing ? AnyShapeStyle(.red.secondary) : AnyShapeStyle(.secondary))
                            .lineLimit(2)
                            .help(device.lastError ?? "")
                    }
                }
                Spacer()
                if device.isSyncing {
                    Button {
                        showingInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("About This Device")
                    .popover(isPresented: $showingInfo, arrowEdge: .trailing) {
                        DeviceInfo(device: device) {
                            showingInfo = false
                            remove()
                        }
                    }
                } else {
                    if working { ProgressView().controlSize(.small) }
                    Button("Sync Again") { syncAgain(code: nil) }
                        .disabled(working || asking)
                }
            }
            if asking {
                HStack {
                    TextField("6-digit code", text: $code)
                        .font(.system(.body, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                        .disabled(working)
                        .onSubmit { syncAgain(code: code) }
                    Button("Pair") { syncAgain(code: code) }
                        .disabled(!ready || working)
                    Button("Cancel") {
                        asking = false
                        code = ""
                        failure = nil
                    }
                }
                Text("\(device.name) isn't signed in to your Tailscale. Type the code it shows under Pair… in its Server settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let failure {
                ErrorLabel(message: failure)
            }
        }
        .padding(.vertical, 2)
    }

    private func syncAgain(code: String?) {
        guard !working else { return }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                try await model.pair(device.name, code: code)
                asking = false
            } catch let error as KuraError where error.needsCode && code == nil {
                asking = true
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

/// What the ⓘ button shows: how a device is trusted, where it is, and Remove….
struct DeviceInfo: View {
    let device: DeviceRow
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(device.name).font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                if device.viaTailscale {
                    Label("Signed in to Tailscale as you", systemImage: "checkmark.shield")
                }
                if device.viaCode {
                    Label("Paired with a code", systemImage: "number")
                }
            }
            Divider()
            LabeledContent("Address") {
                Text(device.address ?? "Not known yet").font(.callout.monospaced()).textSelection(.enabled)
            }
            LabeledContent("Fingerprint") {
                Text(device.short).font(.callout.monospaced()).textSelection(.enabled)
            }
            Divider()
            Button("Remove…", role: .destructive, action: remove)
        }
        .padding(16)
        .frame(width: 280)
    }
}

private struct AddDeviceSheet: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var needsCode = false
    @State private var working = false
    @State private var failure: String?
    @FocusState private var focus: Field?

    private enum Field { case address, code }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }
    private var ready: Bool { !target.isEmpty && (!needsCode || code.filter(\.isNumber).count == 6) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Device").font(.headline)
            Text("Devices signed in to your Tailscale sync on their own. Add one that isn't, or one you removed.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text("Nearby").font(.subheadline.weight(.semibold))
                Spacer()
                if model.isBrowsing { ProgressView().controlSize(.small) }
                Button {
                    Task { await model.browse() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(model.isBrowsing)
                .help("Look Again")
            }
            List {
                if model.nearby.isEmpty {
                    Text(model.isBrowsing ? "Looking…" : "No other devices found").foregroundStyle(.secondary)
                }
                ForEach(model.nearby) { device in
                    Button {
                        address = device.name
                    } label: {
                        HStack {
                            Text(device.name)
                            Text(device.short).font(.callout.monospaced()).foregroundStyle(.secondary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.bordered)
            .frame(height: 100)

            TextField("Address or name", text: $address, prompt: Text("arsene or 192.168.1.5:7879"))
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .address)
                .disabled(working)
                .onSubmit(add)
                .onChange(of: address) { needsCode = false }

            if needsCode {
                TextField("Code", text: $code, prompt: Text("6-digit code"))
                    .font(.system(size: 20, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .code)
                    .disabled(working)
                    .onSubmit(add)
                Text("\(target) isn't signed in to your Tailscale. Type the code it shows under Pair… in its Server settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failure {
                ErrorLabel(message: failure)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready || working)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { focus = .address }
        .task { await model.browse() }
    }

    private func add() {
        guard ready, !working else { return }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                try await model.pair(target, code: needsCode ? code : nil)
                dismiss()
            } catch let error as KuraError where error.needsCode && !needsCode {
                needsCode = true
                focus = .code
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
