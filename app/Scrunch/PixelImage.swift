import CoreGraphics
import Foundation
import ScrunchCore

/// Turns pixels the decoder helper returned into a `CGImage`. The app never parses clipboard
/// bytes itself (no `NSImage(data:)`, no ImageIO): it only wraps a raw RGBA bitmap.
enum PixelImage {
    /// Nil unless the buffer holds exactly width × height RGBA pixels.
    nonisolated static func make(_ image: DecodedImage) -> CGImage? {
        guard image.isValid, let provider = CGDataProvider(data: image.rgba as CFData) else { return nil }
        return CGImage(
            width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

/// What Compare shows: both images, decoded in the helper.
/// `@unchecked` is safe: both are immutable `CGImage`s, which are thread-safe once made.
struct Comparison: @unchecked Sendable {
    let original: CGImage
    let optimized: CGImage

    @concurrent nonisolated static func decode(original: Data, optimized: Data, engine: any Engine) async -> Comparison? {
        async let before = try? engine.decode(original)
        async let after = try? engine.decode(optimized)
        guard let before = await before, let after = await after,
              let originalImage = PixelImage.make(before), let optimizedImage = PixelImage.make(after) else { return nil }
        return Comparison(original: originalImage, optimized: optimizedImage)
    }
}
