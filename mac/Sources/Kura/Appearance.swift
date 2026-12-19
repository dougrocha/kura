import SwiftUI
#if os(macOS)
import AppKit
#endif

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let key = "appearance"

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    #if os(iOS)
    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
    #endif

    #if os(macOS)
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }

    @MainActor func apply() {
        NSApp.appearance = appearanceName.flatMap(NSAppearance.init(named:))
    }

    @MainActor static func applySaved() {
        (UserDefaults.standard.string(forKey: key).flatMap(Appearance.init(rawValue:)) ?? .system).apply()
    }
    #endif
}

enum GIFPlayback: String, CaseIterable, Identifiable {
    case always, selected, never

    static let key = "playGIFs"

    var id: Self { self }

    var title: String {
        switch self {
        case .always: "Always"
        case .selected: "When Selected"
        case .never: "Never"
        }
    }
}

extension Appearance {
    var tileTitle: String { self == .system ? "Auto" : title }
}

extension GIFPlayback {
    var summary: String {
        switch self {
        case .always: "Every GIF moves."
        case .selected: "A GIF moves when you select it."
        case .never: "GIFs stay still."
        }
    }
}

struct AppearanceTiles: View {
    @Binding var selection: Appearance

    var body: some View {
        HStack(spacing: AppearanceTile.spacing) {
            ForEach(Appearance.allCases) { option in
                Button { selection = option } label: { AppearanceTile(option: option, selected: selection == option) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.tileTitle)
                    .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
    }
}

#if os(macOS)
private struct AppearanceTile: View {
    static let spacing: CGFloat = 14
    let option: Appearance
    let selected: Bool

    var body: some View {
        VStack(spacing: 6) {
            WindowThumbnail(appearance: option)
                .frame(width: WindowThumbnail.size.width, height: WindowThumbnail.size.height)
                .padding(3)
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2.5)
                }
            Text(option.tileTitle)
                .font(.caption)
                .foregroundStyle(selected ? .primary : .secondary)
        }
        .contentShape(.rect)
    }
}
#else
private struct AppearanceTile: View {
    static let spacing: CGFloat = 8
    let option: Appearance
    let selected: Bool

    var body: some View {
        ListThumbnail(appearance: option)
            .overlay(alignment: .bottom) {
                Text(option.tileTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(selected ? Color.accentColor : option == .dark ? .white : .black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(option == .system ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(.clear), in: .capsule)
                    .padding(.bottom, 6)
            }
            .aspectRatio(4 / 3, contentMode: .fit)
            .frame(maxWidth: 100)
            .clipShape(.rect(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(selected ? Color.accentColor : Color(.quaternaryLabel), lineWidth: selected ? 2 : 1)
            }
            .contentShape(.rect)
    }
}
#endif

#if os(iOS)
private struct ListThumbnail: View {
    let appearance: Appearance

    var body: some View {
        switch appearance {
        case .light: list(dark: false)
        case .dark: list(dark: true)
        case .system:
            list(dark: false)
                .overlay { list(dark: true).mask(alignment: .trailing) { GeometryReader { Rectangle().frame(width: $0.size.width / 2).frame(maxWidth: .infinity, alignment: .trailing) } } }
        }
    }

    private func list(dark: Bool) -> some View {
        let back = dark ? Color(white: 0.08) : Color(white: 0.94)
        let card = dark ? Color(white: 0.18) : .white
        let line = dark ? Color(white: 0.38) : Color(white: 0.78)
        return back.overlay(alignment: .top) {
            VStack(spacing: 5) {
                ForEach(0..<2) { row in
                    RoundedRectangle(cornerRadius: 4)
                        .fill(card)
                        .frame(height: 14)
                        .overlay(alignment: .leading) {
                            HStack(spacing: 4) {
                                Circle().fill(row == 0 ? Color.accentColor : line).frame(width: 6, height: 6)
                                Capsule().fill(line).frame(height: 3)
                            }
                            .padding(.horizontal, 5)
                        }
                }
            }
            .padding(8)
        }
    }
}
#endif

#if os(macOS)
private struct WindowThumbnail: View {
    let appearance: Appearance

    static let size = CGSize(width: 72, height: 48)
    static let corner: CGFloat = 7

    var body: some View {
        switch appearance {
        case .light: window(dark: false)
        case .dark: window(dark: true)
        case .system:
            window(dark: false)
                .overlay { window(dark: true).mask(Diagonal()) }
        }
    }

    private func window(dark: Bool) -> some View {
        let back = dark ? Color(white: 0.17) : Color(white: 0.96)
        let bar = dark ? Color(white: 0.27) : Color(white: 0.86)
        let line = dark ? Color(white: 0.4) : Color(white: 0.75)
        return RoundedRectangle(cornerRadius: Self.corner)
            .fill(back)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 3) {
                        ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0).frame(width: 5, height: 5) }
                    }
                    .padding(.bottom, 2)
                    let usable = Self.size.width - 14
                    Capsule().fill(Color.accentColor).frame(width: usable * 0.6, height: 5)
                    Capsule().fill(line).frame(width: usable * 0.8, height: 4)
                    Capsule().fill(line).frame(width: usable * 0.45, height: 4)
                }
                .padding(7)
            }
            .overlay { RoundedRectangle(cornerRadius: Self.corner).strokeBorder(bar, lineWidth: 1) }
    }
}

private struct Diagonal: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}
#endif
