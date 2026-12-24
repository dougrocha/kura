import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum VideoGIF {
    static let maxSeconds = 15.0
    static let fps = 12.0
    static let maxSide: CGFloat = 480

    static func isVideo(_ file: URL) -> Bool {
        UTType(filenameExtension: file.pathExtension)?.conforms(to: .movie) ?? false
    }

    static func make(from file: URL) async throws -> Data {
        let asset = AVURLAsset(url: file)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw KuraError(code: "unsupported_format", message: "That video has no picture to turn into a GIF")
        }
        let seconds = min(try await asset.load(.duration).seconds, maxSeconds)
        guard seconds.isFinite, seconds > 0 else {
            throw KuraError(code: "unsupported_format", message: "That video is empty")
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSide, height: maxSide)
        let slot = CMTime(seconds: 0.5 / fps, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = slot
        generator.requestedTimeToleranceAfter = slot

        let count = max(1, Int((seconds * fps).rounded(.down)))
        let times = (0..<count).map { CMTime(seconds: Double($0) / fps, preferredTimescale: 600) }
        var frames: [CGImage] = []
        for await result in generator.images(for: times) {
            if let image = try? result.image { frames.append(image) }
        }
        guard !frames.isEmpty else {
            throw KuraError(code: "unsupported_format", message: "Couldn't read any frames from that video")
        }
        return try gif(frames, delay: 1 / fps)
    }

    static func gif(_ frames: [CGImage], delay: Double) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, frames.count, nil)
        else { throw KuraError(code: "internal", message: "Couldn't create a GIF") }
        let loop = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
        CGImageDestinationSetProperties(destination, loop as CFDictionary)
        let frame = [kCGImagePropertyGIFDictionary: [
            kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay,
        ]]
        for image in frames {
            CGImageDestinationAddImage(destination, image, frame as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw KuraError(code: "internal", message: "Couldn't write the GIF")
        }
        return data as Data
    }
}
