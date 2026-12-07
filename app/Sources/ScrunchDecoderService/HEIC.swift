import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchEngine

/// HEIC input (#161), read with ImageIO. It runs in the decoder helper only, as every decode of
/// untrusted bytes does (ADR-0001, #156): the app reads only the file type box in the first 64
/// bytes (`ImageType(signatureOf:)`), never the image.
enum HEIC {
    /// Whether `data` takes the HEIC path, by its signature: the one place each request decides.
    static func isInput(_ data: Data) -> Bool { ImageType(signatureOf: data) == .heic }

    static func open(_ data: Data) throws(ImageIOInput.Failure) -> ImageIOInput.Opened {
        // ImageIO decodes a truncated HEIC without an error, the missing part gray: such a file
        // must not be written over its original.
        guard topLevelBoxesFit(data) else { throw ImageIOInput.Failure(message: "not a valid HEIC: the file is cut short") }
        return try ImageIOInput.open(data, format: "HEIC")
    }

    /// Whether the file's top-level boxes (ISO/IEC 14496-12) end exactly at the end of `data`,
    /// none cut short, and one of them is the media data box ("mdat"), which holds the image
    /// data: a file cut right before it has whole boxes, and ImageIO reads it without an error,
    /// all gray. Reads only the box headers.
    static func topLevelBoxesFit(_ data: Data) -> Bool {
        let indices = data.indices
        func number(_ start: Int, _ count: Int) -> UInt64 {
            data[(data.startIndex + start)..<(data.startIndex + start + count)].bigEndianValue
        }
        var offset = 0
        var mediaData = false
        while offset < indices.count {
            guard indices.count - offset >= 8 else { return false }
            var size = number(offset, 4)
            mediaData = mediaData || number(offset + 4, 4) == 0x6D64_6174  // "mdat"
            if size == 1 {
                guard indices.count - offset >= 16 else { return false }
                size = number(offset + 8, 8)
                guard size >= 16 else { return false }
            } else if size == 0 {
                // The last box, to the end of the file.
                return mediaData
            } else if size < 8 {
                return false
            }
            guard size <= UInt64(indices.count - offset) else { return false }
            offset += Int(size)
        }
        return mediaData
    }

    /// The first image of `opened`, stored as it is: the orientation does not turn it.
    static func pixels(of opened: ImageIOInput.Opened) throws(ImageIOInput.Failure) -> ImageIOInput.Pixels {
        try ImageIOInput.pixels(of: ImageIOInput.firstImage(of: opened, format: "HEIC"), format: "HEIC")
    }

    /// The first image of a HEIC that Scrunch may change, or why the file stays as it is: an
    /// animated or HDR HEIC is never shrunk or converted.
    static func still(_ data: Data) throws(ImageIOInput.Failure) -> ImageIOInput.Still {
        let opened = try open(data)
        if opened.animated { return .unchanged(.animated) }
        let image = try ImageIOInput.firstImage(of: opened, format: "HEIC")
        if isHDR(opened.source, image) { return .unchanged(.hdr) }
        return .image(image, source: opened.source)
    }

    /// Shrinks a HEIC and keeps it HEIC. An animated or HDR one stays as it is. Every result
    /// keeps the **Color profile** and the **Orientation**, and only the **Metadata** `policy`
    /// keeps. With no `quality`, as for the first tier, or at Lossless, the image is not encoded
    /// again: ImageIO's HEVC encoder has no lossless mode, so the only change is the metadata
    /// removed, and every pixel stays. At Balanced and Smallest the engine's quality search picks
    /// the encoder quality that meets the preset's SSIMULACRA2 target, as for JPEG. The result is
    /// the smallest of these, and only when it is smaller than `data`.
    static func optimize(
        _ data: Data, quality: Quality?, policy: ScrunchEngine.MetadataPolicy, budgetMilliseconds: UInt64?,
        cancellation: Cancellation
    ) throws -> ImageIOInput.Outcome {
        let (image, source): (CGImage, CGImageSource)
        switch try still(data) {
        case let .image(still, stillSource): (image, source) = (still, stillSource)
        case let .unchanged(reason): return .unchanged(reason)
        }
        let transparent = ImageIOInput.hasAlpha(image)
        let metadata = metadata(of: source, policy: policy)
        var best = rewritten(source, metadata: metadata, removeLocation: policy.removeLocation)
            .flatMap { $0.count < data.count ? $0 : nil }
        var reason = ScrunchDecoderProtocol.UnchangedReason.alreadyOptimal
        if let quality, quality != .lossless {
            let pixels = try ImageIOInput.pixels(of: image, format: "HEIC")
            let codec = Codec(
                image: image, metadata: metadata, removeLocation: policy.removeLocation, auxiliary: auxiliary(of: source)
            )
            let found = try searchForeign(
                image: ForeignImage(
                    width: UInt32(pixels.width), height: UInt32(pixels.height), rgba: pixels.rgba, iccProfile: pixels.profile
                ),
                sizeLimit: UInt64(best?.count ?? data.count), quality: quality, timeBudgetMs: budgetMilliseconds, codec: codec,
                cancellation: cancellation
            )
            if let bytes = found.bytes {
                best = bytes
            } else {
                reason = ScrunchDecoderProtocol.UnchangedReason(found.unchangedReason)
            }
        }
        return best.map { .shrunk($0, transparent: transparent) } ?? .unchanged(reason)
    }

    /// An **HDR image**: a gain map (Apple's or ISO 21496-1), or a PQ or HLG color space.
    static func isHDR(_ source: CGImageSource, _ image: CGImage) -> Bool {
        let gainMaps = [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap]
        if gainMaps.contains(where: { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil }) { return true }
        return image.colorSpace.map(CGColorSpaceUsesITUR_2100TF) ?? false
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

    /// The HEIC with its metadata replaced by `metadata`, its image data copied as it is.
    static func rewritten(_ source: CGImageSource, metadata: CGImageMetadata, removeLocation: Bool) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, heicTypeIdentifier, 1, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: metadata, kCGImageDestinationMergeMetadata: false,
            kCGImageMetadataShouldExcludeGPS: removeLocation,
        ]
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, nil) else { return nil }
        return output as Data
    }

    /// The image encoded as HEIC at `quality`, 0 to 1, with `metadata` and the auxiliary images
    /// (depth, mattes) of the original.
    static func encoded(
        _ image: CGImage, quality: Double, metadata: CGImageMetadata, removeLocation: Bool,
        auxiliary: [(CFString, CFDictionary)]
    ) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, heicTypeIdentifier, 1, nil) else { return nil }
        // The orientation tag in `metadata` alone does not reach a new image: it goes in the
        // properties too.
        let orientation = CGImageMetadataCopyTagMatchingImageProperty(
            metadata, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation
        ).flatMap { CGImageMetadataTagCopyValue($0) }.flatMap { ($0 as? NSNumber)?.intValue ?? ($0 as? String).flatMap(Int.init) } ?? 1
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality, kCGImagePropertyOrientation: orientation,
            kCGImageMetadataShouldExcludeGPS: removeLocation,
        ]
        CGImageDestinationAddImageAndMetadata(destination, image, metadata, options as CFDictionary)
        for (type, info) in auxiliary { CGImageDestinationAddAuxiliaryDataInfo(destination, type, info) }
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// The auxiliary images an output keeps, so a portrait photo keeps its depth and mattes.
    /// Gain maps are not among them: an HDR image is never encoded again.
    static func auxiliary(of source: CGImageSource) -> [(CFString, CFDictionary)] {
        let types = [
            kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypePortraitEffectsMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte, kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte, kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte,
        ]
        return types.compactMap { type in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type).map { (type, $0) } }
    }

    static var heicTypeIdentifier: CFString { ImageType.heic.rawValue as CFString }

    /// ImageIO's HEVC encoder, for the engine's quality search.
    private final class Codec: ForeignCodec, @unchecked Sendable {
        // Read only, from the search's threads: ImageIO encodes and decodes a CGImage
        // concurrently.
        let image: CGImage
        let metadata: CGImageMetadata
        let removeLocation: Bool
        let auxiliary: [(CFString, CFDictionary)]

        init(image: CGImage, metadata: CGImageMetadata, removeLocation: Bool, auxiliary: [(CFString, CFDictionary)]) {
            self.image = image
            self.metadata = metadata
            self.removeLocation = removeLocation
            self.auxiliary = auxiliary
        }

        func encode(quality: UInt8) -> Data? {
            HEIC.encoded(
                image, quality: Double(quality) / 100, metadata: metadata, removeLocation: removeLocation,
                auxiliary: auxiliary
            )
        }

        func decode(image: Data) -> Data? {
            try? HEIC.pixels(of: HEIC.open(image)).rgba
        }
    }

    /// The HEIC's first image as a PNG, for the engine to convert into another format (#159), as
    /// `ImageIOInput.png` makes it. An animated or HDR HEIC is not converted: another format would
    /// keep one frame, or flatten it to SDR.
    static func png(of data: Data) throws -> ImageIOInput.Conversion {
        switch try still(data) {
        case let .image(image, source): return .png(try ImageIOInput.png(of: image, source: source))
        case let .unchanged(reason): return .unchanged(reason)
        }
    }
}
