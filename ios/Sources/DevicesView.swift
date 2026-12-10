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
    @State private var adding = false
    @State private var removing: DeviceRow?

    var body: some View {
        List {
            Section("This iPhone") {
                HStack {
                    Label(model.thisDevice?.name ?? "iPhone", systemImage: "iphone")
                    Spacer()
                    if let short = model.thisDevice?.short {
                        Text(short)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Fingerprint \(short)")
                    }
                }
            }
            if model.devices.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Devices", systemImage: "laptopcomputer.and.iphone")
                    } actions: {
                        Button("Add Device") { adding = true }
                            .buttonStyle(.glassProminent)
                    }
                }
                .listRowBackground(Color.clear)
            } else {
                Section("Devices") {
                    ForEach(model.devices) { device in
                        NavigationLink {
                            DeviceDetail(model: model, initial: device)
                        } label: {
                            DeviceLine(device: device)
                        }
                        .swipeActions {
                            Button("Remove") { removing = device }.tint(.red)
                        }
                    }
                }
                Section {
                    NavigationLink {
                        AddDeviceView(model: model)
                    } label: {
                        Label("Add Device", systemImage: "plus")
                    }
                }
            }
            if let error = model.error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .refreshable { await model.syncNow() }
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .navigationDestination(isPresented: $adding) {
            AddDeviceView(model: model)
        }
        .removeConfirmation($removing, model: model)
    }
}

private struct DeviceLine: View {
    let device: DeviceRow

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).lineLimit(1)
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    Text(device.status(now: context.date))
                        .font(.subheadline)
                        .foregroundStyle(device.isFailing ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                }
            }
        } icon: {
            Image(systemName: device.symbol)
        }
    }
}

private struct DeviceDetail: View {
    let model: DevicesModel
    let initial: DeviceRow
    @Environment(\.dismiss) private var dismiss
    @State private var removing: DeviceRow?

    var body: some View {
        let device = model.devices.first { $0.id == initial.id } ?? initial
        List {
            Section {
                LabeledContent("Address") {
                    Text(device.address ?? "Unknown").textSelection(.enabled)
                }
                LabeledContent("Fingerprint") {
                    Text(device.short).monospaced().textSelection(.enabled)
                }
                LabeledContent("Last Sync") {
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        Text(device.lastSynced.map { $0.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)) } ?? "Never")
                    }
                }
            }
            if let error = device.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            Section {
                Button("Remove Device", role: .destructive) { removing = device }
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
            "Remove \(removing.wrappedValue?.name ?? "Device")?",
            isPresented: Binding(get: { removing.wrappedValue != nil }, set: { if !$0 { removing.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: removing.wrappedValue
        ) { device in
            Button("Remove", role: .destructive) {
                Task { await model.remove(device) }
                done()
            }
        } message: { _ in
            Text("Stops syncing until you pair again.")
        }
    }
}
