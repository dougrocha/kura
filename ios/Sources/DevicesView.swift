import SwiftUI

struct SettingsList: View {
    let sync: SyncStatus
    @Environment(LibraryModel.self) private var library
    @State private var model: DevicesModel?
    @State private var removing: DeviceRow?
    @State private var adding: AddRequest?
    @AppStorage(Appearance.key, store: ShareInbox.defaults) private var appearance = Appearance.system
    @AppStorage(GridLayout.key) private var grid = GridLayout.large

    init(sync: SyncStatus) {
        self.sync = sync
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
            Section("General") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                }
                Picker("Grid", selection: $grid) {
                    ForEach(GridLayout.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("Version", value: AppVersion.text)
            }
            thisPhone
        }
        .listSectionSpacing(16)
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
            Button {
                adding = AddRequest()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "plus").frame(width: RowIcon.side).accessibilityHidden(true)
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
    @State private var name: String
    @State private var icon: DeviceIcon?

    init(model: DevicesModel, initial: DeviceRow, pairWithCode: @escaping (String) -> Void) {
        self.model = model
        self.initial = initial
        self.pairWithCode = pairWithCode
        _name = State(initialValue: initial.label.name ?? "")
        _icon = State(initialValue: initial.label.icon.flatMap(DeviceIcon.init(rawValue:)))
    }

    var body: some View {
        let device = model.devices.first { $0.id == initial.id } ?? initial
        List {
            Section {
                DeviceLabelRow(name: editingName, icon: editingIcon, automatic: DeviceRow.symbol(for: device.name),
                               placeholder: device.name)
            } footer: {
                Text("Only this iPhone uses this name and icon.")
            }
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
        .navigationTitle(device.title)
        .navigationBarTitleDisplayMode(.inline)
        .removeConfirmation($removing, model: model) { dismiss() }
        .onChange(of: device.label) { _, saved in
            if DeviceLabel(name: name).name != saved.name { name = saved.name ?? "" }
            if icon?.symbol != saved.icon { icon = saved.icon.flatMap(DeviceIcon.init(rawValue:)) }
        }
    }

    private var saved: DeviceLabel {
        model.devices.first { $0.id == initial.id }?.label ?? initial.label
    }

    private var editingName: Binding<String> {
        Binding {
            name
        } set: { new in
            name = new
            let current = saved
            if DeviceLabel(name: new).name != current.name { model.setLabel(DeviceLabel(name: new, icon: current.icon), for: initial.fingerprint) }
        }
    }

    private var editingIcon: Binding<DeviceIcon?> {
        Binding {
            icon
        } set: { new in
            icon = new
            let current = saved
            if new?.symbol != current.icon { model.setLabel(DeviceLabel(name: current.name, icon: new?.symbol), for: initial.fingerprint) }
        }
    }

}
