import CoreGraphics
import Foundation
import ImageIO
import Vision

struct Captioner: Sendable {
    static let engine = "vision:2"

    static let maxPixels = 2560
    static let minConfidence: Float = 0.3

    enum Failure: Error, LocalizedError {
        case undecodable
        case recognition(String)

        var errorDescription: String? {
            switch self {
            case .undecodable: "The image can't be decoded"
            case .recognition(let message): "Text recognition failed: \(message)"
            }
        }
    }

    /// One recognized line and where it is, in Vision's coordinates (origin at the
    /// bottom left, 0 to 1).
    struct Line: Equatable, Sendable {
        let text: String
        let box: CGRect
    }

    /// Reads one frame's lines in order. Vision unless a test passes its own.
    let recognize: @Sendable (CGImage) throws -> [String]

    init(recognize: @escaping @Sendable (CGImage) throws -> [String] = Captioner.vision) {
        self.recognize = recognize
    }

    func read(_ data: Data) async throws -> String {
        let frames = Self.frames(data)
        guard !frames.isEmpty else { throw Failure.undecodable }
        var seen = Set<String>()
        var text: [String] = []
        for frame in frames {
            for line in try recognize(frame) where seen.insert(line.lowercased()).inserted {
                text.append(line)
            }
        }
        return text.joined(separator: "\n")
    }

    static func vision(_ image: CGImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            throw Failure.recognition(error.localizedDescription)
        }
        let lines = (request.results ?? []).compactMap { observation -> Line? in
            guard let top = observation.topCandidates(1).first, top.confidence >= Self.minConfidence else { return nil }
            return Line(text: top.string, box: observation.boundingBox)
        }
        return Self.ordered(lines)
    }

    static func frames(_ data: Data) -> [CGImage] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return [] }
        var indices: [Int] = []
        for index in [0, count / 2, count - 1] where !indices.contains(index) { indices.append(index) }
        return indices.compactMap { decode(source, at: $0) }
    }

    private static func decode(_ source: CGImageSource, at index: Int) -> CGImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard max(width, height) > maxPixels else {
            return CGImageSourceCreateImageAtIndex(source, index, nil)
        }
        return CGImageSourceCreateThumbnailAtIndex(
            source, index,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ] as CFDictionary)
    }

    static func ordered(_ lines: [Line]) -> [String] {
        var rows: [[Line]] = []
        for line in lines.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let first = rows.last?.first,
                abs(first.box.midY - line.box.midY) < 0.5 * min(first.box.height, line.box.height)
            {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.box.minX < $1.box.minX } }.map(\.text)
    }
}
