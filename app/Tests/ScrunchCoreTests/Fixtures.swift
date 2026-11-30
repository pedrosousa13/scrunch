import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Fixture {
    /// 64x64 RGBA PNG stored with no deflate compression.
    static let compressible = load("compressible")
    /// 67-byte 1x1 grayscale PNG that cannot get smaller.
    static let minimal = load("minimal")
    /// 256x192 JPEG saved at quality 100, with EXIF: shrinks at every lossy preset.
    static let photoJPEG = load("photo", "jpg")

    /// 64x64 PNG saved by ImageIO, transparent but for a red square in the middle.
    static let transparentPNG = drawTransparent()

    /// 2880x1800 screenshot-like PNG: its quality search runs the whole 1 s budget, in steps
    /// short enough to stop between (#28).
    static let screenshot = drawScreenshot(width: 2880, height: 1800)

    /// 4000x3000 PNG of opaque noise: one Lossless oxipng compression of it takes about 1.2 s
    /// on an M3 Pro, longer than the search can be stopped in (#42).
    static let noise = drawNoise(width: 4000, height: 3000)

    /// `image` saved again by ImageIO as `type`, with a GPS location.
    static func withLocation(_ image: Data, as type: UTType) -> Data {
        let source = CGImageSourceCreateWithData(image as CFData, nil)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        let gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: 38.7, kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 9.1, kCGImagePropertyGPSLongitudeRef: "W",
        ]
        let properties: [CFString: Any] = [kCGImagePropertyGPSDictionary: gps]
        CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Whether ImageIO finds a GPS location in `image`.
    static func hasLocation(_ image: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        return properties[kCGImagePropertyGPSDictionary] != nil
    }

    private static func load(_ name: String, _ ext: String = "png") -> Data {
        let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")!
        return try! Data(contentsOf: url)
    }

    private static func drawTransparent() -> Data {
        let context = CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 16, y: 16, width: 32, height: 32))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Opaque random pixels, which nothing compresses.
    private static func drawNoise(width: Int, height: Int) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let words = context.data!.bindMemory(to: UInt64.self, capacity: width * height / 2)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in 0..<(width * height / 2) {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            words[i] = state
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Text-like rows over a flat background with a gradient strip.
    private static func drawScreenshot(width: Int, height: Int) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in stride(from: 40, to: height - 200, by: 28) {
            for word in stride(from: 60, to: width - 300, by: 97) where (row ^ word) % 5 != 0 {
                context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: CGFloat(word % 255) / 255, alpha: 1))
                context.fill(CGRect(x: word, y: row, width: 40 + (row * word) % 50, height: 14))
            }
        }
        for x in 0..<width {
            context.setFillColor(CGColor(red: CGFloat(x) / CGFloat(width), green: 0.4, blue: 0.8, alpha: 1))
            context.fill(CGRect(x: x, y: height - 150, width: 1, height: 150))
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
