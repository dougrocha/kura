// window-image <window-number> <png>: one window's image, even on another Space or with a sheet open, where screencapture fails.
import AppKit

typealias CreateImage = @convention(c) (CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption) -> Unmanaged<CGImage>?

guard CommandLine.arguments.count == 3, let window = CGWindowID(CommandLine.arguments[1]) else {
    fatalError("usage: window-image <window-number> <png>")
}
func fail(_ why: String) -> Never {
    FileHandle.standardError.write(Data("window-image: \(why)\n".utf8))
    exit(1)
}
// The SDK hides this call and offers ScreenCaptureKit, which is what screencapture uses.
guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else {
    fail("this macOS no longer has CGWindowListCreateImage")
}
let createImage = unsafeBitCast(symbol, to: CreateImage.self)
guard let image = createImage(.null, .optionIncludingWindow, window, .boundsIgnoreFraming)?.takeRetainedValue() else {
    fail("no image of window \(window): is Screen Recording allowed for this terminal?")
}
let bitmap = NSBitmapImageRep(cgImage: image)
guard bitmap.colorAt(x: image.width / 2, y: image.height / 2)?.alphaComponent != 0 else { fail("the image is blank: is the display asleep?") }
guard let png = bitmap.representation(using: .png, properties: [:]) else { fail("couldn't encode the PNG") }
do { try png.write(to: URL(filePath: CommandLine.arguments[2])) } catch { fail("\(error.localizedDescription)") }
