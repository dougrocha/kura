import SwiftUI

struct SettingsList: View {
    let sync: SyncStatus
    @Binding var path: [String]
    @Environment(LibraryModel.self) private var library
    @State private var model: DevicesModel?
    @State private var adding: AddRequest?
    @AppStorage(Appearance.key, store: ShareInbox.defaults) private var appearance = Appearance.system
    @AppStorage(GridLayout.key) private var grid = GridLayout.large

    init(sync: SyncStatus, path: Binding<[String]>) {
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
            Section {
                ThisPhoneCard(model: model)
            }
            Section {
                if model == nil {
                    DevicesOffRow(sync: sync)
                } else {
                    DevicesRow(open: { path.append(DevicesPage.route) }, pair: { adding = AddRequest() })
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
                    DevicesPage(model: model) { adding = AddRequest() }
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
        VStack(alignment: .leading, spacing: 2) {
            Text(model?.thisDevice?.name ?? UIDevice.current.name).fontWeight(.medium).nameLine()
            Text(model?.tailnet.name ?? "This iPhone")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .nameLine()
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct DevicesRow: View {
    let open: () -> Void
    let pair: () -> Void

    var body: some View {
        HStack(spacing: CardMetrics.small) {
            Button(action: open) {
                HStack {
                    Text("Devices")
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, CardMetrics.textInset)
                .frame(minHeight: CardMetrics.row)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: CardMetrics.corner))
                .contentShape(.rect)
            }
            .accessibilityIdentifier("Devices")
            Button(action: pair) {
                Image(systemName: "qrcode")
                    .font(.system(size: 21, weight: .medium))
                    .frame(width: CardMetrics.row, height: CardMetrics.row)
                    .background(Color(.secondarySystemGroupedBackground), in: .circle)
                    .contentShape(.circle)
            }
            .accessibilityLabel("Pair")
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }
}

private struct DevicesOffRow: View {
    let sync: SyncStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Devices")
            Group {
                if case .off(let why) = sync { Text(why) } else { Text("Starting…") }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }
}

private struct DevicesPage: View {
    static let route = "devices"
    let model: DevicesModel
    let pair: () -> Void
    @State private var removing: DeviceRow?

    var body: some View {
        List {
            if model.devices.isEmpty {
                Text("No devices yet.").foregroundStyle(.secondary)
            }
            ForEach(model.devices) { device in
                Section {
                    NavigationLink(value: device.id) { DeviceBox(device: device) }
                        .swipeActions {
                            Button("Remove") { removing = device }.tint(.red)
                        }
                }
            }
            if let problem = model.error {
                ProblemView(problem: problem, compact: true).listRowBackground(Color.clear)
            }
        }
        .listSectionSpacing(CardMetrics.small)
        .navigationTitle("Devices")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Pair", systemImage: "qrcode", action: pair) }
        .removeConfirmation($removing, model: model)
        .refreshable { await model.syncNow() }
        .task { await model.keepRefreshing() }
    }
}

private struct DeviceBox: View {
    let device: DeviceRow

    var body: some View {
        HStack(spacing: 14) {
            DeviceGlyph(symbol: device.symbol)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .frame(width: 34)
                .overlay(alignment: .bottomTrailing) {
                    Circle()
                        .fill(device.state.dot)
                        .frame(width: 9, height: 9)
                        .padding(2)
                        .background(Color(.secondarySystemGroupedBackground), in: .circle)
                        .offset(x: 3, y: 3)
                        .accessibilityHidden(true)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(device.title).fontWeight(.medium).nameLine()
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(device.state.words(now: context.date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .nameLine()
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private extension DeviceState {
    var dot: Color {
        switch tone {
        case .green: .green
        case .red: .red
        default: .orange
        }
    }

    var advice: String? {
        if case .offline = self { nil } else { explanation }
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
            Section {
                FieldRow(title: "Name") {
                    TextField("Name", text: editingName, prompt: Text(device.name).foregroundStyle(Color(.label)))
                        .accessibilityIdentifier("Name")
                        .submitLabel(.done)
                }
            }
            if let address = device.tailscaleName {
                Section {
                    FieldRow(title: "Address") {
                        Text(address).foregroundStyle(.secondary).nameLine().textSelection(.enabled)
                    }
                }
            }
            Section {
                IconRow(icon: editingIcon, automatic: automatic, fill: Color(.secondarySystemGroupedBackground))
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            Section {
                FieldRow(title: "Status") {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(device.state.words(now: context.date))
                            .foregroundStyle(device.state.tone == .red ? .red : .secondary)
                    }
                }
                if let action = device.state.action {
                    Button(action.title) { Task { await model.syncNow() } }
                        .disabled(model.isSyncing)
                }
            } footer: {
                if let advice = device.state.advice { Text(advice) }
            }
            Section {
                Button(DeviceWords.removeButton, role: .destructive) { removing = device }
            }
        }
        .listSectionSpacing(CardMetrics.small)
        .environment(\.defaultMinListRowHeight, CardMetrics.row)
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

    private var automatic: DeviceIcon? { DeviceIcon(rawValue: DeviceRow.symbol(for: initial.name)) }

    private var editingIcon: Binding<DeviceIcon?> {
        Binding {
            saved.icon.flatMap(DeviceIcon.init(rawValue:))
        } set: { new in
            let current = saved
            let icon = new == automatic || new?.symbol == current.icon ? nil : new?.symbol
            if icon != current.icon { model.setLabel(DeviceLabel(name: current.name, icon: icon), for: initial.fingerprint) }
        }
    }

}
