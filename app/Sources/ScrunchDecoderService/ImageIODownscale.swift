import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchEngine

/// The result capsule's minus button (#116) for the formats the helper reads with ImageIO: HEIC,
/// WebP, AVIF and TIFF. The first image is resized with Core Image's Lanczos filter (in Core
/// Image's linear working space, rendered back to the image's color space), then written again
/// in its format as a shrink writes it: a HEIC with ImageIO's HEVC encoder and the engine's
/// quality search, a TIFF with ImageIO's lossless compressions, a WebP or an AVIF with the
/// engine's encoder for it. Every output keeps the **Color profile**,
/// the **Orientation** and the **Metadata** the policy keeps. The output is 8 bits per channel.
/// An animated, multi-page or HDR file, and a CMYK one, is refused rather than flattened.
enum ImageIODownscale {
    /// The output, and its size as it shows: with an orientation that turns the image a quarter
    /// turn, the stored width and height swapped.
    struct Downscaled {
        let data: Data
        let width: Int
        let height: Int
    }

    static func downscale(
        _ data: Data, as format: ImageIOInput.Format, percent: Int, options: OptimizeOptions,
        conversion: DecoderService.Conversion
    ) throws -> Downscaled {
        let (image, source): (CGImage, CGImageSource)
        switch try ImageIOInput.still(data, as: format) {
        case let .image(still, stillSource): (image, source) = (still, stillSource)
        case .unchanged(.hdr): throw cannot("it is an HDR image")
        case .unchanged(.multiPage): throw cannot("it is a multi-page image")
        case .unchanged: throw cannot("it is an animated image")
        }
        let policy = options.metadata
        let metadata = ImageIOInput.metadata(of: source, policy: policy)
        let output: Data
        switch format {
        case .heic:
            output = try HEIC.downscaled(try resized(image, percent: percent), metadata: metadata, policy: policy, quality: options.quality)
        case .tiff:
            let resized = try resized(TIFF.withoutAddedProfile(image, source: source), percent: percent)
            let written = TIFF.compressions.compactMap {
                TIFF.written(resized, compression: $0, metadata: metadata, removeLocation: policy.removeLocation)
            }
            guard let smallest = written.min(by: { $0.count < $1.count }) else { throw cannot("the TIFF encoder failed") }
            output = smallest
        case .webp, .avif:
            // The engine turns the pixels upright by the orientation, as when it shrinks them.
            let png = try ImageIOInput.png(of: resized(image, percent: percent), source: source, policy: policy)
            var options = options
            options.timeBudgetMs = nil
            output = try conversion(png, format == .avif ? .avif : .webP, options)
        }
        let (width, height) = try shownSize(of: output)
        return Downscaled(data: output, width: width, height: height)
    }

    /// `image` at `percent` (1 to 100) of its width and height, rounded to the nearest pixel and
    /// at least 1, as the engine rounds: Lanczos in Core Image's linear working space, rendered
    /// back to the image's color space, 8 bits per channel, with an alpha channel only when
    /// `image` has one.
    static func resized(_ image: CGImage, percent: Int) throws(ImageIOInput.Failure) -> CGImage {
        guard (1...100).contains(percent) else { throw cannot("the scale must be 1 to 100 percent") }
        let scaled = { (side: Int) in max(1, (side * percent + 50) / 100) }
        let (width, height) = (scaled(image.width), scaled(image.height))
        let alpha = ImageIOInput.hasAlpha(image)
        guard let space = image.colorSpace else { throw cannot("the image has no color space") }
        let (format, channels, bitmapInfo): (CIFormat, Int, CGImageAlphaInfo)
        switch space.model {
        case .rgb: (format, channels, bitmapInfo) = (.RGBA8, 4, alpha ? .premultipliedLast : .noneSkipLast)
        case .monochrome where alpha: (format, channels, bitmapInfo) = (.LA8, 2, .premultipliedLast)
        case .monochrome: (format, channels, bitmapInfo) = (.L8, 1, .none)
        default: throw cannot("only RGB and gray images are resized")
        }
        let (scaleX, scaleY) = (Double(width) / Double(image.width), Double(height) / Double(image.height))
        let filter = CIFilter(name: "CILanczosScaleTransform")!
        // Clamped, so the edges are not blended with the transparent pixels around the image.
        filter.setValue(CIImage(cgImage: image).clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(scaleY, forKey: kCIInputScaleKey)
        filter.setValue(scaleX / scaleY, forKey: kCIInputAspectRatioKey)
        guard let output = filter.outputImage else { throw cannot("the resize failed") }
        let bytesPerRow = width * channels
        var pixels = Data(count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { buffer in
            CIContext(options: [.cacheIntermediates: false]).render(
                output, toBitmap: buffer.baseAddress!, rowBytes: bytesPerRow,
                bounds: CGRect(x: 0, y: 0, width: width, height: height), format: format, colorSpace: space
            )
        }
        guard let provider = CGDataProvider(data: pixels as CFData), let resized = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: channels * 8, bytesPerRow: bytesPerRow,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo.rawValue), provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ) else { throw cannot("the resize failed") }
        return resized
    }

    /// The size `image` shows at, by its orientation.
    private static func shownSize(of image: Data) throws(ImageIOInput.Failure) -> (Int, Int) {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw cannot("the output does not read back") }
        let turned = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        return turned ? (height, width) : (width, height)
    }

    private static func cannot(_ reason: String) -> ImageIOInput.Failure {
        ImageIOInput.Failure(message: "cannot downscale: \(reason)")
    }
}
