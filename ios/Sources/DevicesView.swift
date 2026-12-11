import SwiftUI

struct PhoneDevicesDetail: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        switch library.sync {
        case .control(let address):
            DevicesList(model: DevicesModel(control: SyncControl(address: address))).id(address)
        case .off(let why):
            ContentUnavailableView("Sync Is Off", systemImage: "laptopcomputer.and.iphone", description: Text(why))
        case .unknown:
            ProgressView()
        }
    }
}

private struct DevicesList: View {
    @State var model: DevicesModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var adding = false
    @State private var shown: String?
    @State private var removing: DeviceRow?
    @State private var tailnet: String?

    var body: some View {
        List {
            Section("This iPhone") {
                RowLabel(title: model.thisDevice?.name ?? "iPhone", subtitle: reachableAt, prominent: true) {
                    DeviceGlyph(symbol: "iphone")
                }
            }
            if model.devices.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label(DeviceWords.emptyTitle, systemImage: "laptopcomputer.and.iphone")
                    } description: {
                        Text(DeviceWords.emptyMessage)
                    } actions: {
                        Button("Add Device") { adding = true }
                            .buttonStyle(.glassProminent)
                    }
                }
                .listRowBackground(Color.clear)
            } else {
                Section("Devices") {
                    ForEach(model.devices) { device in
                        DeviceLine(device: device) {
                            InfoButton { shown = device.id }
                        }
                        .contentShape(.rect)
                        .onTapGesture { shown = device.id }
                        .swipeActions {
                            Button("Remove") { removing = device }.tint(.red)
                        }
                    }
                }
                Section {
                    Button { adding = true } label: {
                        RowLabel(title: "Add Device") {
                            Image(systemName: "plus.circle.fill").font(.title2)
                        }
                    }
                }
            }
            if let error = model.error {
                Section {
                    ErrorLabel(message: error).font(.footnote)
                }
            }
            TailnetStatusSection(address: tailnet)
        }
        .refreshable { await model.syncNow() }
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .task { tailnet = Tailnet.current() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { tailnet = Tailnet.current() }
        }
        .navigationDestination(isPresented: $adding) {
            AddDeviceView(model: model)
        }
        .navigationDestination(item: $shown) { id in
            if let device = model.devices.first(where: { $0.id == id }) {
                DeviceDetail(model: model, initial: device) {
                    shown = nil
                    adding = true
                }
            }
        }
        .removeConfirmation($removing, model: model)
    }

    private var reachableAt: String? {
        guard let tailnet else { return nil }
        return model.thisDevice.map { "\(tailnet):\($0.port)" } ?? tailnet
    }
}

private struct DeviceDetail: View {
    let model: DevicesModel
    let initial: DeviceRow
    let pairAgain: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var removing: DeviceRow?

    var body: some View {
        let device = model.devices.first { $0.id == initial.id } ?? initial
        List {
            Section {
                Text(device.lastSyncedLine).foregroundStyle(.secondary)
                ForEach(device.facts) { fact in
                    LabeledContent(fact.label) {
                        Text(fact.value).monospaced(fact.monospaced).textSelection(.enabled)
                    }
                }
            } footer: {
                if device.isPhone { Text(DeviceWords.phoneNote) }
            }
            if device.needsAction {
                Section("Problem") {
                    DeviceProblem(
                        device: device, thisDevice: model.thisDevice?.name ?? "this iPhone", pairAgain: pairAgain)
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

extension View {
    fileprivate func removeConfirmation(
        _ removing: Binding<DeviceRow?>, model: DevicesModel, then done: @escaping () -> Void = {}
    ) -> some View {
        confirmationDialog(
            DeviceWords.removeTitle(removing.wrappedValue),
            isPresented: Binding(get: { removing.wrappedValue != nil }, set: { if !$0 { removing.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: removing.wrappedValue
        ) { device in
            Button("Remove", role: .destructive) {
                Task { await model.remove(device) }
                done()
            }
        } message: { device in
            Text(DeviceWords.removeMessage(device))
        }
    }
}
