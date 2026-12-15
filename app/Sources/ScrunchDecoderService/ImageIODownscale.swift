import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchEngine

/// The result capsule's minus button (#116), its Crop menu (#118) and Maximum size (#119) for the
/// formats the helper reads with ImageIO: HEIC, WebP, AVIF and TIFF. The first image is cropped,
/// then resized with Core Image's Lanczos filter (in Core Image's linear working space, rendered
/// back to the image's color space), then written again in its format as a shrink writes it: a
/// HEIC with ImageIO's HEVC encoder and the engine's quality search, a TIFF with ImageIO's
/// lossless compressions, a WebP or an AVIF with the engine's encoder for it. Every output keeps
/// the **Color profile**, the **Orientation** and the **Metadata** the policy keeps. The output is
/// 8 bits per channel. An animated, multi-page or HDR file, and a CMYK one, is refused rather than
/// flattened.
enum ImageIODownscale {
    /// The output, and its size as it shows: with an orientation that turns the image a quarter
    /// turn, the stored width and height swapped.
    struct Downscaled {
        let data: Data
        let width: Int
        let height: Int
        /// The output has an alpha channel, as a shrink of it reports.
        let transparent: Bool
    }

    /// `longestSide`: Maximum size (#119), the longest side at most this many pixels after the
    /// scale; nil for no limit.
    static func downscale(
        _ data: Data, as format: ImageIOInput.Format, crop: CropRect?, percent: Int, longestSide: Int?,
        options: OptimizeOptions, conversion: DecoderService.Conversion
    ) throws -> Downscaled {
        let (still, source): (CGImage, CGImageSource)
        switch try ImageIOInput.still(data, as: format) {
        case let .image(image, stillSource): (still, source) = (image, stillSource)
        case .unchanged(.hdr): throw cannot("it is an HDR image")
        case .unchanged(.multiPage): throw cannot("it is a multi-page image")
        case .unchanged: throw cannot("it is an animated image")
        }
        var image = still
        if let crop { image = try cropped(still, to: crop, orientation: orientation(of: source)) }
        let policy = options.metadata
        let metadata = ImageIOInput.metadata(of: source, policy: policy)
        let output: Data
        switch format {
        case .heic:
            output = try HEIC.downscaled(
                try resized(image, percent: percent, longestSide: longestSide), metadata: metadata, policy: policy,
                quality: options.quality
            )
        case .tiff:
            let resized = try resized(
                TIFF.withoutAddedProfile(image, source: source), percent: percent, longestSide: longestSide
            )
            let written = TIFF.compressions.compactMap {
                TIFF.written(resized, compression: $0, metadata: metadata, removeLocation: policy.removeLocation)
            }
            guard let smallest = written.min(by: { $0.count < $1.count }) else { throw cannot("the TIFF encoder failed") }
            output = smallest
        case .webp, .avif:
            // The engine turns the pixels upright by the orientation, as when it shrinks them.
            let png = try ImageIOInput.png(
                of: resized(image, percent: percent, longestSide: longestSide), source: source, policy: policy
            )
            var options = options
            options.timeBudgetMs = nil
            output = try conversion(png, format == .avif ? .avif : .webP, options)
        }
        let (width, height) = try readBackSize(of: output)
        return Downscaled(data: output, width: width, height: height, transparent: ImageIOInput.hasAlpha(image))
    }

    /// `image` at `percent` (1 to 100) of its width and height, then with its longest side at
    /// most `longestSide` (#119), the other side in proportion, each rounded to the nearest
    /// pixel and at least 1, as the engine rounds: Lanczos in Core Image's linear working space,
    /// rendered back to the image's color space, 8 bits per channel, with an alpha channel only
    /// when `image` has one.
    static func resized(_ image: CGImage, percent: Int, longestSide: Int?) throws(ImageIOInput.Failure) -> CGImage {
        guard (1...100).contains(percent) else { throw cannot("the scale must be 1 to 100 percent") }
        if let longestSide, longestSide < 1 { throw cannot("the maximum size must be at least 1 pixel") }
        let scaled = { (side: Int) in max(1, (side * percent + 50) / 100) }
        var (width, height) = (scaled(image.width), scaled(image.height))
        if let longestSide, max(width, height) > longestSide {
            let longest = max(width, height)
            let capped = { (side: Int) in max(1, (side * longestSide + longest / 2) / longest) }
            (width, height) = (capped(width), capped(height))
        }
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

    /// The size `data`, a file in `format`, shows at by its orientation (#118): a crop is in this
    /// size. Read from its properties; the image is not decoded.
    static func shownSize(of data: Data, as format: ImageIOInput.Format) throws(ImageIOInput.Failure) -> (Int, Int) {
        let opened = try ImageIOInput.open(data, as: format)
        return isSideways(orientation(of: opened.source)) ? (opened.height, opened.width) : (opened.width, opened.height)
    }

    /// The orientation of the first image of `source`, 1 to 8; 1 when it has none.
    private static func orientation(of source: CGImageSource) -> Int {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
        return (1...8).contains(orientation) ? orientation : 1
    }

    /// Whether `orientation` turns the image a quarter turn, so it shows with its sides swapped.
    private static func isSideways(_ orientation: Int) -> Bool {
        (5...8).contains(orientation)
    }

    /// The stored pixels of `image` that `crop`, in the image as it shows by `orientation`,
    /// covers, as the engine crops a PNG or JPEG. Refuses a crop that is empty or not inside
    /// the image.
    static func cropped(_ image: CGImage, to crop: CropRect, orientation: Int) throws(ImageIOInput.Failure) -> CGImage {
        let (width, height) = (image.width, image.height)
        let (x, y, w, h) = (Int(crop.x), Int(crop.y), Int(crop.width), Int(crop.height))
        let (shownWidth, shownHeight) = isSideways(orientation) ? (height, width) : (width, height)
        guard w > 0, h > 0, x + w <= shownWidth, y + h <= shownHeight else {
            throw cannot("the crop is not inside the image")
        }
        // Where the shown rectangle is in the stored pixels: each orientation's turn or mirror,
        // undone.
        let stored = switch orientation {
        case 2: (width - x - w, y, w, h)
        case 3: (width - x - w, height - y - h, w, h)
        case 4: (x, height - y - h, w, h)
        case 5: (y, x, h, w)
        case 6: (y, height - x - w, h, w)
        case 7: (width - y - h, height - x - w, h, w)
        case 8: (width - y - h, x, h, w)
        default: (x, y, w, h)
        }
        guard let cropped = image.cropping(to: CGRect(x: stored.0, y: stored.1, width: stored.2, height: stored.3)) else {
            throw cannot("the crop failed")
        }
        return cropped
    }

    /// The size the downscaled `output` shows at, by its orientation, read back from it.
    private static func readBackSize(of output: Data) throws(ImageIOInput.Failure) -> (Int, Int) {
        guard let source = CGImageSourceCreateWithData(output as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw cannot("the output does not read back") }
        return isSideways(orientation(of: source)) ? (height, width) : (width, height)
    }

    private static func cannot(_ reason: String) -> ImageIOInput.Failure {
        ImageIOInput.Failure(message: "cannot downscale: \(reason)")
    }
}
