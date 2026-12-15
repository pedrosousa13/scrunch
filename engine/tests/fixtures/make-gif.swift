// Makes the GIF test fixtures (#131) with ImageIO, which writes every frame whole, as a naive
// encoder does, so a shrunk GIF is smaller.
// - animated.gif: 4 frames of 48 × 32, a red square moving over a still gradient, 0.1, 0.2, 0.3
//   and 0.4 s each, looping twice.
// Fuzz corpus files:
// - animated-8x6.gif: 3 frames of 8 × 6, the last with a clear corner; looping forever.
// - still-8x6.gif: one frame of 8 × 6.
// - truncated.gif: animated-8x6.gif cut in its second frame.
// Usage: swift make-gif.swift <animated.gif> <corpus folder>
// In this repository: app/Tests/ScrunchCoreTests/Fixtures/animated.gif and
// engine/fuzz/corpus/untrusted_input.
import CoreGraphics
import Foundation
import ImageIO

let arguments = CommandLine.arguments

/// A width × height RGBA image: a gradient, an 8-pixel-high red square at `square` (its left
/// edge, a quarter of the height down), and a clear 2 × 2 top-left corner when `clearCorner`.
func frame(width: Int, height: Int, square: Int, clearCorner: Bool = false) -> CGImage {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let at = (y * width + x) * 4
            let side = max(height / 4, 2)
            let inSquare = (square..<square + side).contains(x) && (height / 4..<height / 4 + side).contains(y)
            let color: [UInt8] = inSquare ? [220, 30, 40, 255] : [UInt8(x * 255 / width), UInt8(y * 255 / height), 100, 255]
            pixels[at..<at + 4] = (clearCorner && x < 2 && y < 2) ? [0, 0, 0, 0] : color[...]
        }
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    return CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!
}

/// `frames` as one GIF, each shown for its delay in seconds, looping `loops` times (0: forever).
func gif(_ frames: [(CGImage, Double)], loops: Int) -> Data {
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, "com.compuserve.gif" as CFString, frames.count, nil)!
    let file = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: loops]] as CFDictionary
    CGImageDestinationSetProperties(destination, file)
    for (image, delay) in frames {
        let properties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
    }
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
}

let animated = gif((0..<4).map { (frame(width: 48, height: 32, square: 6 + 8 * $0), 0.1 * Double($0 + 1)) }, loops: 2)
try animated.write(to: URL(fileURLWithPath: arguments[1]))

let corpus = URL(fileURLWithPath: arguments[2])
let small = gif(
    [
        (frame(width: 8, height: 6, square: 0), 0.1),
        (frame(width: 8, height: 6, square: 3), 0.1),
        (frame(width: 8, height: 6, square: 6, clearCorner: true), 0.1),
    ],
    loops: 0
)
try small.write(to: corpus.appending(path: "animated-8x6.gif"))
try gif([(frame(width: 8, height: 6, square: 2), 0)], loops: 0).write(to: corpus.appending(path: "still-8x6.gif"))
// The first frame's image data ends well before two thirds of the file.
try small.prefix(small.count * 2 / 3).write(to: corpus.appending(path: "truncated.gif"))
