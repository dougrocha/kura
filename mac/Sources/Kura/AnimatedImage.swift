import ImageIO
import SwiftUI

extension KuraImage {
    var isAnimatable: Bool { mimeType == "image/gif" || mimeType == "image/webp" }

    var showsGIFBadge: Bool {
        mimeType == "image/gif" || (isAnimatable && AnimationLoader.shared.any(hash)?.frames.isEmpty == false)
    }
}

@MainActor
enum PixelSize {
    private static var known: [String: CGSize] = [:]

    nonisolated static func of(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return CGSize(width: width, height: height)
    }

    static func load(_ image: KuraImage, client: KuraClient?) async -> CGSize? {
        if let hit = known[image.hash] { return hit }
        guard let client, let data = try? await client.file(image) else { return nil }
        let size = await Task.detached(priority: .utility) { PixelSize.of(data) }.value
        known[image.hash] = size
        return size
    }
}

struct Animation: @unchecked Sendable {
    var hash = ""
    let frames: [CGImage]
    let delays: [Double]

    var duration: Double { delays.reduce(0, +) }
    var minDelay: Double { delays.min() ?? 0.1 }
    var bytes: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }

    func frame(at time: Double) -> CGImage? {
        guard !frames.isEmpty, duration > 0 else { return frames.first }
        var left = time.truncatingRemainder(dividingBy: duration)
        for (frame, delay) in zip(frames, delays) {
            if left < delay { return frame }
            left -= delay
        }
        return frames.last
    }
}

final class AnimationCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(key: String, animation: Animation, cost: Int)] = []
    let limit: Int

    init(limit: Int) { self.limit = limit }

    var count: Int { lock.withLock { entries.count } }

    func get(_ key: String) -> Animation? {
        lock.withLock {
            guard let at = entries.firstIndex(where: { $0.key == key }) else { return nil }
            entries.append(entries.remove(at: at))
            return entries.last?.animation
        }
    }

    func any(_ hash: String) -> Animation? {
        lock.withLock { entries.first { $0.key.hasPrefix(hash + "@") }?.animation }
    }

    func set(_ animation: Animation, for key: String) {
        let cost = animation.bytes
        guard cost <= limit else { return }
        lock.withLock {
            entries.removeAll { $0.key == key }
            entries.append((key, animation, cost))
            while entries.reduce(0, { $0 + $1.cost }) > limit { entries.removeFirst() }
        }
    }
}

enum AnimationLoader {
    static let frameBudget = 48 << 20
    static let shared = AnimationCache(limit: 96 << 20)

    static func load(_ image: KuraImage, client: KuraClient?, maxPixel: Int, budget: Int = frameBudget) async -> Animation? {
        let key = "\(image.hash)@\(maxPixel)/\(budget)"
        if let hit = shared.get(key) { return hit.frames.isEmpty ? nil : hit }
        guard let client, let data = try? await client.file(image) else { return nil }
        let decoded = await Task.detached(priority: .userInitiated) { decode(data, maxPixel: maxPixel, budget: budget) }.value
        var result = decoded ?? Animation(frames: [], delays: [])
        result.hash = image.hash
        shared.set(result, for: key)
        return decoded == nil ? nil : result
    }

    static func decode(_ data: Data, maxPixel: Int, budget: Int = frameBudget) -> Animation? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }
        let side = min(maxPixel, Int((Double(budget) / Double(4 * count)).squareRoot()))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(side, 16),
        ]
        var frames: [CGImage] = []
        var delays: [Double] = []
        for index in 0..<count {
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { continue }
            frames.append(frame)
            delays.append(delay(source, index))
        }
        return frames.count > 1 ? Animation(frames: frames, delays: delays) : nil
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

struct AnimatedImage<Still: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    #else
    private let appearsActive = true
    #endif
    let image: KuraImage
    let client: KuraClient?
    let maxPixel: Int
    let playing: Bool
    let fill: Bool
    let badgeInset: CGFloat?
    let compactBadge: Bool
    let togglable: Bool
    let autoplay: Bool
    let budget: Int
    let loaded: ((Animation) -> Void)?
    let still: Still
    @State private var animation: Animation?
    @State private var started = Date()
    @State private var choice: Bool?
    @State private var glyph: String?
    @State private var flashes = 0

    init(
        _ image: KuraImage, client: KuraClient?, maxPixel: Int, playing: Bool, fill: Bool = false,
        badgeInset: CGFloat? = nil, compactBadge: Bool = false, togglable: Bool = false, autoplay: Bool = true,
        budget: Int = AnimationLoader.frameBudget, loaded: ((Animation) -> Void)? = nil,
        @ViewBuilder still: () -> Still
    ) {
        self.image = image
        self.client = client
        self.maxPixel = maxPixel
        self.playing = playing
        self.fill = fill
        self.badgeInset = badgeInset
        self.compactBadge = compactBadge
        self.togglable = togglable
        self.autoplay = autoplay
        self.budget = budget
        self.loaded = loaded
        self.still = still()
    }

    private var shows: Bool {
        playing && appearsActive && (choice ?? autoplay) && animation?.hash == image.hash
    }

    var body: some View {
        still
            .overlay {
                if shows, let animation {
                    TimelineView(.animation(minimumInterval: max(animation.minDelay, 1.0 / 60))) { context in
                        if let frame = animation.frame(at: context.date.timeIntervalSince(started)) {
                            if fill {
                                Color.clear.overlay { Image(decorative: frame, scale: 1).resizable().scaledToFill() }.clipped()
                            } else {
                                Image(decorative: frame, scale: 1).resizable().scaledToFit()
                            }
                        }
                    }
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeIn(duration: 0.12), value: shows)
            .overlay(alignment: .bottomLeading) {
                if let badgeInset, image.showsGIFBadge {
                    GIFBadge(compact: compactBadge)
                        .padding(badgeInset)
                        .opacity(shows && !togglable ? 0 : 1)
                        .animation(.easeOut(duration: 0.15), value: shows)
                }
            }
            .overlay {
                if let glyph {
                    Image(systemName: glyph)
                        .font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48)
                        #if os(macOS)
                        .background(.regularMaterial, in: .circle)
                        #else
                        .glassEffect(.regular, in: .circle)
                        #endif
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .animation(.easeOut(duration: 0.18), value: glyph)
            .contentShape(.rect)
            .gesture(TapGesture().onEnded(toggle), isEnabled: togglable)
            .task(id: flashes) {
                guard glyph != nil else { return }
                try? await Task.sleep(for: .milliseconds(650))
                if !Task.isCancelled { glyph = nil }
            }
            .task(id: "\(image.hash) \(playing)") {
                guard playing, image.isAnimatable else { return }
                if animation?.hash != image.hash {
                    animation = await AnimationLoader.load(image, client: client, maxPixel: maxPixel, budget: budget)
                }
                if let animation, animation.hash == image.hash { loaded?(animation) }
            }
            .onChange(of: shows) { started = Date() }
            .onChange(of: image.hash) {
                choice = nil
                glyph = nil
            }
    }

    private func toggle() {
        guard image.showsGIFBadge else { return }
        let play = !shows
        choice = play
        glyph = play ? "play.fill" : "pause.fill"
        flashes += 1
    }
}

struct CopyPlaying<Content: View>: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let image: KuraImage
    let content: (Bool) -> Content
    @State private var until: Date?

    init(_ image: KuraImage, @ViewBuilder content: @escaping (Bool) -> Content) {
        self.image = image
        self.content = content
    }

    var body: some View {
        content(until != nil)
            .task(id: library.lastCopy) {
                guard let copy = library.lastCopy, copy.hash == image.hash, image.isAnimatable, !reduceMotion,
                    -copy.at.timeIntervalSinceNow < 1
                else { return }
                let seconds = min(3, AnimationLoader.shared.any(image.hash)?.duration ?? 3)
                let end = Date().addingTimeInterval(seconds)
                until = end
                try? await Task.sleep(for: .seconds(seconds))
                if until == end { until = nil }
            }
    }
}

struct GIFBadge: View {
    var compact = false

    var body: some View {
        Text("GIF")
            .font(compact ? .system(size: 8, weight: .bold) : .caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 3.5 : 6)
            .padding(.vertical, compact ? 1 : 2.5)
            .background(.black.opacity(0.55), in: .capsule)
            .accessibilityHidden(true)
    }
}

extension View {
    func animatedBadge(_ animated: Bool, inset: CGFloat = 4) -> some View {
        overlay(alignment: .bottomLeading) {
            if animated { GIFBadge().padding(inset) }
        }
    }
}
