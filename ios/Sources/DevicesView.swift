import SwiftUI

struct SettingsList: View {
    let sync: SyncStatus
    @Binding var path: NavigationPath
    @Environment(LibraryModel.self) private var library
    @State private var model: DevicesModel?
    @State private var removing: DeviceRow?
    @AppStorage(Appearance.key, store: ShareInbox.defaults) private var appearance = Appearance.system

    init(sync: SyncStatus, path: Binding<NavigationPath>) {
        self.sync = sync
        _path = path
        if case .control(let address) = sync {
            _model = State(initialValue: DevicesModel(control: SyncControl(address: address)))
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
            if let model { PhoneTailscaleSection(model: model) }
            thisPhone
            Section("General") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                }
            }
            AboutSection()
        }
        .listSectionSpacing(24)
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
            NavigationLink("Add Device", value: AddRequest())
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
                // The row's words ("Synced 3 min ago", "Offline, synced 3 days ago"), as on the Mac.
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
            if device.hasProblem {
                Section {
                    DeviceProblem(
                        device: device, thisDevice: model.thisDevice?.name ?? "this iPhone",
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

/// Tailscale under its own header, like every other section: the state in words with its dot, and the one
/// button that state needs. The iPhone can't ask Tailscale who a device is, so it pairs by code once.
private struct PhoneTailscaleSection: View {
    let model: DevicesModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var address = Tailnet.current()

    private static let app = URL(string: "tailscale://")!
    private static let store = URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!

    var body: some View {
        Section {
            HStack(spacing: 12) {
                if let address {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            StatusDot(tone: .green)
                            Text("Connected")
                        }
                        Text(address)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    CopyButton("Copy Address") {
                        Pasteboard.copy(model.thisDevice.map { "\(address):\($0.port)" } ?? address)
                    }
                    // In a list row a Label takes the row's icon column; keep "Copied" on one line.
                    .labelStyle(.titleAndIcon)
                } else if UIApplication.shared.canOpenURL(Self.app) {
                    Text("Off")
                    Spacer(minLength: 8)
                    Button("Open Tailscale") {
                        openURL(Self.app) { opened in if !opened { openURL(Self.store) } }
                    }
                } else {
                    Text("Not installed")
                    Spacer(minLength: 8)
                    Button("Get Tailscale") { openURL(Self.store) }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } header: {
            Text("Tailscale")
        } footer: {
            Text(address == nil ? "With Tailscale on, Kura syncs anywhere." : "Pairs with a code once, then syncs anywhere.")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { address = Tailnet.current() }
        }
    }
}
