#if os(macOS)
import SwiftUI

struct DevicesDetail: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        switch library.sync {
        case .control(let address):
            DevicesPane(control: SyncControl(address: address)).id(address)
        case .off(let why):
            ContentUnavailableView("Sync Is Off", systemImage: "laptopcomputer.and.iphone", description: Text(why))
                .toolbar { ToolbarHeight() }
        case .unknown:
            if library.error != nil {
                ContentUnavailableView(
                    "Sync Isn't Available", systemImage: "laptopcomputer.and.iphone",
                    description: Text("Kura's server isn't running."))
                    .toolbar { ToolbarHeight() }
            } else {
                ProgressView("Starting…").toolbar { ToolbarHeight() }
            }
        }
    }
}

struct DevicesPane: View {
    @State private var model: DevicesModel
    @State private var path: [DeviceRow.ID] = []
    @State private var removing: DeviceRow?
    @State private var adding: AddRequest?

    init(model: DevicesModel) {
        _model = State(initialValue: model)
    }

    init(control: SyncControl) {
        self.init(model: DevicesModel.forApp(control: control))
    }

    var body: some View {
        NavigationStack(path: $path) {
            BoxPage {
                ThisMacBox(model: model)
                VStack(spacing: Box.small) {
                    if model.devices.isEmpty {
                        HStack {
                            Text("No devices yet").foregroundStyle(.secondary)
                            Spacer()
                            Button("Pair") { adding = AddRequest() }
                        }
                        .padding(.horizontal, Box.inset)
                        .boxed()
                    }
                    ForEach(model.devices) { device in
                        DeviceBox(device: device) { path = [device.id] }
                            .contextMenu {
                                if let action = device.state.action {
                                    Button(action.title) { Task { await model.syncNow() } }.disabled(model.isSyncing)
                                }
                                Button(DeviceWords.removeButton, role: .destructive) { removing = device }
                            }
                    }
                }
                if let problem = model.error { ProblemView(problem: problem, compact: true) }
                TailscaleSection(model: model)
                    .padding(.horizontal, Box.inset)
                    .padding(.vertical, 10)
                    .boxed()
            }
            .navigationTitle(SettingsView.Pane.devices.title)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Pair", systemImage: "qrcode") { adding = AddRequest() }
                        .help("Pair a device")
                }
            }
            .navigationDestination(for: DeviceRow.ID.self) { id in
                if let device = model.devices.first(where: { $0.id == id }) {
                    DevicePage(model: model, device: device) { removing = device }
                }
            }
        }
        .joinedNotice(model)
        .task { await model.keepRefreshing() }
        .sheet(item: $adding) { _ in PairingSheet(model: model) }
        .removeConfirmation($removing, model: model) { path = [] }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.showDevice)) { _ in path = model.devices.prefix(1).map(\.id) }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.showPairing)) { _ in adding = AddRequest() }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.closeSheets)) { _ in
            path = []
            adding = nil
        }
    }
}

private struct ThisMacBox: View {
    let model: DevicesModel

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.thisDevice?.name ?? "This Mac").fontWeight(.medium).nameLine()
                if let address = model.tailnet.name {
                    Text(address).font(.subheadline).foregroundStyle(.secondary).nameLine().textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            if model.thisDevice != nil { Text("This Mac").foregroundStyle(.secondary) }
        }
        .padding(.horizontal, Box.inset)
        .padding(.vertical, 10)
        .boxed()
        .accessibilityElement(children: .contain)
    }
}

private struct DeviceBox: View {
    let device: DeviceRow
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                DeviceGlyph(symbol: device.symbol)
                    .frame(width: 30)
                    .overlay(alignment: .bottomTrailing) { DeviceDot(state: device.state).offset(x: 2, y: 2) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.title).fontWeight(.medium).nameLine()
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(device.state.words(now: context.date)).font(.subheadline).foregroundStyle(.secondary).nameLine()
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Box.inset)
            .padding(.vertical, 10)
            .boxed()
            .overlay {
                RoundedRectangle(cornerRadius: Box.corner, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.04 : 0))
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
    }
}

private struct DeviceDot: View {
    let state: DeviceState

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .padding(2)
            .background(Color(nsColor: .windowBackgroundColor), in: .circle)
            .accessibilityHidden(true)
    }

    private var color: Color {
        switch state.tone {
        case .green: .green
        case .red: .red
        case .grey: .orange
        }
    }
}

private struct DevicePage: View {
    let model: DevicesModel
    let device: DeviceRow
    let remove: () -> Void
    @State private var name: String
    @FocusState private var naming: Bool

    init(model: DevicesModel, device: DeviceRow, remove: @escaping () -> Void) {
        self.model = model
        self.device = device
        self.remove = remove
        _name = State(initialValue: device.title)
    }

    var body: some View {
        BoxPage(spacing: Box.small) {
            FieldBox(title: "Name", tapped: { naming = true }) {
                TextField("Name", text: $name, prompt: Text(device.name))
                    .focused($naming)
                    .onSubmit { naming = false }
            }
            if let address = device.tailscaleName ?? device.address {
                FieldBox(title: "Address") {
                    Text(address).foregroundStyle(.secondary).nameLine().textSelection(.enabled)
                }
            }
            IconRow(icon: icon, automatic: automatic).padding(.vertical, 6)
            FieldBox(title: "Status") {
                HStack {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(device.state.words(now: context.date))
                            .foregroundStyle(device.state.tone == .red ? .red : .secondary)
                    }
                    if let action = device.state.action {
                        Spacer(minLength: 8)
                        Button(action.title) { Task { await model.syncNow() } }.disabled(model.isSyncing)
                    }
                }
            }
            if device.state.tone == .red, let advice = device.state.explanation {
                Text(advice)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Box.inset)
            }
            Button(action: remove) { Text(DeviceWords.removeButton).foregroundStyle(.red) }
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 6)
        }
        .navigationTitle(device.title)
        .onChange(of: name) {
            let label = DeviceLabel(name: name == device.name ? nil : name, icon: device.label.icon)
            if label != device.label { save(label) }
        }
    }

    private var automatic: DeviceIcon? { DeviceIcon(rawValue: DeviceRow.symbol(for: device.name)) }

    private var icon: Binding<DeviceIcon?> {
        Binding {
            device.label.icon.flatMap(DeviceIcon.init(rawValue:))
        } set: { new in
            save(DeviceLabel(name: device.label.name, icon: new == automatic ? nil : new?.symbol))
        }
    }

    private func save(_ label: DeviceLabel) {
        model.setLabel(label, for: device.fingerprint)
    }
}
#endif
