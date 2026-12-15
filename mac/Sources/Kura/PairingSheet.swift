#if os(macOS)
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
    @State private var typing: Bool
    private let device: DeviceRow?

    private static let side: CGFloat = 200

    init(model: DevicesModel, enterCodeFor device: DeviceRow? = nil) {
        self.model = model
        self.device = device
        _typing = State(initialValue: device != nil)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(typing ? "Enter Code" : "Add Device").font(.headline)
            if typing {
                CodeEntry(model: model, device: device, back: { typing = false }, paired: { dismiss() })
            } else {
                content
                buttons
            }
        }
        .padding(20)
        .frame(width: 320)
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
            if joined == nil {
                Button("Enter a Code…") { typing = true }
                    .help("Pair with a code shown on another device")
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
        } else if let code {
            let expired = remaining == 0
            VStack(spacing: 12) {
                if let qr {
                    ZStack {
                        qr
                            .padding(8)
                            .background(.white, in: .rect(cornerRadius: 12))
                            .glassEffect(.regular, in: .rect(cornerRadius: 12))
                            .opacity(expired ? 0.15 : 1)
                        if expired { renew }
                    }
                    Text("Scan with Kura on iPhone").foregroundStyle(.secondary)
                } else if expired {
                    renew
                }
                if !expired {
                    Text(code.code.chunked)
                        .font(.largeTitle.weight(.semibold))
                        .monospacedDigit()
                        .textSelection(.enabled)
                    if let host = host(code) {
                        HStack(spacing: 8) {
                            Text("Address").foregroundStyle(.secondary)
                            Text(host).monospacedDigit().textSelection(.enabled)
                        }
                    }
                }
                Text(footer(code, expired: expired))
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        } else if let failure {
            ErrorLabel(message: failure)
            Button("Try Again") { issue += 1 }
        } else {
            ProgressView().frame(width: Self.side, height: Self.side)
        }
    }

    private func host(_ code: PairingCode) -> String? {
        guard let address = code.link?.address else { return nil }
        return address.hasSuffix(":7879") ? String(address.dropLast(5)) : address
    }

    private func footer(_ code: PairingCode, expired: Bool) -> String {
        if expired { return "Code expired" }
        let left = Duration.seconds(remaining).formatted(.time(pattern: .minuteSecond))
        return "Expires in \(left)"
    }

    private var renew: some View {
        Button("New Code", systemImage: "arrow.clockwise") { issue += 1 }
            .buttonStyle(.borderedProminent)
    }

    private func start() async {
        failure = nil
        let known = Set(model.devices.map(\.fingerprint))
        do {
            let issued = try await model.control.pairing()
            code = issued
            qr = issued.link.flatMap { QRCode($0.text, fitting: Self.side) }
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

private extension String {
    var chunked: String {
        count == 6 ? "\(prefix(3)) \(suffix(3))" : self
    }
}

private extension CIImage {
    func insettingQuietZone() -> CIImage {
        let quietZoneModules: CGFloat = 4
        let white = CIImage(color: .white).cropped(to: extent.insetBy(dx: -quietZoneModules, dy: -quietZoneModules))
        return composited(over: white)
    }
}

private struct CodeEntry: View {
    let model: DevicesModel
    let device: DeviceRow?
    let back: () -> Void
    let paired: () -> Void
    @State private var address = ""
    @State private var code = ""
    @State private var working = false
    @State private var failure: String?
    @FocusState private var focus: Field?

    private enum Field { case address, code }

    private var target: String { address.trimmingCharacters(in: .whitespaces) }
    private var digits: String { code.filter(\.isNumber) }
    private var ready: Bool {
        device == nil ? !target.isEmpty && (digits.isEmpty || digits.count == 6) : digits.count == 6
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let device {
                Text("Pairing again with \(device.title)")
            } else {
                TextField("Address", text: $address, prompt: Text("Name or address"))
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .address)
                    .disabled(working)
                    .onSubmit(pair)
                    .onChange(of: address) {
                        if let link = PairLink(target) {
                            address = link.address
                            code = link.code
                        }
                    }
            }
            TextField("Code", text: $code, prompt: Text(device == nil ? DeviceWords.codePrompt : DeviceWords.codeRequiredPrompt))
                .font(.title3.monospaced())
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .code)
                .disabled(working)
                .onSubmit(pair)
            DeviceWords.pairHint
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure {
                ErrorLabel(message: failure)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Show Code", action: back)
                    .keyboardShortcut(.cancelAction)
                Button("Pair", action: pair)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready || working)
            }
        }
        .onAppear { focus = device == nil ? .address : .code }
    }

    private func pair() {
        guard ready, !working else { return }
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                if let device {
                    try await model.pairAgain(device, code: digits)
                } else if digits.isEmpty {
                    try await model.pairOverTailscale(target)
                } else {
                    try await model.pair(target, code: digits)
                }
                paired()
            } catch let error as KuraError where error.needsCode && digits.isEmpty {
                failure = "\(target) needs a code."
                focus = .code
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
#endif
