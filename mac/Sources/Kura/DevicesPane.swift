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


struct DeviceSheet: View {
    let model: DevicesModel
    let device: DeviceRow
    let remove: () -> Void
    let tryAgain: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var icon: DeviceIcon?

    init(model: DevicesModel, device: DeviceRow, remove: @escaping () -> Void, tryAgain: @escaping () -> Void) {
        self.model = model
        self.device = device
        self.remove = remove
        self.tryAgain = tryAgain
        _name = State(initialValue: device.label.name ?? "")
        _icon = State(initialValue: device.label.icon.flatMap(DeviceIcon.init(rawValue:)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            header
            if let name = device.tailscaleName {
                field("Tailscale Name") {
                    Text(name)
                        .nameLine()
                        .textSelection(.enabled)
                        .help(name)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fieldBackground()
                }
            }
            field("Name") { nameField }
            buttons
        }
        .padding(24)
        .frame(width: 440)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title)
            content()
        }
    }

    private var nameField: some View {
        HStack(spacing: 10) {
            Menu {
                Picker("Icon", selection: $icon) {
                    Label("Automatic", systemImage: DeviceRow.symbol(for: device.name)).tag(DeviceIcon?.none)
                    Divider()
                    ForEach(DeviceIcon.allCases) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Image(systemName: icon?.symbol ?? DeviceRow.symbol(for: device.name))
                    .frame(width: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            .help("Choose Icon")
            .accessibilityLabel("Icon")
            TextField("Name", text: $name, prompt: Text(device.name))
                .textFieldStyle(.plain)
                .labelsHidden()
        }
        .fieldBackground()
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: icon?.symbol ?? DeviceRow.symbol(for: device.name))
                .font(.system(size: 34))
                .frame(width: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(DeviceLabel(name: name).name ?? device.name).font(.title3.bold()).nameLine()
                Text(device.state.words()).foregroundStyle(.secondary)
                if let note = device.state.explanation ?? (device.isPhone ? DeviceWords.phoneNote : nil) {
                    Text(note).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var buttons: some View {
        HStack {
            Button(action: remove) { Text("Remove…").foregroundStyle(.red) }
            Spacer()
            if let action = device.state.action {
                Button(action.title, action: tryAgain)
            }
            Button("Done") {
                model.setLabel(DeviceLabel(name: name, icon: icon?.symbol), for: device.fingerprint)
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .buttonStyle(.bordered)
    }
}

private extension View {
    func fieldBackground() -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }
}

struct DevicesPane: View {
    @State private var model: DevicesModel
    @State private var removing: DeviceRow?
    @State private var adding: AddRequest?

    init(model: DevicesModel) {
        _model = State(initialValue: model)
    }

    init(control: SyncControl) {
        self.init(model: DevicesModel.forApp(control: control))
    }

    var body: some View {
        Form {
            Section {
                ThisMacCard(model: model) { adding = AddRequest() }
            } header: {
                SectionTitle("This Mac")
            }

            Section {
                if model.devices.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No devices yet").font(.headline)
                        Text("Click Pair to add another device.").foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(model.devices) { device in
                        DeviceRowView(
                            model: model, device: device, remove: { removing = device })
                    }
                }
                if let problem = model.error {
                    ProblemView(problem: problem, compact: true)
                }
            } header: {
                SectionTitle("Other Devices")
            }

            TailscaleSection(model: model)
        }
        .formStyle(.grouped)
        .buttonStyle(.bordered)
        .joinedNotice(model)
        .task { await model.keepRefreshing() }
        .sheet(item: $adding) { _ in PairingSheet(model: model) }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.showPairing)) { _ in adding = AddRequest() }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.closeSheets)) { _ in adding = nil }
        .removeConfirmation($removing, model: model)
    }
}

private struct ThisMacCard: View {
    let model: DevicesModel
    let pair: () -> Void

    var body: some View {
        let name = model.thisDevice?.name ?? "This Mac"
        ThisDeviceRow(name: name, subtitle: model.tailnet.name ?? "This Mac", loading: model.thisDevice == nil) {
            Button(action: pair) { Label("Pair", systemImage: "qrcode") }
                .buttonStyle(.borderedProminent)
                .fixedSize()
        }
        .accessibilityElement(children: .contain)
    }
}

private struct DeviceRowView: View {
    let model: DevicesModel
    let device: DeviceRow
    let remove: () -> Void
    @State private var showingInfo = false
    @State private var working = false

    var body: some View {
        DeviceLine(device: device) {
            if working { ProgressView().controlSize(.small) }
            if let action = device.state.action {
                Button(action.title) { run() }.disabled(working)
            }
            Button { showingInfo = true } label: {
                Image(systemName: "info.circle").imageScale(.large)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Details")
        }
        .contentShape(.rect)
        .onTapGesture { showingInfo = true }
        .sheet(isPresented: $showingInfo) {
            DeviceSheet(
                model: model,
                device: device,
                remove: {
                    showingInfo = false
                    remove()
                },
                tryAgain: {
                    showingInfo = false
                    run()
                })
        }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.showDevice)) { _ in
            if model.devices.first?.id == device.id { showingInfo = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.closeSheets)) { _ in showingInfo = false }
        .help(device.state.explanation ?? "Click for details")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Details") { showingInfo = true }
    }

    private func run() {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            await model.syncNow()
        }
    }
}
#endif
