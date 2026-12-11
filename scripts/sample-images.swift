// Writes sample pictures and GIFs for the screenshots: `swift scripts/sample-images.swift <folder>`.
import AppKit
import ImageIO
import UniformTypeIdentifiers

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func picture(_ index: Int, width: Int, height: Int, frame: Int? = nil) -> CGImage {
    let hue = CGFloat(index) / 12
    let space = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let top = NSColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1).cgColor
    let bottom = NSColor(hue: (hue + 0.1).truncatingRemainder(dividingBy: 1), saturation: 0.85, brightness: 0.55, alpha: 1).cgColor
    let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
    let w = CGFloat(width), h = CGFloat(height), s = min(w, h)
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
    context.setFillColor(NSColor.white.withAlphaComponent(0.85).cgColor)
    if let frame {
        let t = CGFloat(frame) / 12 * 2 * .pi
        let r = s * 0.14
        context.fillEllipse(in: CGRect(x: w / 2 + cos(t) * s * 0.3 - r, y: h / 2 + sin(t) * s * 0.3 - r, width: 2 * r, height: 2 * r))
    } else if index.isMultiple(of: 2) {
        context.fillEllipse(in: CGRect(x: w / 2 - s * 0.25, y: h / 2 - s * 0.25, width: s * 0.5, height: s * 0.5))
    } else {
        context.fill(CGRect(x: w * 0.2, y: h * 0.3, width: w * 0.6, height: h * 0.4))
    }
    return context.makeImage()!
}

func write(_ images: [CGImage], as type: UTType, to name: String) {
    let url = folder.appending(path: name)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, images.count, nil)!
    if type == .gif {
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    }
    for image in images {
        CGImageDestinationAddImage(destination, image, type == .gif ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.08]] as CFDictionary : nil)
    }
    precondition(CGImageDestinationFinalize(destination))
}

// Mixed shapes make the grid uneven, like a real library.
let sizes = [(600, 600), (800, 500), (500, 700), (600, 600), (900, 500), (500, 500), (600, 800), (700, 700), (800, 600), (500, 600)]
let names = ["this-is-fine", "galaxy-brain", "distracted-boyfriend", "surprised-pikachu", "stonks", "drake-yes", "doge", "big-brain", "success-kid", "monkey-puppet"]
write((0..<12).map { picture(0, width: 400, height: 400, frame: $0) }, as: .gif, to: "cat-typing.gif")
for (index, name) in names.enumerated() {
    write([picture(index + 1, width: sizes[index].0, height: sizes[index].1)], as: .png, to: "\(name).png")
}
write((0..<12).map { picture(7, width: 400, height: 300, frame: $0) }, as: .gif, to: "dancing-banana.gif")
