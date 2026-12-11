import SwiftUI

struct SummaryCard: View {
    @Environment(LibraryModel.self) private var library
    @State private var lastSynced: Date?

    private struct Probe: Equatable {
        let address: String?
        let images: Int
    }

    var body: some View {
        HStack(spacing: 12) {
            AppIconImage(size: 48)
            VStack(alignment: .leading, spacing: 1) {
                Text(library.error == nil ? "Kura" : "Can't open library").font(.headline)
                if library.error == nil {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(subtitle(now: context.date))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .task(id: Probe(address: library.controlAddress, images: library.images.count)) {
            guard let address = library.controlAddress else {
                lastSynced = nil
                return
            }
            let control = SyncControl(address: address)
            while !Task.isCancelled {
                if let rows = try? await control.devices() {
                    lastSynced = rows.compactMap(\.lastSynced).max()
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        if let error = library.error {
            Text(error).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            #if os(macOS)
            Button("Restart Server") { Task { await library.restartServer() } }
            #else
            Button("Try Again") { Task { await library.retry() } }
            #endif
        }
    }

    private func subtitle(now: Date) -> String {
        if library.isStarting { return "Starting…" }
        let count = library.images.count
        let images = switch count {
        case 0: "No images"
        case 1: "1 image"
        default: "\(count.formatted()) images"
        }
        guard let lastSynced else { return images }
        return "\(images) · \(DeviceRow.synced(lastSynced, now: now))"
    }
}

/// An 8-pt dot that says how a thing is doing. Always pair it with words.
struct StatusDot: View {
    enum Tone { case green, grey, red }
    let tone: Tone

    var body: some View {
        Circle()
            .fill(tone == .green ? Color.green : tone == .red ? Color.red : Color.gray)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

extension LibraryModel {
    var controlAddress: String? {
        if case .control(let address) = sync { address } else { nil }
    }
}

struct SettingsIcon: View {
    #if os(macOS)
    static let side: CGFloat = 22
    #else
    static let side: CGFloat = 30
    #endif

    let symbol: String
    let color: Color
    var size: CGFloat = SettingsIcon.side

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(color.gradient)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
    }
}

enum RowIcon {
    #if os(macOS)
    static let side: CGFloat = 28
    #else
    static let side: CGFloat = 30
    #endif
}

struct RowLabel<Icon: View>: View {
    let title: String
    var subtitle: String? = nil
    var tone: StatusDot.Tone? = nil
    var prominent = false
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: RowIcon.side)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(prominent ? .headline : .body)
                    .lineLimit(1)
                if let subtitle {
                    HStack(spacing: 6) {
                        if let tone { StatusDot(tone: tone) }
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}
