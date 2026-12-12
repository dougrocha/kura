import CoreGraphics
import Foundation
import Testing

@testable import Kura

struct AnimationTests {
    private func frames(_ count: Int, width: Int = 200, height: Int = 100) -> [CGImage] {
        (0..<count).map { index in
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(red: CGFloat(index) / CGFloat(count), green: 0.5, blue: 0.2, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()!
        }
    }

    @Test func aGIFDecodesAtTheSizeAskedWithItsFramesAndDuration() throws {
        let data = try VideoGIF.gif(frames(4), delay: 0.1)
        let animation = try #require(AnimationLoader.decode(data, maxPixel: 50))
        #expect(animation.frames.count == 4)
        #expect(animation.frames.allSatisfy { max($0.width, $0.height) == 50 })
        #expect(abs(animation.duration - 0.4) < 0.001)
        #expect(animation.frame(at: 0.05) === animation.frames[0])
        #expect(animation.frame(at: 0.25) === animation.frames[2])
        #expect(animation.frame(at: 0.45) === animation.frames[0])
    }

    @Test func factsComeFromTheHeaderWithoutPlaying() throws {
        let gif = try #require(ImageFacts.read(VideoGIF.gif(frames(4, width: 120, height: 80), delay: 0.25)))
        #expect(gif.size == CGSize(width: 120, height: 80))
        #expect(abs((gif.duration ?? 0) - 1) < 0.001)
        let still = try #require(ImageFacts.read(VideoGIF.gif(frames(1), delay: 0.1)))
        #expect(still.duration == nil)
    }

    @Test func aSingleFrameImageIsNotAnimated() throws {
        let data = try VideoGIF.gif(frames(1), delay: 0.1)
        #expect(AnimationLoader.decode(data, maxPixel: 50) == nil)
    }

    @Test func aLongAnimationIsShownSmallerToStayWithinTheFrameBudget() throws {
        let data = try VideoGIF.gif(frames(10), delay: 0.1)
        let animation = try #require(AnimationLoader.decode(data, maxPixel: 200, budget: 10 * 4 * 40 * 40))
        #expect(animation.frames.allSatisfy { max($0.width, $0.height) <= 40 })
    }

    @Test func theCacheKeepsTheNewestAnimationsWithinItsLimit() throws {
        let animation = try #require(AnimationLoader.decode(VideoGIF.gif(frames(2), delay: 0.1), maxPixel: 50))
        let cache = AnimationCache(limit: animation.bytes * 2 + 1)
        cache.set(animation, for: "a")
        cache.set(animation, for: "b")
        #expect(cache.get("a") != nil)
        cache.set(animation, for: "c")
        #expect(cache.count == 2)
        #expect(cache.get("b") == nil)
        #expect(cache.get("a") != nil && cache.get("c") != nil)
    }

    @Test func anAnimationBiggerThanTheCacheIsNotKept() throws {
        let animation = try #require(AnimationLoader.decode(VideoGIF.gif(frames(2), delay: 0.1), maxPixel: 50))
        let cache = AnimationCache(limit: animation.bytes - 1)
        cache.set(animation, for: "a")
        #expect(cache.count == 0)
    }
}
