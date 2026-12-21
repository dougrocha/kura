import AVFoundation
import SwiftUI
import VisionKit

struct CodeScanner: View {
    let found: (ScannedCode) -> Void
    var failed: (String) -> Void = { _ in }

    enum Access: Equatable {
        /// `off`: the person said no, and Settings can change that. `blocked`: Screen Time, device management or
        /// something else on the phone keeps the camera from Kura, and Kura's settings can't.
        case ready, ask, off, blocked, none
    }

    static var access: Access {
        guard DataScannerViewController.isSupported else { return .none }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: return .ask
        case .denied: return .off
        case .authorized where DataScannerViewController.isAvailable: return .ready
        default: return .blocked
        }
    }

    static func requestAccess() async -> Access {
        if access == .ask { _ = await AVCaptureDevice.requestAccess(for: .video) }
        return access
    }

    var body: some View {
        GeometryReader { geometry in
            Camera(region: CGRect(origin: .zero, size: geometry.size), found: found, failed: failed)
        }
        .accessibilityLabel("Camera")
    }
}

private struct Camera: UIViewControllerRepresentable {
    let region: CGRect
    let found: (ScannedCode) -> Void
    let failed: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced, isHighlightingEnabled: false)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        guard !region.isEmpty else { return }
        if scanner.regionOfInterest != region { scanner.regionOfInterest = region }
        guard !context.coordinator.started else { return }
        context.coordinator.started = true
        do {
            try scanner.startScanning()
        } catch {
            Task { @MainActor in failed("The camera couldn't start: \(error.localizedDescription)") }
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found, failed: failed) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (ScannedCode) -> Void
        let failed: (String) -> Void
        private var done = false
        var started = false

        init(found: @escaping (ScannedCode) -> Void, failed: @escaping (String) -> Void) {
            self.found = found
            self.failed = failed
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            failed("The camera stopped: \(error.localizedDescription)")
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in items where !done {
                guard let text = code.payloadStringValue, text.lowercased().hasPrefix("kura://pair") else { continue }
                done = true
                scanner.stopScanning()
                let from = code.bounds.topLeft, to = code.bounds.topRight, end = code.bounds.bottomRight
                found(ScannedCode(
                    link: text, center: CGPoint(x: (from.x + end.x) / 2, y: (from.y + end.y) / 2),
                    side: hypot(to.x - from.x, to.y - from.y), angle: .radians(atan2(to.y - from.y, to.x - from.x))))
            }
        }
    }
}
