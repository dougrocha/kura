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

    private static let side: CGFloat = 230

    var body: some View {
        VStack(spacing: 16) {
            if manual {
                Text("Set Up Manually").font(.headline)
                ManualEntry(model: model, back: { manual = false }, paired: { dismiss() })
            } else {
                content
                buttons
            }
        }
        .padding(28)
        .frame(width: 340)
        .task(id: attempt) { await show() }
        .task { await watchForDevices() }
        .onChange(of: model.joined) { _, joined in
            guard let joined, !manual else { return }
            paired = joined.device.title
            model.dismissJoined()
        }
        .onExitCommand { dismiss() }
    }

    private var buttons: some View {
        HStack {
            Button("Set Up Manually") { manual = true }
                .help("Pair by address or by the link another device shows")
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var content: some View {
        if let offer {
            VStack(spacing: 16) {
                offer.qr
                    .padding(12)
                    .background(.white, in: .rect(cornerRadius: 16))
                    .accessibilityLabel("Pairing QR code")
                VStack(spacing: 4) {
                    if let paired {
                        Label {
                            Text("Paired with \(paired)").fontWeight(.semibold)
                        } icon: {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    } else {
                        Text("Scan with Kura on your other device")
                    }
                    if let name = model.tailnet.name {
                        Text(name).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .multilineTextAlignment(.center)
                Button(copied ? "Link Copied" : "Copy Link", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(offer.link, forType: .string)
                }
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.4))
                    copied = false
                }
            }
            .padding(.top, 12)
        } else if let failure {
            ProblemView(problem: failure) {
                Button("Try Again") { attempt += 1 }
            }
            .frame(minHeight: Self.side)
        } else {
            ProgressView().frame(width: Self.side, height: Self.side)
        }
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
        let scale = 2 * max(1, Int(limit) / modules.width)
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
    @State private var entry = ""
    @State private var working = false
    @State private var failure: Problem?
    @FocusState private var focused: Bool

    private var target: String? { DevicesModel.target(from: entry) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Address", text: $entry, prompt: Text("Address or pairing link"))
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .disabled(working)
                .onSubmit(pair)
                .onChange(of: entry) { failure = nil }
            Text("Enter your other device's Tailscale name or address, or paste its pairing link.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let failure {
                ProblemView(problem: failure, compact: true)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Show QR Code", action: back)
                    .keyboardShortcut(.cancelAction)
                Button("Pair", action: pair)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil || working)
            }
        }
        .onAppear { focused = true }
    }

    private func pair() {
        guard let target, !working else { return }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                try await model.pair(target)
                paired()
            } catch {
                failure = .pairing(error)
            }
        }
    }
}
#endif
