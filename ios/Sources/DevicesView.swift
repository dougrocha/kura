import SwiftUI

struct SettingsList: View {
    let sync: SyncStatus
    @Binding var path: NavigationPath
    @Environment(LibraryModel.self) private var library
    @State private var model: DevicesModel?
    @State private var removing: DeviceRow?
    @AppStorage(Appearance.key, store: ShareInbox.defaults) private var appearance = Appearance.system
    @AppStorage(GridLayout.key) private var grid = GridLayout.large

    init(sync: SyncStatus, path: Binding<NavigationPath>) {
        self.sync = sync
        _path = path
        if case .control(let address) = sync {
            let control = SyncControl(address: address)
            _model = State(initialValue: DevicesModel.forApp(control: control))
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
                Picker("Grid", selection: $grid) {
                    ForEach(GridLayout.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("Version", value: AppVersion.text)
            }
        }
        .listSectionSpacing(16)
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
            NavigationLink(value: AddRequest()) {
                HStack(spacing: 12) {
                    Image(systemName: "plus").foregroundStyle(.tint).frame(width: RowIcon.side).accessibilityHidden(true)
                    Text("Add Device")
                }
            }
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
                    await model.keepRefreshing()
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
            if device.state.action != nil {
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
