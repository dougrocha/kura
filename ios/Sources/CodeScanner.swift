import AVFoundation
import SwiftUI
import VisionKit

/// The live camera, reading pairing QR codes. It reports the first Kura code it sees and ignores any other.
struct CodeScanner: View {
    let found: (PairLink) -> Void

    enum Access: Equatable {
        case ready, ask, off, none

        var canScan: Bool { self == .ready || self == .ask }
    }

    static var access: Access {
        guard DataScannerViewController.isSupported else { return .none }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: return .ask
        case .authorized where DataScannerViewController.isAvailable: return .ready
        default: return .off
        }
    }

    static func requestAccess() async -> Access {
        if access == .ask { _ = await AVCaptureDevice.requestAccess(for: .video) }
        return access
    }

    var body: some View {
        Camera(found: found)
            .accessibilityLabel("Camera")
    }
}

private struct Camera: UIViewControllerRepresentable {
    let found: (PairLink) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (PairLink) -> Void
        private var done = false

        init(found: @escaping (PairLink) -> Void) { self.found = found }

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
