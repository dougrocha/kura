import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingCodeSheet: View {
    let model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var issue = 0
    @State private var code: PairingCode?
    @State private var qr: QRCode?
    @State private var remaining = 0
    @State private var failure: String?
    @State private var joined: String?

    private static let side: CGFloat = 200

    var body: some View {
        VStack(spacing: 12) {
            Text("Add Device").font(.headline)
            content
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 280)
        .task(id: issue) { await start() }
    }

    @ViewBuilder private var content: some View {
        if let joined {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.green)
                Text("Paired with \(joined)").font(.title3)
            }
            .frame(height: Self.side)
        } else if let code {
            let expired = remaining == 0
            if let qr {
                ZStack {
                    qr
                        .frame(width: Self.side, height: Self.side)
                        .clipShape(.rect(cornerRadius: 12))
                        .blur(radius: expired ? 8 : 0)
                        .opacity(expired ? 0.25 : 1)
                    if expired { renew }
                }
                Text("Scan with Kura on your phone.")
                    .foregroundStyle(.secondary)
                if !expired {
                    Text("Or type \(Text(code.code).monospaced().fontWeight(.semibold))")
                        .textSelection(.enabled)
                }
            } else {
                Text(code.code)
                    .font(.system(size: 40, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .opacity(expired ? 0.25 : 1)
                Text("Type this code in Kura on your phone.")
                    .foregroundStyle(.secondary)
                if expired { renew }
            }
            Text(expired ? "Code expired" : "Expires in \(Duration.seconds(remaining).formatted(.time(pattern: .minuteSecond)))")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        } else if let failure {
            ErrorLabel(message: failure)
            Button("Try Again") { issue += 1 }
        } else {
            ProgressView().frame(width: Self.side, height: Self.side)
        }
    }

    private var renew: some View {
        Button("New Code", systemImage: "arrow.clockwise") { issue += 1 }
            .buttonStyle(.glassProminent)
    }

    private func start() async {
        failure = nil
        let known = Set(model.devices.map(\.fingerprint))
        do {
            let issued = try await model.control.pairing()
            code = issued
            qr = issued.link.flatMap { QRCode($0.text) }
            let deadline = Date.now.addingTimeInterval(TimeInterval(issued.seconds))
            var tick = 0
            while !Task.isCancelled {
                remaining = max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
                if let new = model.devices.first(where: { !known.contains($0.fingerprint) && $0.viaCode }) {
                    joined = new.name
                    return
                }
                if remaining == 0 { return }
                try await Task.sleep(for: .seconds(1))
                tick += 1
                if tick.isMultiple(of: 2) { await model.refresh() }
            }
        } catch is CancellationError {
        } catch {
            code = nil
            qr = nil
            failure = error.localizedDescription
        }
    }
}

private struct QRCode: View {
    private let image: CGImage

    init?(_ text: String) {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.insettingQuietZone(),
            let image = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        self.image = image
    }

    var body: some View {
        Image(image, scale: 1, label: Text("Pairing QR code")).interpolation(.none).resizable().aspectRatio(1, contentMode: .fit)
    }
}

private extension CIImage {
    func insettingQuietZone() -> CIImage {
        let quietZoneModules: CGFloat = 4
        let white = CIImage(color: .white).cropped(to: extent.insetBy(dx: -quietZoneModules, dy: -quietZoneModules))
        return composited(over: white)
    }
}
