import SwiftUI

/// The Devices settings pane: this Mac's sync identity, the devices paired
/// with it, and the ones nearby that aren't yet.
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
    private(set) var paired: [PairedDevice] = []
    private(set) var nearby: [NearbyDevice] = []
    private(set) var isBrowsing = false
    private(set) var hasBrowsed = false
    private(set) var isSyncing = false
    private(set) var error: String?

    init(control: SyncControl) {
        self.control = control
    }

    func refresh() async {
        do {
            if thisDevice == nil { thisDevice = try await control.device() }
            paired = try await control.devices()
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
            hasBrowsed = true
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func syncNow() async {
        isSyncing = true
        defer { isSyncing = false }
        do {
            try await control.syncNow()
            // The round runs on its own; give it a moment before reading the result.
            try await Task.sleep(for: .seconds(2))
            await refresh()
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func unpair(_ device: PairedDevice) async {
        do {
            try await control.unpair(device.fingerprint)
        } catch let failure as SyncControlError where failure.status == 404 {
            // Already gone; the refresh below shows that.
        } catch {
            self.error = error.localizedDescription
        }
        await refresh()
        await browse()
    }

    func pair(_ device: NearbyDevice, code: String) async throws {
        let digits = code.filter(\.isNumber)
        _ = try await control.pair(address: device.address, code: digits)
        nearby.removeAll { $0.fingerprint == device.fingerprint }
        await refresh()
    }

    func pairing() async throws -> PairingCode {
        try await control.pairing()
    }
}

private struct DevicesPane: View {
    @State private var model: DevicesModel
    @State private var pairing: NearbyDevice?
    @State private var showingCode = false
    @State private var unpairing: PairedDevice?

    init(control: SyncControl) {
        _model = State(initialValue: DevicesModel(control: control))
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    SettingsIcon(symbol: "laptopcomputer.and.iphone", color: .green, size: 40)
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
                    Button("Sync Now") { Task { await model.syncNow() } }
                        .disabled(model.paired.isEmpty || model.isSyncing)
                }
                .padding(.vertical, 4)
            }

            if let message = model.error {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }

            Section("Paired") {
                if model.paired.isEmpty {
                    Text("No paired devices").foregroundStyle(.secondary)
                }
                ForEach(model.paired) { device in
                    PairedRow(device: device) { unpairing = device }
                }
            }

            Section {
                if model.nearby.isEmpty {
                    Text(model.isBrowsing ? "Looking…" : "No other devices found")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.nearby) { device in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                            Text(device.short).font(.callout.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Pair…") { pairing = device }
                    }
                }
            } header: {
                HStack {
                    Text("Nearby")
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
            } footer: {
                Text("Devices on this Wi-Fi that run Kura. Pair one with the 6-digit code it shows.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                LabeledContent {
                    Button("Show a Code…") { showingCode = true }
                } label: {
                    Text("Show a Code")
                    Text("Type it on another device to pair it with this Mac.")
                }
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .task { await model.browse() }
        .sheet(item: $pairing) { device in
            PairSheet(model: model, device: device)
        }
        .sheet(isPresented: $showingCode) {
            CodeSheet(model: model)
        }
        .confirmationDialog(
            "Unpair \(unpairing?.name ?? "this device")?",
            isPresented: Binding(get: { unpairing != nil }, set: { if !$0 { unpairing = nil } }),
            presenting: unpairing
        ) { device in
            Button("Unpair", role: .destructive) { Task { await model.unpair(device) } }
        } message: { device in
            Text("\(device.name) and this Mac stop syncing. You can pair them again with a code.")
        }
    }
}

private struct PairedRow: View {
    let device: PairedDevice
    let unpair: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                Text(device.short).font(.callout.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            detail
            Button("Unpair", action: unpair)
        }
    }

    @ViewBuilder private var detail: some View {
        if let error = device.lastError {
            Text(error)
                .font(.callout)
                .foregroundStyle(.red.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
                .help(error)
        } else if let date = device.syncedAt {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                Text(PairedDevice.synced(date, now: context.date))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Not synced yet").font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct PairSheet: View {
    let model: DevicesModel
    let device: NearbyDevice
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var working = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    private var ready: Bool { code.filter(\.isNumber).count == 6 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair with \(device.name)").font(.headline)
            Text("Type the 6-digit code shown on \(device.name). In Kura there, choose Show a Code.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Code", text: $code)
                .font(.system(size: 24, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .disabled(working)
                .onSubmit(pair)
            Text("Device \(device.short)")
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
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
        .frame(width: 380)
        .onAppear { focused = true }
    }

    private func pair() {
        guard ready, !working else { return }
        working = true
        failure = nil
        Task {
            do {
                try await model.pair(device, code: code)
                dismiss()
            } catch {
                failure = error.localizedDescription
                working = false
            }
        }
    }
}

private struct CodeSheet: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var code: PairingCode?
    @State private var remaining = 0
    @State private var failure: String?
    @State private var joined: String?

    var body: some View {
        VStack(spacing: 14) {
            Text("Pair Another Device").font(.headline)
            if let joined {
                Label("Paired with \(joined)", systemImage: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                    .padding(.vertical, 20)
            } else if let code {
                Text("Type this code on the other device.").foregroundStyle(.secondary)
                Text(code.code)
                    .font(.system(size: 56, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                Text(remaining > 0 ? "Expires in \(remaining) s" : "This code has expired.")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            } else {
                ProgressView().padding(.vertical, 30)
            }
            HStack {
                Spacer()
                if joined == nil && (failure != nil || (code != nil && remaining == 0)) {
                    Button("New Code") { Task { await start() } }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .task { await start() }
    }

    private func start() async {
        failure = nil
        code = nil
        let known = Set(model.paired.map(\.fingerprint))
        do {
            let issued = try await model.pairing()
            code = issued
            let deadline = Date.now.addingTimeInterval(TimeInterval(issued.seconds))
            var tick = 0
            while !Task.isCancelled {
                remaining = max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
                if let new = model.paired.first(where: { !known.contains($0.fingerprint) }) {
                    joined = new.name
                    return
                }
                if remaining == 0 { return }
                try await Task.sleep(for: .seconds(1))
                tick += 1
                // The other device pairs with this one, so the list is where it shows up.
                if tick.isMultiple(of: 2) { await model.refresh() }
            }
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }
}
