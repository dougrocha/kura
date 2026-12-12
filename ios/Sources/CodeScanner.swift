import AVFoundation
import SwiftUI
import VisionKit

struct CodeScanner: View {
    /// Where to look for codes, in this view's coordinates; the rest of the picture is ignored.
    var region: CGRect = .zero
    let found: (PairLink) -> Void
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
        Camera(region: region, found: found, failed: failed)
            .accessibilityLabel("Camera")
    }
}

private struct Camera: UIViewControllerRepresentable {
    let region: CGRect
    let found: (PairLink) -> Void
    let failed: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    // Scanning starts only once the region is in place, so a code outside the brackets can't pair before layout.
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
        let found: (PairLink) -> Void
        let failed: (String) -> Void
        private var done = false
        var started = false

        init(found: @escaping (PairLink) -> Void, failed: @escaping (String) -> Void) {
            self.found = found
            self.failed = failed
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            failed("The camera stopped: \(error.localizedDescription)")
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in items where !done {
                guard let text = code.payloadStringValue, let link = PairLink(text) else { continue }
                done = true
                scanner.stopScanning()
                found(link)
            }
        }
    }
}
