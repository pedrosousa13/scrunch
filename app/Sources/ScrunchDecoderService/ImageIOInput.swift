import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchEngine

/// What the inputs the decoder helper reads with ImageIO share: HEIC (#161), WebP (#162), AVIF
/// (#163) and TIFF (#164). This checks the container with the format's own check
/// (`HEIC.topLevelBoxesFit`, which AVIF's ISO base media file shares, `WebP.chunksFit` and
/// `TIFF.firstDirectoryFits`), opens it with ImageIO, decodes its first image and writes the PNG
/// the engine converts from.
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
        /// The file has more than one image, as an image sequence (an animated HEIC or AVIF), an
        /// animated WebP or a multi-page TIFF has.
        let hasManyImages: Bool
    }

    /// An input format the helper reads with ImageIO.
    enum Format {
        case heic
        case webp
        case avif
        case tiff

        /// The format's name in the helper's messages.
        var name: String {
            switch self {
            case .heic: "HEIC"
            case .webp: "WebP"
            case .avif: "AVIF"
            case .tiff: "TIFF"
            }
        }

        /// Whether `data`'s container is whole, by the format's own check.
        func containerFits(_ data: Data) -> Bool {
            switch self {
            case .heic, .avif: HEIC.topLevelBoxesFit(data)
            case .webp: WebP.chunksFit(data)
            case .tiff: TIFF.firstDirectoryFits(data)
            }
        }

        /// Whether `image`, the first image of `source`, is HDR: checked for a HEIC, an AVIF and a
        /// TIFF (a gain map, or a PQ or HLG profile). A WebP is never HDR.
        func isHDR(_ source: CGImageSource, _ image: CGImage) -> Bool {
            switch self {
            case .heic, .avif, .tiff: HEIC.isHDR(source, image)
            case .webp: false
            }
        }

        /// Why a file with more than one image stays as it is: a TIFF's are pages, the other
        /// formats' are frames.
        var manyImagesReason: ScrunchDecoderProtocol.UnchangedReason {
            switch self {
            case .heic, .webp, .avif: .animated
            case .tiff: .multiPage
            }
        }
    }

    /// The input format `data` is in when ImageIO reads it, HEIC, WebP, AVIF or TIFF, by its
    /// signature: the one place each request decides. Nil for any other, which the engine reads:
    /// PNG, JPEG, GIF (#131) and PDF (#134).
    static func format(of data: Data) -> Format? {
        switch ImageType(signatureOf: data) {
        case .heic: .heic
        case .webp: .webp
        case .avif: .avif
        case .tiff: .tiff
        // A video (#125) never comes as bytes: the engine refuses it.
        case .png, .jpeg, .gif, .pdf, .mp4, .mov, .wav, .aiff, .flac, .mp3, .m4a, .webm, nil: nil
        }
    }

    /// Opens `data`, a file in `format`, once its container is checked: ImageIO decodes a cut
    /// short file without an error, the missing part gray, and such a file must not be written
    /// over its original.
    static func open(_ data: Data, as format: Format) throws(Failure) -> Opened {
        guard format.containerFits(data) else { throw Failure(message: "not a valid \(format.name): the file is cut short") }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              // A camera raw file (DNG, NEF, CR2) has a TIFF header too: ImageIO reads it as raw,
              // and it is not a TIFF to write again.
              format != .tiff || CGImageSourceGetType(source) as String? == ImageType.tiff.rawValue,
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { throw Failure(message: "not a valid \(format.name)") }
        guard width <= maximumDimension, height <= maximumDimension, width * height <= maximumPixels else {
            throw Failure(message: "image is \(width)×\(height), too large")
        }
        return Opened(source: source, width: width, height: height, hasManyImages: CGImageSourceGetCount(source) > 1)
    }

    /// The first image of `opened`, decoded.
    static func firstImage(of opened: Opened, format: Format) throws(Failure) -> CGImage {
        guard let image = CGImageSourceCreateImageAtIndex(opened.source, 0, nil) else { throw doesNotDecode(format) }
        return image
    }

    /// The failure for a file in `format` whose image ImageIO cannot decode.
    static func doesNotDecode(_ format: Format) -> Failure {
        Failure(message: "not a valid \(format.name): the image does not decode")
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

    /// The first image of `data`, a file in `format`, stored as it is: the orientation does not
    /// turn it.
    static func pixels(of data: Data, as format: Format) throws(Failure) -> Pixels {
        try pixels(of: firstImage(of: open(data, as: format), format: format), format: format)
    }

    /// `image`'s pixels, stored as they are: the orientation does not turn them.
    static func pixels(of image: CGImage, format: Format) throws(Failure) -> Pixels {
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
    /// animated or multi-page (or, for HEIC, AVIF and TIFF, HDR) file is never shrunk or converted.
    enum Still {
        case image(CGImage, source: CGImageSource)
        case unchanged(ScrunchDecoderProtocol.UnchangedReason)
    }

    /// The first image of `data`, a file in `format`, that Scrunch may change, or why the file
    /// stays as it is: an animated or multi-page file, or an HDR HEIC, AVIF or TIFF, would lose
    /// frames, pages or range.
    static func still(_ data: Data, as format: Format) throws(Failure) -> Still {
        let opened = try open(data, as: format)
        if opened.hasManyImages { return .unchanged(format.manyImagesReason) }
        let image = try firstImage(of: opened, format: format)
        if format.isHDR(opened.source, image) { return .unchanged(.hdr) }
        return .image(image, source: opened.source)
    }

    /// What shrinking a file found: a smaller file in its format, and whether the image has an
    /// alpha channel (`hasAlpha`); or why the file stays as it is.
    enum Outcome {
        case shrunk(Data, transparent: Bool)
        case unchanged(ScrunchDecoderProtocol.UnchangedReason)
    }

    /// Shrinks a WebP (#162) or an AVIF (#163) and keeps its format, with the engine's conversion
    /// (`conversion`) to it at `options`, from a lossless PNG of the decoded image: ImageIO does
    /// not write WebP, and the engine's encoders are libwebp and ravif. WebP is lossless for a
    /// graphic and at Lossless, with the preset's SSIMULACRA2 quality search for a photo, as for a
    /// PNG saved as WebP (#159); AVIF has the quality search at Balanced and Smallest. At Lossless
    /// an AVIF stays as it is: ravif has no lossless mode, and ImageIO cannot rewrite an AVIF's
    /// metadata without decoding it ("not supported for lossless metadata modification"), so
    /// there is no lossless step, as there is for a HEIC. It keeps the **Color profile**, the
    /// **Metadata** the policy keeps, and the **Orientation**, the pixels turned upright. The
    /// result only when it is smaller than `data`. The time spent making the PNG comes off the
    /// budget.
    static func optimize(
        _ data: Data, as format: Format, options: OptimizeOptions, conversion: DecoderService.Conversion
    ) throws -> Outcome {
        let start = ContinuousClock.now
        switch try still(data, as: format) {
        case let .unchanged(reason): return .unchanged(reason)
        case .image where format == .avif && options.quality == .lossless:
            return .unchanged(.alreadyOptimal)
        case let .image(image, source):
            let png = try png(of: image, source: source, policy: options.metadata)
            var options = options
            let spent = UInt64((ContinuousClock.now - start) / .milliseconds(1))
            options.timeBudgetMs = options.timeBudgetMs.map { $0 > spent ? $0 - spent : 0 }
            let output = try conversion(png, format == .avif ? .avif : .webP, options)
            guard output.count < data.count else { return .unchanged(.alreadyOptimal) }
            return .shrunk(output, transparent: hasAlpha(image))
        }
    }

    /// What a conversion starts from: a PNG of the file, or why it stays as it is.
    enum Conversion {
        case png(Data)
        case unchanged(ScrunchDecoderProtocol.UnchangedReason)
    }

    /// The first image of `data`, a file in `format`, as a PNG for the engine to convert into
    /// another format (#159), or why the file stays as it is (`still`): every pixel as decoded,
    /// with the color profile and the metadata `policy` keeps (`metadata`), which the engine's
    /// conversion turns upright by the orientation.
    static func png(
        of data: Data, as format: Format, policy: ScrunchEngine.MetadataPolicy
    ) throws -> Conversion {
        switch try still(data, as: format) {
        case let .image(image, source): return .png(try png(of: image, source: source, policy: policy))
        case let .unchanged(reason): return .unchanged(reason)
        }
    }

    /// `image`, the first image of `source`, as a PNG with the metadata `policy` keeps: the
    /// location is removed here tag by tag, as ImageIO writes the EXIF into the XMP too, and the
    /// engine would otherwise drop the whole XMP for the location in it.
    static func png(of image: CGImage, source: CGImageSource, policy: ScrunchEngine.MetadataPolicy) throws(Failure) -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, ImageType.png.rawValue as CFString, 1, nil) else {
            throw Failure(message: "cannot convert: no PNG encoder")
        }
        CGImageDestinationAddImageAndMetadata(destination, image, metadata(of: source, policy: policy), nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure(message: "cannot convert: the PNG encoder failed") }
        return output as Data
    }

    /// The metadata of the first image that `policy` keeps, with its orientation always. The
    /// **Location** is every tag whose name has "GPS" in it: EXIF's GPS data, wherever ImageIO
    /// reads it, also nested in an XMP structure or list. The color profile is in the image, not
    /// in this metadata.
    static func metadata(of source: CGImageSource, policy: ScrunchEngine.MetadataPolicy) -> CGImageMetadata {
        let kept = CGImageMetadataCreateMutable()
        if let original = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
            CGImageMetadataEnumerateTagsUsingBlock(original, nil, nil) { path, tag in
                let keptTag = isLocation(tag)
                    ? (policy.removeLocation ? nil : tag)
                    : (policy.keepOther ? (policy.removeLocation ? withoutLocation(tag) : tag) : nil)
                if let keptTag { CGImageMetadataSetTagWithPath(kept, nil, path, keptTag) }
                return true
            }
        }
        // Always set, so the metadata is never empty: ImageIO would keep all of the original's.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
        CGImageMetadataSetValueMatchingImageProperty(
            kept, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, orientation as CFNumber
        )
        return kept
    }

    static func isLocation(_ tag: CGImageMetadataTag) -> Bool {
        (CGImageMetadataTagCopyName(tag) as String?)?.uppercased().contains("GPS") ?? false
    }

    /// `tag` with every location tag inside it removed, at any depth; nil when it is one. A
    /// structure or list is made again from what it keeps: ImageIO crashes when it removes a
    /// nested tag by its path.
    static func withoutLocation(_ tag: CGImageMetadataTag) -> CGImageMetadataTag? {
        if isLocation(tag) { return nil }
        let type = CGImageMetadataTagGetType(tag)
        let value: CFTypeRef
        switch type {
        case .structure:
            guard let fields = CGImageMetadataTagCopyValue(tag) as? [String: AnyObject] else { return tag }
            value = fields.compactMapValues { field in metadataTag(field).map { withoutLocation($0) } ?? field } as CFDictionary
        case .arrayOrdered, .arrayUnordered, .alternateArray, .alternateText:
            guard let items = CGImageMetadataTagCopyValue(tag) as? [AnyObject] else { return tag }
            value = items.compactMap { item in metadataTag(item).map { withoutLocation($0) } ?? item } as CFArray
        default:
            return tag
        }
        guard let namespace = CGImageMetadataTagCopyNamespace(tag), let prefix = CGImageMetadataTagCopyPrefix(tag),
              let name = CGImageMetadataTagCopyName(tag)
        else { return nil }
        return CGImageMetadataTagCreate(namespace, prefix, name, type, value)
    }

    /// `object` as a metadata tag, when it is one.
    private static func metadataTag(_ object: AnyObject) -> CGImageMetadataTag? {
        CFGetTypeID(object) == CGImageMetadataTagGetTypeID() ? (object as! CGImageMetadataTag) : nil
    }
}
