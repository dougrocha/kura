#if os(macOS)
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingSheet: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var attempt = 0
    @State private var offer: Offer?
    @State private var failure: Problem?
    @State private var paired: String?
    @State private var copied = false
    @State private var manual = false
    @Environment(\.colorScheme) private var colorScheme

    private struct Offer {
        let qr: QRCode
        let link: String
    }

    private static let side: CGFloat = 328
    private static let margin: CGFloat = 24

    var body: some View {
        Group {
            if manual {
                ManualEntry(model: model, back: { manual = false }, paired: { dismiss() })
            } else {
                VStack(spacing: Self.margin) {
                    code
                    words
                    buttons
                }
            }
        }
        .frame(width: codeWidth)
        .padding(Self.margin)
        .task(id: attempt) { await show() }
        .task { await watchForDevices() }
        .onChange(of: model.joined) { _, joined in
            guard let joined, !manual else { return }
            withAnimation(.snappy) { paired = joined.device.title }
            model.dismissJoined()
        }
        .onExitCommand { dismiss() }
        .onReceive(NotificationCenter.default.publisher(for: ScreenTour.showManual)) { _ in manual = true }
    }

    private var codeWidth: CGFloat { (offer?.qr.side ?? 313) - 2 * overhang }

    private var overhang: CGFloat { colorScheme == .dark ? 0 : offer?.qr.quietZone ?? 27 }

    @ViewBuilder private var code: some View {
        if let offer {
            offer.qr
                .clipShape(.rect(cornerRadius: Box.corner, style: .continuous))
                .padding(-overhang)
                .accessibilityLabel("Pairing QR code")
        } else if let failure {
            ProblemView(problem: failure) {
                Button("Try Again") { attempt += 1 }
            }
            .frame(minHeight: codeWidth)
        } else {
            ProgressView().frame(width: codeWidth, height: codeWidth)
        }
    }

    @ViewBuilder private var words: some View {
        if let paired {
            Label {
                Text("Paired with \(paired)")
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            .font(.title3.weight(.semibold))
        } else if offer != nil {
            Text("Scan with Kura on your other device").font(.title3.weight(.semibold))
        }
    }

    private var buttons: some View {
        HStack(spacing: Box.small) {
            RoundButton(symbol: "keyboard", label: "Set Up Manually") { manual = true }
            Button(copied ? "Copied" : "Copy Link", action: copyLink)
                .wideButton()
                .disabled(offer == nil)
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.4))
                    copied = false
                }
            Button("Done") { dismiss() }
                .wideButton(prominent: true)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func copyLink() {
        guard let offer else { return }
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(offer.link, forType: .string)
    }

    private func show() async {
        failure = nil
        do {
            for try await link in model.control.pairingLink() {
                guard let qr = QRCode(link, fitting: Self.side) else { break }
                offer = Offer(qr: qr, link: link)
            }
            try Task.checkCancellation()
            throw KuraError(code: "bad_response", message: "The sync server gave no link to show.")
        } catch is CancellationError {
        } catch {
            offer = nil
            failure = .qrCode
        }
    }

    private func watchForDevices() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { await model.refresh() }
        }
    }
}

private struct QRCode: View {
    private static let addedQuietModules = 4
    private static let generatedQuietModules = 1
    private let image: CGImage
    let quietZone: CGFloat
    var side: CGFloat { CGFloat(image.width) / 2 }

    init?(_ text: String, fitting limit: CGFloat) {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.surrounded(by: CGFloat(Self.addedQuietModules)),
            let modules = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        let scale = max(1, Int(2 * limit) / modules.width)
        let side = modules.width * scale
        guard
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.interpolationQuality = .none
        context.draw(modules, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let sharp = context.makeImage() else { return nil }
        image = sharp
        quietZone = CGFloat((Self.addedQuietModules + Self.generatedQuietModules) * scale) / 2
    }

    var body: some View {
        Image(image, scale: 2, label: Text("Pairing QR code"))
    }
}

private extension CIImage {
    func surrounded(by modules: CGFloat) -> CIImage {
        let white = CIImage(color: .white).cropped(to: extent.insetBy(dx: -modules, dy: -modules))
        return composited(over: white)
    }
}

private struct ManualEntry: View {
    let model: DevicesModel
    let back: () -> Void
    let paired: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var icon: DeviceIcon?
    @State private var working = false
    @State private var failure: Problem?
    @FocusState private var focused: Bool

    private var target: String? { DevicesModel.target(from: address) }

    var body: some View {
        VStack(spacing: Box.gap) {
            VStack(spacing: Box.small) {
                NameBox(
                    name: $name, prompt: "Optional", icon: $icon,
                    automatic: DeviceRow.symbol(for: name.isEmpty ? address : name), submit: pair)
                FieldBox(title: "Address", tapped: { focused = true }) {
                    TextField("Address", text: $address, prompt: Text("Address or pairing link"))
                        .focused($focused)
                        .onSubmit(pair)
                        .onChange(of: address) { failure = nil }
                }
            }
            if let failure {
                ProblemView(problem: failure, compact: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Box.inset)
            }
            HStack(spacing: Box.small) {
                RoundButton(symbol: "qrcode", label: "Show QR Code", action: back)
                Button("Cancel") { dismiss() }
                    .wideButton()
                    .keyboardShortcut(.cancelAction)
                Button(working ? "Pairing" : "Pair", action: pair)
                    .wideButton(prominent: true)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .disabled(working)
        .onAppear { focused = true }
    }

    private func pair() {
        guard !working else { return }
        guard let target else { return focused = true }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                try await model.pair(target, label: DeviceLabel(name: name, icon: icon?.symbol))
                paired()
            } catch {
                failure = .pairing(error)
            }
        }
    }
}
#endif
