#if os(macOS)
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingSheet: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var issue = 0
    @State private var offer: Offer?
    @State private var failure: String?
    @State private var joined: String?
    @State private var typing = false

    private struct Offer {
        let qr: QRCode
        let address: String?
    }

    private static let side: CGFloat = 200

    var body: some View {
        VStack(spacing: 16) {
            if typing {
                Text("Enter Address").font(.headline)
                AddressEntry(model: model, back: { typing = false }, paired: { dismiss() })
            } else {
                content
                buttons
            }
        }
        .padding(28)
        .frame(width: typing ? 320 : 340)
        .task(id: issue) { await start() }
        .task(id: joined) {
            guard joined != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { dismiss() }
        }
        .onExitCommand { dismiss() }
    }

    private var buttons: some View {
        HStack {
            if joined == nil, onTailscale {
                Button("Enter Address…") { typing = true }
                    .help("Pair with another device by its address")
            }
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var content: some View {
        if let joined {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.green)
                Text("Paired with \(joined)")
            }
            .frame(height: Self.side)
        } else if let offer {
            VStack(spacing: 20) {
                offer.qr
                    .padding(12)
                    .background(.white, in: .rect(cornerRadius: 16))
                    .accessibilityLabel("Pairing QR code")
                VStack(spacing: 4) {
                    Text("Scan with Kura on your other device")
                    if let address = offer.address {
                        Text(address).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .multilineTextAlignment(.center)
            }
            .padding(.top, 12)
        } else if let failure {
            ErrorLabel(message: failure)
            Button("Try Again") { issue += 1 }
        } else {
            ProgressView().frame(width: Self.side, height: Self.side)
        }
    }

    private var onTailscale: Bool {
        if case .syncing = model.tailnet.state { true } else { false }
    }

    private func start() async {
        failure = nil
        let before = model.joined
        do {
            let issued = try await model.control.pairing()
            guard let link = issued.link, let image = QRCode(link.text, fitting: Self.side) else {
                throw KuraError(code: "bad_response", message: "The sync server didn't give a code to scan.")
            }
            offer = Offer(qr: image, address: model.tailnet.name)
            let deadline = Date.now.addingTimeInterval(TimeInterval(issued.seconds))
            var tick = 0
            while !Task.isCancelled {
                if let new = model.joined, new != before {
                    joined = new.device.title
                    model.dismissJoined()
                    return
                }
                if deadline.timeIntervalSinceNow <= 0 {
                    issue += 1
                    return
                }
                try await Task.sleep(for: .seconds(1))
                tick += 1
                if tick.isMultiple(of: 2) { await model.refresh() }
            }
        } catch is CancellationError {
        } catch {
            offer = nil
            failure = error.localizedDescription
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

private struct AddressEntry: View {
    let model: DevicesModel
    let back: () -> Void
    let paired: () -> Void
    @State private var address = ""
    @State private var working = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    private var target: String { address.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Address", text: $address, prompt: Text("Name or address"))
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .disabled(working)
                .onSubmit(pair)
                .onChange(of: address) { failure = nil }
            Text("Enter the Tailscale name or address of your other device.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let failure {
                ErrorLabel(message: failure)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Show QR Code", action: back)
                    .keyboardShortcut(.cancelAction)
                Button("Pair", action: pair)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(target.isEmpty || working)
            }
        }
        .onAppear { focused = true }
    }

    private func pair() {
        guard !target.isEmpty, !working else { return }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                try await model.pairOverTailscale(target)
                paired()
            } catch let error as KuraError where error.needsCode {
                failure = "\(target) isn't one of your devices on Tailscale. Pair it with the QR code instead."
            } catch let error as KuraError where error.isUnreachable {
                failure = "Couldn't reach \(target). Check the address, and that Kura is open on that device."
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
#endif
