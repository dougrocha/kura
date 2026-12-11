import SwiftUI

#if os(iOS)
/// The library's error and the one button that fixes it. Nothing when all is well. The Mac shows it in its Server card.
struct LibraryErrorSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if let error = library.error {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    ErrorLabel(message: "Can't open library")
                    Text(error).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Try Again") { Task { await library.retry() } }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

/// Kura's icon, name and version: the last section of the iPhone's Settings. The Mac shows them in its update card.
struct AboutSection: View {
    var body: some View {
        Section("About") {
            RowLabel(title: "Kura", subtitle: "Version \(AppVersion.text)") { AppIconImage(size: RowIcon.side) }
        }
    }
}
#endif

enum AppVersion {
    static var text: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        return (info?["CFBundleVersion"] as? String).map { "\(short) (\($0))" } ?? short
    }
}

extension LibraryModel {
    /// "13 images", "1 image", "No images", or "Starting…".
    var countLabel: String {
        if isStarting { return "Starting…" }
        return switch images.count {
        case 0: "No images"
        case 1: "1 image"
        case let count: "\(count.formatted()) images"
        }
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

extension StatusDot.Tone {
    /// Status words are secondary, and red only next to a red dot.
    var text: AnyShapeStyle { self == .red ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary) }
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
