import SwiftUI

struct SettingsList: View {
    let sync: SyncStatus
    @Environment(LibraryModel.self) private var library
    @State private var model: DevicesModel?
    @State private var adding: AddRequest?
    @State private var removing: DeviceRow?
    @AppStorage(Appearance.key, store: ShareInbox.defaults) private var appearance = Appearance.system

    init(sync: SyncStatus) {
        self.sync = sync
        if case .control(let address) = sync {
            _model = State(initialValue: DevicesModel(control: SyncControl(address: address)))
        }
    }

    var body: some View {
        List {
            LibraryErrorSection()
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
            thisPhone
            Section("General") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                }
            }
            if let model { TailscaleSection(model: model) }
            AboutSection()
        }
        .listSectionSpacing(24)
        .modifier(Polling(model: model, removing: $removing))
        .sheet(item: $adding) { request in
            if let model { AddDeviceView(model: model, enterCodeFor: request.name) }
        }
        .navigationDestination(for: String.self) { id in
            if let model, let device = model.devices.first(where: { $0.id == id }) {
                DeviceDetail(model: model, initial: device) { adding = AddRequest(name: $0) }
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
            if model.devices.isEmpty {
                Text("No devices yet").foregroundStyle(.secondary)
            }
            Button("Add Device") { adding = AddRequest() }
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
                    while !Task.isCancelled {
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
                LabeledContent("Status") { DeviceStatus(device: device) }
                LabeledContent("Last synced", value: device.lastSyncedText)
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
                        device: device, thisDevice: model.thisDevice?.name ?? "this iPhone",
                        pair: { Task { if await model.pairKnown(device.name) { pairWithCode(device.name) } } },
                        tryAgain: { Task { await model.syncNow() } })
                }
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
