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

    private struct Offer {
        let qr: QRCode
        let link: String
    }

    private static let width: CGFloat = 360
    private static let side = width - 2 * Box.inset

    var body: some View {
        Group {
            if manual {
                ManualEntry(model: model, back: { manual = false }, paired: { dismiss() })
            } else {
                VStack(spacing: Box.gap) {
                    code
                    words
                    buttons
                }
            }
        }
        .padding(Box.inset)
        .frame(width: Self.width)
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

    @ViewBuilder private var code: some View {
        if let offer {
            offer.qr
                .clipShape(.rect(cornerRadius: Box.corner, style: .continuous))
                .accessibilityLabel("Pairing QR code")
        } else if let failure {
            ProblemView(problem: failure) {
                Button("Try Again") { attempt += 1 }
            }
            .frame(minHeight: Self.side)
        } else {
            ProgressView().frame(width: Self.side, height: Self.side)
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
    private let image: CGImage

    init?(_ text: String, fitting limit: CGFloat) {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.insettingQuietZone(),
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
    }

    var body: some View {
        Image(image, scale: 2, label: Text("Pairing QR code"))
    }
}

private extension CIImage {
    func insettingQuietZone() -> CIImage {
        let quietZoneModules: CGFloat = 4
        let white = CIImage(color: .white).cropped(to: extent.insetBy(dx: -quietZoneModules, dy: -quietZoneModules))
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
    @FocusState private var focus: Field?

    private enum Field { case name, address }

    private var target: String? { DevicesModel.target(from: address) }

    var body: some View {
        VStack(spacing: Box.gap) {
            VStack(spacing: Box.small) {
                FieldBox(title: "Name", tapped: { focus = .name }) {
                    TextField("Name", text: $name, prompt: Text("Optional"))
                        .focused($focus, equals: .name)
                        .onSubmit(pair)
                }
                FieldBox(title: "Address", tapped: { focus = .address }) {
                    TextField("Address", text: $address, prompt: Text("Address or pairing link"))
                        .focused($focus, equals: .address)
                        .onSubmit(pair)
                        .onChange(of: address) { failure = nil }
                }
            }
            IconRow(icon: $icon, automatic: DeviceIcon(rawValue: DeviceRow.symbol(for: name.isEmpty ? address : name)))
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
        .onAppear { focus = .address }
    }

    private func pair() {
        guard !working else { return }
        guard let target else { return focus = .address }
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
