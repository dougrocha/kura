import SwiftUI

struct ErrorLabel: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
    }
}

struct ProblemView<Actions: View>: View {
    let problem: Problem
    var compact = false
    @ViewBuilder var actions: Actions

    var body: some View {
        Group {
            if compact {
                VStack(alignment: .leading, spacing: 4) {
                    Label { Text(problem.title) } icon: { symbol }
                        .font(.footnote.weight(.semibold))
                    Text(problem.detail).font(.footnote).foregroundStyle(.secondary)
                    actions
                }
            } else {
                VStack(spacing: 8) {
                    symbol.font(.title2)
                    Text(problem.title).font(.headline)
                    Text(problem.detail).font(.subheadline).foregroundStyle(.secondary)
                    actions.padding(.top, 4)
                }
                .multilineTextAlignment(.center)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }

    private var symbol: some View {
        Image(systemName: problem.symbol)
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(problem.needsYou ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .accessibilityHidden(true)
    }
}

extension ProblemView where Actions == EmptyView {
    init(problem: Problem, compact: Bool = false) {
        self.init(problem: problem, compact: compact) { EmptyView() }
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

struct ThisDeviceRow<Accessory: View>: View {
    let name: String
    let subtitle: String
    var symbol: String { DeviceRow.symbol(for: name) }
    var loading = false
    @ViewBuilder var accessory: Accessory
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize {
                DeviceGlyph(symbol: symbol).frame(width: RowIcon.side)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.headline).nameLine().help(name)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).nameLine()
                    .textSelection(.enabled).help(subtitle)
                    .redacted(reason: loading ? .placeholder : [])
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .padding(.vertical, 4)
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
                accessory
            }
        }
        .padding(.vertical, 4)
    }

    private var glyph: some View {
        DeviceGlyph(symbol: device.symbol)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .frame(width: RowIcon.side)
            .overlay(alignment: .bottomTrailing) {
                if ![.grey, .green].contains(device.state.tone) { StatusDot(tone: device.state.tone).offset(x: 2, y: 2) }
            }
    }

    private func subtitle(_ status: String) -> String {
        if case .synced = device.state { return device.tailscaleName ?? status }
        return status
    }

    private func titles(_ status: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(device.title).font(.headline).nameLine()
            Text(subtitle(status))
                .font(.subheadline)
                .foregroundStyle(device.state.tone.text)
                .nameLine()
        }
    }
}

private struct NameLine: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content
            .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
            .truncationMode(.middle)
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
                        Text(joined.notice).font(.subheadline)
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
                AccessibilityNotification.Announcement(joined.notice).post()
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
    func nameLine() -> some View { modifier(NameLine()) }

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
