import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchEngine

/// HEIC input (#161), read with ImageIO. It runs in the decoder helper only, as every decode of
/// untrusted bytes does (ADR-0001, #156): the app reads only the file type box in the first 64
/// bytes (`ImageType(signatureOf:)`), never the image.
enum HEIC {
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
        switch try ImageIOInput.still(data, as: .heic) {
        case let .image(still, stillSource): (image, source) = (still, stillSource)
        case let .unchanged(reason): return .unchanged(reason)
        }
        let transparent = ImageIOInput.hasAlpha(image)
        let metadata = ImageIOInput.metadata(of: source, policy: policy)
        var best = rewritten(source, metadata: metadata, removeLocation: policy.removeLocation)
            .flatMap { $0.count < data.count ? $0 : nil }
        var reason = ScrunchDecoderProtocol.UnchangedReason.alreadyOptimal
        if let quality, quality != .lossless {
            let pixels = try ImageIOInput.pixels(of: image, format: .heic)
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

    /// `image`, a HEIC's first image downscaled (#116), encoded as HEIC with `metadata`: at
    /// Balanced and Smallest at the quality the engine's search picks, as for a shrink; at
    /// Lossless, or when no quality meets the target, at ImageIO's top quality, since the pixels
    /// change anyway. The original's depth and mattes are not kept: they are its size, not the
    /// new one.
    static func downscaled(
        _ image: CGImage, metadata: CGImageMetadata, policy: ScrunchEngine.MetadataPolicy, quality: Quality
    ) throws -> Data {
        if quality != .lossless {
            let pixels = try ImageIOInput.pixels(of: image, format: .heic)
            let codec = Codec(image: image, metadata: metadata, removeLocation: policy.removeLocation, auxiliary: [])
            let found = try searchForeign(
                image: ForeignImage(
                    width: UInt32(pixels.width), height: UInt32(pixels.height), rgba: pixels.rgba, iccProfile: pixels.profile
                ),
                sizeLimit: .max, quality: quality, timeBudgetMs: nil, codec: codec, cancellation: Cancellation()
            )
            if let bytes = found.bytes { return bytes }
        }
        guard let top = encoded(image, quality: 1, metadata: metadata, removeLocation: policy.removeLocation, auxiliary: [])
        else { throw ImageIOInput.Failure(message: "cannot downscale: the HEIC encoder failed") }
        return top
    }

    /// An **HDR image**: a gain map (Apple's or ISO 21496-1), or a PQ or HLG color space.
    static func isHDR(_ source: CGImageSource, _ image: CGImage) -> Bool {
        let gainMaps = [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap]
        if gainMaps.contains(where: { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil }) { return true }
        return image.colorSpace.map(CGColorSpaceUsesITUR_2100TF) ?? false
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
            try? ImageIOInput.pixels(of: image, as: .heic).rgba
        }
    }
}
