import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol

/// What the inputs the decoder helper reads with ImageIO share: HEIC (#161) and WebP (#162). Each
/// format checks its own container before ImageIO reads it; this opens it, decodes its first
/// image and writes the PNG the engine converts from.
enum ImageIOInput {
    /// Why a file cannot be read, as the helper says it.
    struct Failure: Error {
        let message: String
    }

    /// The engine's limits (`MAX_DIMENSION`, `MAX_PIXELS` in engine/src/lib.rs), checked before
    /// any pixel is decoded.
    static let maximumDimension = 65_535
    static let maximumPixels = 100_000_000

    /// A file opened with ImageIO, its first image not decoded yet.
    struct Opened {
        let source: CGImageSource
        let width: Int
        let height: Int
        /// The file has more than one image, as an image sequence (an animated HEIC) or an animated
        /// WebP has.
        let animated: Bool
    }

    /// Opens `data`, a file in `format` ("HEIC", "WebP") whose container its format has checked.
    static func open(_ data: Data, format: String) throws(Failure) -> Opened {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { throw Failure(message: "not a valid \(format)") }
        guard width <= maximumDimension, height <= maximumDimension, width * height <= maximumPixels else {
            throw Failure(message: "image is \(width)×\(height), too large")
        }
        return Opened(source: source, width: width, height: height, animated: CGImageSourceGetCount(source) > 1)
    }

    static func firstImage(of opened: Opened, format: String) throws(Failure) -> CGImage {
        guard let image = CGImageSourceCreateImageAtIndex(opened.source, 0, nil) else { throw doesNotDecode(format) }
        return image
    }

    static func doesNotDecode(_ format: String) -> Failure {
        Failure(message: "not a valid \(format): the image does not decode")
    }

    /// Decoded pixels: 8-bit RGBA, unpremultiplied, rows top to bottom with no padding, in the
    /// image's own RGB color space (sRGB for any other), as the engine decodes PNG and JPEG; and
    /// that color space's ICC profile. A grayscale image is drawn in sRGB, and so is every
    /// candidate of a HEIC's quality search, which keeps the gray space: the score compares the
    /// two after the same conversion, so it matches what the output shows.
    struct Pixels {
        let rgba: Data
        let width: Int
        let height: Int
        let profile: Data?
    }

    /// `image`'s pixels, stored as they are: the orientation does not turn them.
    static func pixels(of image: CGImage, format: String) throws(Failure) -> Pixels {
        let (width, height) = (image.width, image.height)
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = Data(count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            // Core Graphics keeps premultiplied pixels only.
            let bytes = buffer.bindMemory(to: UInt8.self)
            for start in stride(from: 0, to: bytes.count, by: 4) {
                let alpha = Int(bytes[start + 3])
                guard alpha != 255, alpha != 0 else { continue }
                for channel in start..<start + 3 {
                    bytes[channel] = UInt8(min(255, (Int(bytes[channel]) * 255 + alpha / 2) / alpha))
                }
            }
            return true
        }
        guard drawn else { throw doesNotDecode(format) }
        return Pixels(rgba: rgba, width: width, height: height, profile: space.copyICCData() as Data?)
    }

    /// Whether `image` has an alpha channel, so it may have a pixel that is not fully opaque.
    static func hasAlpha(_ image: CGImage) -> Bool {
        ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    /// The first image of a file that Scrunch may change, or why the file stays as it is: an
    /// animated (or, for HEIC, HDR) file is never shrunk or converted.
    enum Still {
        case image(CGImage, source: CGImageSource)
        case unchanged(ScrunchDecoderProtocol.UnchangedReason)
    }

    /// What shrinking a file found: a smaller file in its format, and whether the image has an
    /// alpha channel (`hasAlpha`); or why the file stays as it is.
    enum Outcome {
        case shrunk(Data, transparent: Bool)
        case unchanged(ScrunchDecoderProtocol.UnchangedReason)
    }

    /// What a conversion starts from: a PNG of the file, or why it stays as it is.
    enum Conversion {
        case png(Data)
        case unchanged(ScrunchDecoderProtocol.UnchangedReason)
    }

    /// `image`, the first image of `source`, as a PNG for the engine to convert into another
    /// format (#159): every pixel as decoded, with the color profile and all the metadata (EXIF,
    /// XMP), which the engine's conversion then keeps or removes by the policy and turns upright
    /// by the orientation.
    static func png(of image: CGImage, source: CGImageSource) throws(Failure) -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, ImageType.png.rawValue as CFString, 1, nil) else {
            throw Failure(message: "cannot convert: no PNG encoder")
        }
        CGImageDestinationAddImageAndMetadata(
            destination, image, CGImageSourceCopyMetadataAtIndex(source, 0, nil), nil
        )
        guard CGImageDestinationFinalize(destination) else { throw Failure(message: "cannot convert: the PNG encoder failed") }
        return output as Data
    }
}
