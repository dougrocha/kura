import SwiftUI

/// A short message in a glass capsule: done, an error, or work in progress.
struct Notice: Equatable {
    enum Kind: Equatable { case done, error, progress }

    var text: String
    var kind: Kind = .done
    var stamp = 0
    var actionTitle: String?
    var action: (@MainActor () -> Void)?

    /// How long it stays. Progress stays until the work is done.
    var seconds: Double? {
        switch kind {
        case .progress: nil
        case .error: 4
        case .done: actionTitle == nil ? 2 : 4
        }
    }

    static func == (a: Notice, b: Notice) -> Bool {
        a.text == b.text && a.kind == b.kind && a.stamp == b.stamp && a.actionTitle == b.actionTitle
    }
}

/// One quiet line over the results when the server can't search: the list falls back to
/// names and tags, and the line says so.
struct SearchFallbackLine: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("Names and tags only").lineLimit(1)
            Spacer(minLength: 8)
            Button("Try Again", action: retry)
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .help(message)
    }
}

private struct NoticeBar: View {
    let notice: Notice
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            switch notice.kind {
            case .progress: ProgressView().controlSize(.small)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .error: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(notice.text)
            if let title = notice.actionTitle, let action = notice.action {
                Button(title) {
                    action()
                    dismiss()
                }
                .buttonStyle(.plain)
                .bold()
                .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(12)
    }
}

extension View {
    /// Shows the notice at the top or bottom edge.
    func notice(_ notice: Notice?, at edge: VerticalEdge, dismiss: @escaping () -> Void) -> some View {
        overlay(alignment: edge == .top ? .top : .bottom) {
            if let notice {
                NoticeBar(notice: notice, dismiss: dismiss)
                    .transition(.move(edge: edge == .top ? .top : .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: notice)
    }
}
