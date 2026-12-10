import ImageIO
import SwiftUI
import UIKit

struct AnimatedImage: View {
    let data: Data
    @State private var decoded: Decoded?

    var body: some View {
        Group {
            if let image = decoded?.image {
                FrameView(image: image)
            } else {
                Color.clear.frame(height: 200)
            }
        }
        .task(id: data) {
            let data = data
            decoded = await Task.detached(priority: .userInitiated) { Decoded(data: data) }.value
        }
    }
}

private struct Decoded: @unchecked Sendable {
    let image: UIImage

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else {
            guard let image = UIImage(data: data) else { return nil }
            self.image = image
            return
        }
        var frames: [UIImage] = []
        var total = 0.0
        for index in 0..<count {
            guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            frames.append(UIImage(cgImage: frame))
            total += Self.delay(source, index)
        }
        guard !frames.isEmpty else { return nil }
        guard let animated = UIImage.animatedImage(with: frames, duration: total) else {
            self.image = frames[0]
            return
        }
        self.image = animated
    }

    private static func delay(_ source: CGImageSource, _ index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let candidates: [(CFString, CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
        ]
        for (dictionary, unclamped, clamped) in candidates {
            guard let inner = properties?[dictionary] as? [CFString: Any] else { continue }
            let value = (inner[unclamped] as? Double) ?? (inner[clamped] as? Double) ?? 0
            return value < 0.02 ? 0.1 : value
        }
        return 0.1
    }
}

private struct FrameView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        view.image = image
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIImageView, context: Context) -> CGSize? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let width = proposal.width ?? size.width
        return CGSize(width: width, height: width * size.height / size.width)
    }
}
