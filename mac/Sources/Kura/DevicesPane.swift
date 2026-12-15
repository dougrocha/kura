import SwiftUI

#if os(macOS)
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
#endif

@MainActor
@Observable
final class DevicesModel {
    let control: SyncControl
    private(set) var thisDevice: ThisDevice?
    private(set) var devices: [DeviceRow] = []
    private(set) var nearby: [NearbyDevice] = []
    private(set) var isBrowsing = false
    private(set) var isSyncing = false
    private(set) var error: String?
    private(set) var joined: String?
    @ObservationIgnored private var known: Set<String>?
    @ObservationIgnored private var rows: [DeviceRow] = []
    private let refreshes: Bool
    private let labels: DeviceLabels

    init(control: SyncControl, thisDevice: ThisDevice? = nil, devices: [DeviceRow] = [], nearby: [NearbyDevice] = [],
         refreshes: Bool = true, labels: DeviceLabels = DeviceLabels()) {
        self.control = control
        self.refreshes = refreshes
        self.labels = labels
        self.thisDevice = thisDevice
        self.nearby = nearby
        rows = devices
        self.devices = labelled(devices)
    }

    func setLabel(_ label: DeviceLabel, for fingerprint: String) {
        labels.set(label, for: fingerprint)
        devices = labelled(rows)
    }

    private func labelled(_ rows: [DeviceRow]) -> [DeviceRow] {
        let all = labels.all
        return rows.map { row in
            var row = row
            row.label = all[row.fingerprint] ?? DeviceLabel()
            return row
        }
    }

    func keepRefreshing() async {
        while !Task.isCancelled, refreshes {
            await refresh()
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func refresh() async {
        do {
            thisDevice = try await control.device()
            apply(try await control.devices())
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func browse() async {
        guard !isBrowsing else { return }
        isBrowsing = true
        defer { isBrowsing = false }
        do {
            nearby = try await control.nearby().filter { !$0.paired }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func syncNow() async {
        isSyncing = true
        defer { isSyncing = false }
        do {
            apply(try await control.syncNow())
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func setTailscale(_ enabled: Bool) async {
        do {
            thisDevice = try await control.setTailscale(enabled)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
        await refresh()
    }

    func remove(_ device: DeviceRow) async {
        do {
            try await control.remove(device.fingerprint)
            labels.remove(device.fingerprint)
        } catch {
            self.error = error.localizedDescription
        }
        await refresh()
    }

    func pairOverTailscale(_ address: String, label: DeviceLabel = DeviceLabel()) async throws {
        let them = try await control.pairOverTailscale(address: address)
        labels.applyPartial(label, for: them.fingerprint)
        await paired(address, at: address)
    }

    func pair(_ address: String, code: String, label: DeviceLabel = DeviceLabel()) async throws {
        let target = codeAddress(for: address)
        let them = try await control.pair(address: target, code: code.filter(\.isNumber))
        labels.applyPartial(label, for: them.fingerprint)
        await paired(address, at: target)
    }

    func pair(_ link: PairLink) async throws {
        var address = link.address
        for next in link.fallbacks {
            do {
                return try await pair(address, code: link.code)
            } catch let error as KuraError where error.isUnreachable {
                address = next
            }
        }
        try await pair(address, code: link.code)
    }

    private func paired(_ name: String, at target: String) async {
        nearby.removeAll { $0.address == target || $0.name == name }
        let before = Set(devices.map(\.fingerprint))
        await refresh()
        if joined == nil, let new = devices.first(where: { !before.contains($0.fingerprint) }) {
            joined = "Paired with \(new.title)"
        }
    }

    private func codeAddress(for text: String) -> String {
        nearby.first { $0.name.caseInsensitiveCompare(text) == .orderedSame }?.address ?? text
    }

    func dismissJoined() {
        joined = nil
    }

    private func apply(_ rows: [DeviceRow]) {
        if let known {
            let new = Self.joined(rows, since: known).map(\.name)
            if !new.isEmpty { joined = "Now syncing with \(new.formatted(.list(type: .and)))" }
        }
        known = Set(rows.map(\.fingerprint))
        self.rows = rows
        devices = labelled(rows)
    }

    nonisolated static func joined(_ rows: [DeviceRow], since known: Set<String>) -> [DeviceRow] {
        rows.filter { $0.viaTailscale && !$0.viaCode && !known.contains($0.fingerprint) }
    }
}

extension DeviceRow {
    var symbol: String { label.icon ?? Self.symbol(for: name) }

    static func symbol(for name: String) -> String {
        let name = name.lowercased()
        if name.contains("iphone") { return "iphone" }
        if name.contains("ipad") { return "ipad" }
        if name.contains("mac") { return "laptopcomputer" }
        return "desktopcomputer"
    }

    var isPhone: Bool { Self.symbol(for: name) == "iphone" }

    var state: DeviceState {
        guard isSyncing else { return .unpaired }
        switch issue {
        case .refused: return .refused(by: name)
        case .diverged: return .diverged
        case .other: return .failed(lastError)
        case .offline: return .offline(since: lastSynced)
        case nil: return lastSynced.map(DeviceState.synced) ?? .neverSynced
        }
    }

    var url: String? { tailscaleName ?? address }
}

enum DeviceState: Equatable {
    case synced(Date)
    case neverSynced
    case offline(since: Date?)
    case unpaired
    case refused(by: String)
    case diverged
    case failed(String?)

    enum Action {
        case tryAgain

        var title: String { "Try Again" }
    }

    func words(now: Date = .now) -> String {
        switch self {
        case .synced(let date): DeviceRow.synced(date, now: now)
        case .neverSynced: "Not synced yet"
        case .offline(let date): date.map { "Offline, \(DeviceRow.synced($0, now: now).lowercased())" } ?? "Offline"
        case .unpaired: "Not paired"
        case .refused: "Removed \(DeviceWords.thisDevice)"
        case .diverged, .failed: "Sync failed"
        }
    }

    var tone: StatusDot.Tone {
        switch self {
        case .synced: .green
        case .diverged, .failed: .red
        case .neverSynced, .offline, .unpaired, .refused: .grey
        }
    }

    var action: Action? {
        switch self {
        case .diverged, .failed: .tryAgain
        case .synced, .neverSynced, .offline, .unpaired, .refused: nil
        }
    }

    var explanation: String? {
        switch self {
        case .refused: "Add \(DeviceWords.thisDevice) again from that device to resume syncing."
        case .diverged: "Both sides hold different edits. Run kura sync repair, then try again."
        case .failed(let message): message
        case .synced, .neverSynced, .offline, .unpaired: nil
        }
    }
}

enum DeviceWords {
    #if os(macOS)
    static let thisDevice = "this Mac"
    #else
    static let thisDevice = "this iPhone"
    #endif
    #if os(macOS)
    static let removeButton = "Remove Device…"
    #else
    static let removeButton = "Remove Device"
    #endif
    static let adminURL = URL(string: "https://login.tailscale.com/admin/machines")!
    static func removeMessage(_ device: DeviceRow) -> String {
        let stops = "It stops syncing until you pair again."
        guard device.viaTailscale else { return stops }
        return stops + " It can still sync over Tailscale until you remove it there too."
    }
    static let phoneNote = "Syncs while Kura is open on it."

    static func removeTitle(_ device: DeviceRow?) -> String {
        "Remove \(device?.title ?? "Device")?"
    }
}

struct ErrorLabel: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
    }
}

struct DeviceProblem: View {
    let device: DeviceRow
    let tryAgain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let why = device.state.explanation {
                Text(why).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let action = device.state.action {
                Button(action.title, action: tryAgain)
            }
        }
    }
}

struct DeviceStatus: View {
    let device: DeviceRow

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(spacing: 6) {
                if device.state.tone != .grey { StatusDot(tone: device.state.tone) }
                if device.state.tone == .red {
                    Text(device.state.words(now: context.date)).foregroundStyle(.red)
                } else {
                    Text(device.state.words(now: context.date))
                }
            }
        }
    }
}

struct DeviceGlyph: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.title2)
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
    }
}

struct DeviceLine<Accessory: View>: View {
    let device: DeviceRow
    @ViewBuilder let accessory: Accessory

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let status = device.state.words(now: context.date)
            HStack(spacing: 12) {
                glyph
                titles(status)
                Spacer(minLength: 4)
                #if os(macOS)
                statusText(status)
                #endif
                accessory
            }
        }
        .padding(.vertical, 4)
    }

    private var glyph: some View {
        DeviceGlyph(symbol: device.symbol)
            .frame(width: RowIcon.side)
            .overlay(alignment: .bottomTrailing) {
                if device.state.tone != .grey { StatusDot(tone: device.state.tone).offset(x: 2, y: 2) }
            }
    }

    private func statusText(_ status: String) -> some View {
        Text(status)
            .font(.subheadline)
            .foregroundStyle(device.state.tone.text)
            .lineLimit(1)
            .fixedSize()
    }

    private func titles(_ status: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(device.title).font(.headline).lineLimit(1)
            #if os(macOS)
            if let url = device.url {
                Text(url)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            #else
            Text(status)
                .font(.subheadline)
                .foregroundStyle(device.state.tone.text)
                .lineLimit(1)
            #endif
        }
    }
}

private struct JoinedNotice: ViewModifier {
    let model: DevicesModel

    func body(content: Content) -> some View {
        #if os(macOS)
        let edge = Alignment.top
        #else
        let edge = Alignment.bottom
        #endif
        return content
            .overlay(alignment: edge) {
                if let joined = model.joined {
                    HStack(spacing: 8) {
                        StatusDot(tone: .green)
                        Text(joined).font(.subheadline)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .capsule)
                    .padding(12)
                    .transition(.opacity)
                }
            }
            .animation(.snappy, value: model.joined)
            .task(id: model.joined) {
                guard let joined = model.joined else { return }
                AccessibilityNotification.Announcement(joined).post()
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { model.dismissJoined() }
            }
    }
}

private struct RemoveConfirmation: ViewModifier {
    @Binding var removing: DeviceRow?
    let model: DevicesModel
    let done: () -> Void
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.confirmationDialog(
            DeviceWords.removeTitle(removing),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { device in
            Button("Remove", role: .destructive) {
                Task { await model.remove(device) }
                done()
            }
            if device.viaTailscale {
                Button("Open Tailscale Admin") { openURL(DeviceWords.adminURL) }
            }
        } message: { device in
            Text(DeviceWords.removeMessage(device))
        }
    }
}

extension View {
    func joinedNotice(_ model: DevicesModel) -> some View { modifier(JoinedNotice(model: model)) }

    func removeConfirmation(
        _ removing: Binding<DeviceRow?>, model: DevicesModel, then done: @escaping () -> Void = {}
    ) -> some View {
        modifier(RemoveConfirmation(removing: removing, model: model, done: done))
    }
}

struct AddRequest: Identifiable {
    let id = UUID()
}

#if os(macOS)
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
            if let url = device.url {
                field("URL") { urlField(url) }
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

    private func urlField(_ url: String) -> some View {
        HStack(spacing: 8) {
            Text(url)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Copy \(url)")
        }
        .fieldBackground()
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
                Text(DeviceLabel(name: name).name ?? device.name).font(.title3.bold()).lineLimit(1)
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
                ThisMacCard(device: model.thisDevice) { adding = AddRequest() }
            }

            Section {
                if model.devices.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No devices yet").font(.headline)
                        Text("Click Pair to show a code your iPhone or another Mac can scan.").foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(model.devices) { device in
                        DeviceRowView(
                            model: model, device: device, remove: { removing = device })
                    }
                }
                if let message = model.error {
                    ErrorLabel(message: message).font(.footnote)
                }
            } header: {
                SectionTitle("Devices")
            }
        }
        .formStyle(.grouped)
        .buttonStyle(.bordered)
        .joinedNotice(model)
        .task { await model.keepRefreshing() }
        .sheet(item: $adding) { _ in PairingCodeSheet(model: model) }
        .removeConfirmation($removing, model: model)
    }
}

private struct ThisMacCard: View {
    let device: ThisDevice?
    let pair: () -> Void

    private var name: String { device?.name ?? "This Mac" }

    private var url: String? {
        guard case .signedIn(let account) = device?.tailscale.state else { return nil }
        return account.address
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: DeviceRow.symbol(for: name))
                .font(.system(size: 34))
                .foregroundStyle(.tint)
                .frame(width: 48)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.title3.bold()).lineLimit(1)
                if let url {
                    Text(url)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            Button(action: pair) { Label("Pair", systemImage: "qrcode") }
                .buttonStyle(.borderedProminent)
                .fixedSize()
        }
        .padding(.vertical, 6)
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
        .help(device.lastError ?? "Click for details")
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
