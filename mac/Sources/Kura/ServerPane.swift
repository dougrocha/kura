import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The top Settings row: the app, its image count, and when it last synced.
/// Compact, for the Mac sidebar, it says only when it last synced.
struct LibrarySummaryRow: View {
    @Environment(LibraryModel.self) private var library
    var compact = false
    #if os(macOS)
    var iconSize: CGFloat = 36
    #else
    var iconSize: CGFloat = 40
    #endif
    @State private var lastSynced: Date?

    private struct Probe: Equatable {
        let socket: String?
        let images: Int
    }

    var body: some View {
        HStack(spacing: 12) {
            AppIconImage(size: iconSize)
            VStack(alignment: .leading, spacing: 1) {
                Text("Kura").font(.headline)
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(subtitle(now: context.date))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .task(id: Probe(socket: library.syncSocket, images: library.images.count)) {
            guard let socket = library.syncSocket else {
                lastSynced = nil
                return
            }
            let control = SyncControl(address: socket)
            while !Task.isCancelled {
                if let rows = try? await control.devices() {
                    lastSynced = rows.compactMap(\.lastSynced).max()
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func subtitle(now: Date) -> String {
        if library.error != nil { return library.client == nil ? "Can't start" : "Can't load" }
        if library.isStarting { return "Starting…" }
        let count = library.images.count
        let images = switch count {
        case 0: "No images"
        case 1: "1 image"
        default: "\(count.formatted()) images"
        }
        guard let lastSynced else { return images }
        let synced = DeviceRow.synced(lastSynced, now: now)
        return compact ? synced : "\(images) · \(synced)"
    }
}

/// What the summary row opens: where the library lives and how to reach it.
struct LibraryDetail: View {
    @Environment(LibraryModel.self) private var library

    private static let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

    var body: some View {
        Form {
            Section {
                HStack {
                    LibrarySummaryRow(iconSize: 48)
                    Spacer()
                    #if os(macOS)
                    Button("Restart") { Task { await library.restartServer() } }
                        .disabled(library.serverStartedAt == nil && library.error == nil)
                    #endif
                }
                if let error = library.error {
                    Text(error).foregroundStyle(.secondary).textSelection(.enabled)
                    #if !os(macOS)
                    Button("Try Again") { Task { await library.retry() } }
                    #endif
                }
            }

            Section {
                #if os(macOS)
                if let folder = library.config?.libraryFolder {
                    LabeledContent("Folder") {
                        HStack {
                            Text((folder as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Button {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder)
                            } label: {
                                Image(systemName: "folder")
                            }
                            .buttonStyle(.borderless)
                            .help("Show in Finder")
                            .accessibilityLabel("Show in Finder")
                        }
                    }
                }
                #endif
                if let client = library.client {
                    LabeledContent("Address") {
                        HStack {
                            Text(Self.shown(client.baseURL)).textSelection(.enabled)
                            CopyButton(text: client.baseURL.absoluteString, label: "Copy Address")
                        }
                    }
                }
                LabeledContent("Version", value: Self.version)
            }
        }
        .formStyle(.grouped)
    }

    /// The address without its scheme; copying keeps the whole URL.
    private static func shown(_ url: URL) -> String {
        guard let host = url.host() else { return url.absoluteString }
        return url.port.map { "\(host):\($0)" } ?? host
    }
}

private struct CopyButton: View {
    let text: String
    let label: String
    @State private var copied = false

    var body: some View {
        Button {
            Pasteboard.copy(text)
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

extension LibraryModel {
    /// The sync server's control address, when this app started one.
    var syncSocket: String? {
        if case .control(let socket) = sync { socket } else { nil }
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

/// The width of the leading icon column in Devices rows, so every icon and title lines up.
enum RowIcon {
    #if os(macOS)
    static let side: CGFloat = 28
    #else
    static let side: CGFloat = 30
    #endif
}

/// A Devices row's icon, title and optional subtitle, laid out the same on both apps.
struct RowLabel<Icon: View>: View {
    let title: String
    var subtitle: String? = nil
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
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
