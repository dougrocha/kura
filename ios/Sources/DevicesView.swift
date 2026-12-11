import SwiftUI

struct SettingsList: View {
    let sync: SyncStatus
    @State private var model: DevicesModel?
    @State private var adding: AddRequest?
    @State private var removing: DeviceRow?

    init(sync: SyncStatus) {
        self.sync = sync
        if case .control(let address) = sync {
            _model = State(initialValue: DevicesModel(control: SyncControl(address: address)))
        }
    }

    var body: some View {
        List {
            Section { SummaryCard() }
            if let model {
                devices(model)
                TailscaleSection(model: model)
            } else {
                Section {
                    if case .off(let why) = sync {
                        RowLabel(title: "Sync is off", subtitle: why, tone: .grey) {
                            SettingsIcon(symbol: "arrow.triangle.2.circlepath", color: .gray)
                        }
                    } else {
                        Text("Starting…").foregroundStyle(.secondary)
                    }
                }
            }
            thisPhone
        }
        .modifier(Polling(model: model, removing: $removing))
        .navigationDestination(item: $adding) { request in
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
            Button { adding = AddRequest() } label: {
                RowLabel(title: "Add Device") {
                    Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(.tint)
                }
            }
            .tint(.primary)
            if let error = model.error {
                ErrorLabel(message: error).font(.footnote)
            }
        }
    }

    private var thisPhone: some View {
        Section("This iPhone") {
            LabeledContent("Name", value: model?.thisDevice?.name ?? UIDevice.current.name)
            if let short = model?.thisDevice?.short {
                LabeledContent("Fingerprint") {
                    Text(Self.grouped(short)).monospaced().textSelection(.enabled)
                }
            }
            LabeledContent("Version", value: Self.version)
        }
    }

    private static func grouped(_ text: String) -> String {
        stride(from: 0, to: text.count, by: 4)
            .map { String(text.dropFirst($0).prefix(4)) }
            .joined(separator: " ")
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        return (info?["CFBundleVersion"] as? String).map { "\(short) (\($0))" } ?? short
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
                ForEach(device.facts) { fact in
                    LabeledContent(fact.label) {
                        Text(fact.value).monospaced(fact.monospaced).textSelection(.enabled)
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
