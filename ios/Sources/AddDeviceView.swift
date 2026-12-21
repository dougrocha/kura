import SwiftUI

struct AddDeviceView: View {
    let model: DevicesModel
    @Environment(LibraryModel.self) private var library
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var way = Way.scan
    @State private var pairing = false
    @State private var code: ScannedCode?
    @State private var reveal = Reveal.hidden
    @State private var paired: PairedDevice?
    @State private var failure: Problem?
    @State private var pictures: [UIImage] = []
    @State private var height: CGFloat = 454

    private enum Way { case scan, manual }

    private static let settle = SwiftUI.Animation.spring(duration: 0.5, bounce: 0.14)

    private static var homeIndicator: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first?.keyWindow?.safeAreaInsets.bottom ?? 0
    }

    var body: some View {
        ScrollView {
            ZStack(alignment: .top) {
                if way == .manual, reveal == .hidden {
                    ManualPage(pairing: pairing, failure: $failure, pair: { pair($0, label: $1) }, scan: { show(.scan) })
                        .transition(.opacity)
                } else {
                    scanner.transition(.opacity)
                }
            }
            .padding(PairCard.gap)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .ignoresSafeArea(.container, edges: .bottom)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(height - Self.homeIndicator)])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(PairCard.corner + PairCard.gap)
        .presentationBackground(Color(.secondarySystemGroupedBackground))
        .interactiveDismissDisabled(pairing)
        .allowsHitTesting(!pairing)
        .sensoryFeedback(.success, trigger: paired) { _, new in new != nil }
        .sensoryFeedback(.error, trigger: failure) { _, new in new != nil }
        .onChange(of: failure) { _, failure in
            if let failure { AccessibilityNotification.Announcement("\(failure.title). \(failure.detail)").post() }
        }
        .task { await loadPictures() }
    }

    private var scanner: some View {
        VStack(spacing: PairCard.gap) {
            ZStack {
                if reveal < .stack {
                    ScanBox(reveal: reveal, failure: $failure, found: scanned)
                        .transition(.opacity.animation(.linear(duration: 0.15)))
                } else {
                    Color.clear.frame(height: 136)
                }
            }
            .frame(maxWidth: .infinity)
            .overlay {
                if reveal > .hidden { CodeTiles(code: code, reveal: reveal, pictures: pictures, symbol: paired?.symbol) }
            }
            ZStack {
                if reveal == .hidden { scanRow.transition(.blurReplace) } else { outcome.transition(.blurReplace) }
            }
            .frame(minHeight: PairCard.row)
            .padding(.bottom, reveal < .stack ? 0 : 12)
        }
    }

    private var scanRow: some View {
        HStack(spacing: PairCard.gap) {
            Text("Scan QR Code")
                .font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, PairCard.textInset)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            RoundGlassButton(symbol: "keyboard", label: "Set Up Manually") { show(.manual) }
        }
    }

    private var outcome: some View {
        VStack(spacing: 2) {
            Text(paired?.name ?? "Pairing").font(.title2.bold()).contentTransition(.opacity)
            if paired != nil { Text("Paired").foregroundStyle(.secondary).transition(.opacity) }
        }
        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
        .minimumScaleFactor(0.7)
        .multilineTextAlignment(.center)
        .padding(.horizontal, PairCard.textInset)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func show(_ next: Way) {
        guard !pairing else { return }
        withAnimation(.spring(duration: 0.45, bounce: 0.14)) { (way, failure) = (next, nil) }
    }

    private func scanned(_ code: ScannedCode) {
        guard !pairing else { return }
        (self.code, reveal) = (code, .seen)
        pair(code.link)
    }

    private func pair(_ target: String, label: DeviceLabel = DeviceLabel()) {
        guard !pairing else { return }
        failure = nil
        pairing = true
        AccessibilityNotification.Announcement("Pairing").post()
        Task {
            let started = ContinuousClock.now
            do {
                if code != nil {
                    try await Task.sleep(for: .seconds(0.03))
                    withAnimation(.spring(duration: 0.55, bounce: 0.22)) { reveal = .lifted }
                }
                let device = try await model.pair(target, label: label)
                model.dismissJoined()
                if code != nil { try await Task.sleep(until: started + .seconds(0.9), clock: .continuous) }
                withAnimation(.default) { paired = PairedDevice(device, label: label) }
                pairing = false
                try await celebrate()
            } catch {
                pairing = false
                withAnimation(Self.settle) { (code, reveal, failure) = (nil, .hidden, .pairing(error)) }
            }
        }
    }

    private func celebrate() async throws {
        if reduceMotion {
            withAnimation(.easeInOut(duration: 0.3)) { reveal = .fan }
            return
        }
        if code != nil {
            withAnimation(.spring(duration: 0.4, bounce: 0.2)) { reveal = .pictures }
            try await Task.sleep(for: .seconds(0.95))
        }
        withAnimation(Self.settle) { reveal = .stack }
        try await Task.sleep(for: .seconds(0.3))
        withAnimation(.spring(duration: 0.6, bounce: 0.36)) { reveal = .fan }
    }

    private func loadPictures() async {
        for image in library.images.prefix(CodeTiles.pictureCount) {
            guard let source = library.thumbnail(image, size: .grid),
                  let loaded = await ThumbnailLoader.load(source, maxPixel: source.pixels) else { continue }
            pictures.append(UIImage(cgImage: loaded))
        }
    }
}

enum PairCard {
    static let gap: CGFloat = 16
    static let small: CGFloat = 8
    static let corner: CGFloat = 28
    static let row: CGFloat = 56
    static let textInset: CGFloat = 20
}

private struct RoundGlassButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .medium))
                .frame(width: PairCard.row, height: PairCard.row)
                .contentShape(.circle)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct ManualPage: View {
    let pairing: Bool
    @Binding var failure: Problem?
    let pair: (String, DeviceLabel) -> Void
    let scan: () -> Void
    @State private var name = ""
    @State private var address = ""
    @State private var icon: DeviceIcon?
    @FocusState private var focus: Field?

    private enum Field { case name, address }

    var body: some View {
        VStack(spacing: PairCard.gap) {
            VStack(spacing: PairCard.small) {
                FieldBox(title: "Name", tapped: { focus = .name }) {
                    TextField("Name", text: $name, prompt: Text("Optional"))
                        .accessibilityIdentifier("Name")
                        .submitLabel(.next)
                        .focused($focus, equals: .name)
                        .onSubmit { focus = .address }
                }
                FieldBox(title: "Address", tapped: { focus = .address }) {
                    TextField("Address", text: $address, prompt: Text(verbatim: ""))
                        .accessibilityIdentifier("Address")
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($focus, equals: .address)
                        .onSubmit(submit)
                        .onChange(of: address) { withAnimation { failure = nil } }
                        .overlay(alignment: .leading) { if address.isEmpty { AddressExamples() } }
                }
            }
            IconRow(icon: $icon, automatic: DeviceIcon(rawValue: DeviceRow.symbol(for: name.isEmpty ? address : name)))
            if let failure {
                ProblemView(problem: failure, compact: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, PairCard.textInset)
                    .transition(.opacity)
            }
            HStack(spacing: PairCard.small) {
                RoundGlassButton(symbol: "qrcode", label: "Scan QR Code", action: scan)
                Button(action: submit) {
                    HStack(spacing: 8) {
                        if pairing { ProgressView().tint(.white) }
                        Text(pairing ? "Pairing" : "Pair")
                    }
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: PairCard.row)
                    .contentShape(.capsule)
                    .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("Pair Device")
            }
        }
    }

    private func submit() {
        guard let target = DevicesModel.target(from: address) else {
            focus = .address
            return
        }
        focus = nil
        pair(target, DeviceLabel(name: name, icon: icon?.rawValue))
    }
}

private struct FieldBox<Content: View>: View {
    let title: String
    let tapped: () -> Void
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            Text(title)
                .fontWeight(.medium)
                .frame(minWidth: 80, alignment: .leading)
                .accessibilityHidden(true)
            content
        }
        .padding(.horizontal, PairCard.textInset)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: PairCard.row, alignment: .leading)
        .background(Color(.quaternarySystemFill), in: .rect(cornerRadius: PairCard.corner))
        .contentShape(.rect)
        .onTapGesture(perform: tapped)
    }
}

private struct IconRow: View {
    @Binding var icon: DeviceIcon?
    let automatic: DeviceIcon?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(DeviceIcon.allCases) { choice in
                let selected = choice == icon ?? automatic
                Button {
                    withAnimation(.snappy(duration: 0.25)) { icon = choice }
                } label: {
                    Circle()
                        .fill(selected ? Color.primary : Color(.quaternarySystemFill))
                        .overlay {
                            Image(systemName: choice.symbol)
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(selected ? Color(.systemBackground) : Color.primary)
                        }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choice.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(.snappy(duration: 0.25), value: automatic)
    }
}

private struct AddressExamples: View {
    private static let all = ["gaming-pc", "100.101.102.103", "mac-mini.tail1234.ts.net"]
    @State private var index = 0

    var body: some View {
        ZStack(alignment: .leading) {
            Text(verbatim: Self.all[index])
                .foregroundStyle(Color(.placeholderText))
                .lineLimit(1)
                .id(index)
                .transition(.opacity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            while (try? await Task.sleep(for: .seconds(3))) != nil {
                withAnimation(.easeInOut(duration: 0.4)) { index = (index + 1) % Self.all.count }
            }
        }
    }
}

struct DeviceLabelRow: View {
    @Binding var name: String
    @Binding var icon: DeviceIcon?
    let automatic: String
    let placeholder: String

    var body: some View {
        HStack(spacing: 12) {
            Menu {
                Picker("Icon", selection: $icon) {
                    Label("Automatic", systemImage: automatic).tag(DeviceIcon?.none)
                    Section {
                        ForEach(DeviceIcon.allCases) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
                    }
                }
            } label: {
                Image(systemName: icon?.symbol ?? automatic)
                    .foregroundStyle(.tint)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .frame(width: RowIcon.side)
                    .frame(minHeight: 24)
                    .contentShape(.rect.inset(by: -10))
            }
            .accessibilityLabel("Choose Device Icon")
            .accessibilityValue(icon?.title ?? "Automatic")
            TextField("Name", text: $name, prompt: Text(placeholder))
                .accessibilityIdentifier("Name")
                .submitLabel(.done)
        }
    }
}
