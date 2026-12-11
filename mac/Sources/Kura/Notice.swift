import SwiftUI

struct Notice: Equatable {
    enum Kind: Equatable { case done, error, progress }

    var text: String
    var kind: Kind = .done
    var stamp = 0
    var actionTitle: String?
    var action: (@MainActor () -> Void)?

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

struct SearchFallbackLine: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            #if os(iOS)
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            #endif
            Text("Searching names and tags only").lineLimit(1).minimumScaleFactor(0.75)
            Spacer(minLength: 8)
            Button("Retry", action: retry)
                .buttonStyle(.borderless)
                .controlSize(.small)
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
