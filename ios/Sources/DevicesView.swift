import SwiftUI

struct SettingsList: View {
    let sync: SyncStatus
    @Binding var path: NavigationPath
    @Environment(LibraryModel.self) private var library
    @State private var model: DevicesModel?
    @State private var removing: DeviceRow?
    @AppStorage(Appearance.key, store: ShareInbox.defaults) private var appearance = Appearance.system

    init(sync: SyncStatus, path: Binding<NavigationPath>) {
        self.sync = sync
        _path = path
        if case .control(let address) = sync {
            let control = SyncControl(address: address)
            _model = State(initialValue: SampleDevices.enabled
                ? DevicesModel(control: control, thisDevice: SampleDevices.thisDevice, devices: SampleDevices.rows)
                : DevicesModel(control: control))
        }
    }

    var body: some View {
        List {
            LibraryErrorSection().buttonStyle(.bordered)
            if let model {
                devices(model)
            } else {
                Section("Devices") {
                    if case .off(let why) = sync {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Sync is off")
                            Text(why).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Starting…").foregroundStyle(.secondary)
                    }
                }
            }
            if let model { TailscaleSection(model: model) }
            thisPhone
            Section("General") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("Version", value: AppVersion.text)
            }
        }
        .listSectionSpacing(24)
        .modifier(Polling(model: model, removing: $removing))
        .navigationDestination(for: AddRequest.self) { request in
            if let model { AddDeviceView(model: model, enterCodeFor: request.name) }
        }
        .navigationDestination(for: String.self) { id in
            if let model, let device = model.devices.first(where: { $0.id == id }) {
                DeviceDetail(model: model, initial: device) { path.append(AddRequest(name: $0)) }
            }
        }
    }

    private func devices(_ model: DevicesModel) -> some View {
        Section("Devices") {
            ForEach(model.devices) { device in
                NavigationLink(value: device.id) {
                    DeviceLine(device: device) { EmptyView() }
                }
                .swipeActions {
                    Button("Remove") { removing = device }.tint(.red)
                }
            }
            NavigationLink("Add Device", value: AddRequest())
            if let error = model.error {
                ErrorLabel(message: error).font(.footnote)
            }
        }
    }

    private var thisPhone: some View {
        Section("This iPhone") {
            LabeledContent("Name", value: model?.thisDevice?.name ?? UIDevice.current.name)
            if let short = model?.thisDevice?.short {
                LabeledContent("Fingerprint") { FingerprintText(short) }
            }
            LabeledContent("Images", value: library.images.count.formatted())
        }
    }
}

/// Paired devices for the screenshot run (`KURA_SAMPLE_DEVICES=1`), which has no real peer to pair with.
private enum SampleDevices {
    static let enabled = ProcessInfo.processInfo.environment["KURA_SAMPLE_DEVICES"] == "1"

    static let thisDevice = decode(ThisDevice.self, #"{"name": "Alex's iPhone", "fingerprint": "e2c67626ac98d1f04b3a", "short": "e2c6 7626 ac98", "port": 7890, "tailscale": {"enabled": false, "off": "Tailscale isn't running."}}"#)

    static let rows: [DeviceRow] = [
        row("Alex's MacBook Pro", "4f1a9c02be77", "100.64.0.12:7890", synced: 40, trust: #"["tailnet", "code"]"#),
        row("Studio Mac", "9d3e51a0c4b8", "192.168.1.40:7890", synced: 3 * 86400 + 600, trust: #"["code"]"#, problem: "offline"),
    ]

    private static func row(_ name: String, _ hex: String, _ address: String, synced: TimeInterval, trust: String,
                            problem: String? = nil) -> DeviceRow {
        let short = stride(from: 0, to: 12, by: 4).map { String(hex.dropFirst($0).prefix(4)) }.joined(separator: " ")
        let when = Date(timeIntervalSinceNow: -synced).formatted(.iso8601)
        let issue = problem.map { #", "problem": "\#($0)""# } ?? ""
        return decode(DeviceRow.self, #"{"name": "\#(name)", "fingerprint": "\#(hex)", "short": "\#(short)", "address": "\#(address)", "last_synced": "\#(when)", "trust": \#(trust)\#(issue)}"#)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T {
        try! KuraClient.decoder.decode(type, from: Data(json.utf8))
    }
}

private struct Polling: ViewModifier {
    let model: DevicesModel?
    @Binding var removing: DeviceRow?

    func body(content: Content) -> some View {
        if let model {
            content
                .removeConfirmation($removing, model: model)
                .refreshable { await model.syncNow() }
                .joinedNotice(model)
                .task {
                    // Sample rows stay put: the server would replace them with its own empty list.
                    while !Task.isCancelled, !SampleDevices.enabled {
                        await model.refresh()
                        try? await Task.sleep(for: .seconds(5))
                    }
                }
        } else {
            content
        }
    }
}

private struct DeviceDetail: View {
    let model: DevicesModel
    let initial: DeviceRow
    let pairWithCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var removing: DeviceRow?

    var body: some View {
        let device = model.devices.first { $0.id == initial.id } ?? initial
        List {
            Section {
                // The row's words ("Synced 3 min ago", "Offline, synced 3 days ago"), as on the Mac.
                LabeledContent("Status") { DeviceStatus(device: device) }
                DisclosureGroup("Details") {
                    ForEach(device.details) { fact in
                        LabeledContent(fact.label) {
                            if fact.monospaced { FingerprintText(fact.value) } else { Text(fact.value).textSelection(.enabled) }
                        }
                    }
                }
            } footer: {
                if device.isPhone { Text(DeviceWords.phoneNote) }
            }
            if device.hasProblem {
                Section {
                    DeviceProblem(
                        device: device,
                        pair: { Task { if await model.pairKnown(device.name) { pairWithCode(device.name) } } },
                        tryAgain: { Task { await model.syncNow() } })
                }
                .buttonStyle(.borderedProminent)
            }
            Section {
                Button(DeviceWords.removeButton, role: .destructive) { removing = device }
            }
        }
        .navigationTitle(device.name)
        .navigationBarTitleDisplayMode(.inline)
        .removeConfirmation($removing, model: model) { dismiss() }
    }
}
