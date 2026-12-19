import SwiftUI

struct SettingsList: View {
    let sync: SyncStatus
    @Environment(LibraryModel.self) private var library
    @State private var model: DevicesModel?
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
            Section {
                ThisPhoneCard(model: model)
            }
            Section {
                if let model {
                    NavigationLink(value: DevicesPage.route) { DevicesRow(model: model) }
                    PairRow { adding = AddRequest() }
                } else {
                    DevicesOffRow(sync: sync)
                }
            }
            if let model { TailscaleSection(model: model) }
            Section {
                AppearanceTiles(selection: $appearance)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                Picker("Grid", selection: $grid) {
                    ForEach(GridLayout.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Appearance")
            } footer: {
                Text("Kura \(AppVersion.text)")
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
                    .accessibilityIdentifier("About")
            }
        }
        .listSectionSpacing(16)
        .modifier(Polling(model: model))
        .sheet(item: $adding) { _ in
            if let model { AddDeviceView(model: model) }
        }
        .navigationDestination(for: String.self) { id in
            if let model {
                if id == DevicesPage.route {
                    DevicesPage(model: model)
                } else if let device = model.devices.first(where: { $0.id == id }) {
                    DeviceDetail(model: model, initial: device)
                }
            }
        }
    }
}

private struct ThisPhoneCard: View {
    let model: DevicesModel?

    var body: some View {
        ThisDeviceRow(name: model?.thisDevice?.name ?? UIDevice.current.name,
                       subtitle: model?.tailnet.name ?? "This iPhone") { EmptyView() }
            .accessibilityElement(children: .combine)
    }
}

private struct DevicesRow: View {
    let model: DevicesModel

    private var summary: String {
        let devices = model.devices
        guard !devices.isEmpty else { return "None paired" }
        var parts = [devices.count == 1 ? "1 device" : "\(devices.count) devices"]
        let offline = devices.count { if case .offline = $0.state { true } else { false } }
        let failing = devices.count { $0.state.action != nil }
        let unpaired = devices.count { if case .refused = $0.state { true } else { false } }
        if failing > 0 { parts.append("\(failing) not syncing") }
        if offline > 0 { parts.append("\(offline) offline") }
        if unpaired > 0 { parts.append("\(unpaired) unpaired") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            SettingsGlyph(symbol: "laptopcomputer.and.iphone", color: .green)
            VStack(alignment: .leading, spacing: 1) {
                Text("Devices")
                Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("Devices")
    }
}

private struct PairRow: View {
    let pair: () -> Void

    var body: some View {
        Button(action: pair) {
            HStack(spacing: 12) {
                Image(systemName: "qrcode.viewfinder")
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .frame(width: 29)
                    .accessibilityHidden(true)
                Text("Pair")
            }
        }
        .accessibilityIdentifier("Pair")
    }
}

private struct DevicesOffRow: View {
    let sync: SyncStatus

    var body: some View {
        HStack(spacing: 12) {
            SettingsGlyph(symbol: "laptopcomputer.and.iphone", color: .gray)
            VStack(alignment: .leading, spacing: 1) {
                Text("Devices")
                Group {
                    if case .off(let why) = sync { Text(why) } else { Text("Starting…") }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SettingsGlyph: View {
    let symbol: String
    let color: Color
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 29

    var body: some View {
        if !typeSize.isAccessibilitySize { glyph }
    }

    private var glyph: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.5, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(color.gradient, in: .rect(cornerRadius: side * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct DevicesPage: View {
    static let route = "devices"
    let model: DevicesModel
    @State private var removing: DeviceRow?

    var body: some View {
        List {
            Section {
                if model.devices.isEmpty {
                    Text("No devices yet.").foregroundStyle(.secondary)
                }
                ForEach(model.devices) { device in
                    NavigationLink(value: device.id) {
                        DeviceLine(device: device) { EmptyView() }
                    }
                    .swipeActions {
                        Button("Remove") { removing = device }.tint(.red)
                    }
                }
            } footer: {
                if let problem = model.error {
                    ProblemView(problem: problem, compact: true).padding(.top, 4)
                }
            }
        }
        .listSectionSpacing(16)
        .navigationTitle("Devices")
        .navigationBarTitleDisplayMode(.inline)
        .removeConfirmation($removing, model: model)
        .refreshable { await model.syncNow() }
        .task { await model.keepRefreshing() }
    }
}

private struct Polling: ViewModifier {
    let model: DevicesModel?
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        if let model {
            content
                .refreshable { await model.syncNow() }
                .joinedNotice(model)
                .task {
                    await model.keepRefreshing()
                }
                .task(id: scenePhase) {
                    if scenePhase == .active { await model.refreshTailnet() }
                }
        } else {
            content
        }
    }
}

private struct DeviceDetail: View {
    let model: DevicesModel
    let initial: DeviceRow
    @Environment(\.dismiss) private var dismiss
    @State private var removing: DeviceRow?
    @State private var name: String

    init(model: DevicesModel, initial: DeviceRow) {
        self.model = model
        self.initial = initial
        _name = State(initialValue: initial.label.name ?? "")
    }

    var body: some View {
        let device = model.devices.first { $0.id == initial.id } ?? initial
        List {
            if let name = device.tailscaleName {
                Section("Tailscale Name") {
                    Text(name)
                        .nameLine()
                        .textSelection(.enabled)
                }
            }
            Section {
                DeviceLabelRow(name: editingName, icon: editingIcon, automatic: DeviceRow.symbol(for: device.name),
                               placeholder: device.name)
            } header: {
                Text("Name")
            } footer: {
                Text("Only this iPhone uses this name and icon.")
            }
            Section {
                DeviceStatus(device: device)
                if let action = device.state.action {
                    Button(action.title) { Task { await model.syncNow() } }
                        .disabled(model.isSyncing)
                }
            } header: {
                Text("Status")
            } footer: {
                if let note = device.state.explanation ?? (device.isPhone ? DeviceWords.phoneNote : nil) { Text(note) }
            }
            Section {
                Button(DeviceWords.removeButton, role: .destructive) { removing = device }
            }
        }
        .navigationTitle(device.title)
        .navigationBarTitleDisplayMode(.inline)
        .removeConfirmation($removing, model: model) { dismiss() }
        .task { await model.keepRefreshing() }
        .onChange(of: device.label.name) { _, saved in
            if DeviceLabel(name: name).name != saved { name = saved ?? "" }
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
            saved.icon.flatMap(DeviceIcon.init(rawValue:))
        } set: { new in
            let current = saved
            if new?.symbol != current.icon { model.setLabel(DeviceLabel(name: current.name, icon: new?.symbol), for: initial.fingerprint) }
        }
    }

}
