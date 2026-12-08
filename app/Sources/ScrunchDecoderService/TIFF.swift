import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchEngine

/// TIFF input (#164), read and written with ImageIO. It runs in the decoder helper only, as every
/// decode of untrusted bytes does (ADR-0001, #156): the app reads only the TIFF header in the
/// first 4 bytes (`ImageType(signatureOf:)`), never the image.
enum TIFF {
    /// Whether the first image file directory (TIFF 6.0, and BigTIFF) of `data` and every value it
    /// points to fit in `data`, and it has image data: strips or tiles, each of them whole. A file
    /// cut short in its image data still has its directory when the directory comes first, and
    /// ImageIO reads it without an error, the missing pixels gray. Only the first directory is
    /// read whole, and the head of the next one: the helper decodes only the first image, and
    /// leaves a file with more as it is.
    static func firstDirectoryFits(_ data: Data) -> Bool {
        let count = UInt64(data.count)
        guard count >= 8 else { return false }
        let little: Bool
        switch (data[data.startIndex], data[data.startIndex + 1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return false
        }
        /// The `size` bytes at `offset` as one unsigned number in the file's byte order; nil when
        /// they are not all in `data`.
        func number(_ offset: UInt64, _ size: Int) -> UInt64? {
            guard offset <= count, UInt64(size) <= count - offset else { return nil }
            let start = data.startIndex + Int(offset)
            let bytes = data[start..<start + size]
            return little ? bytes.reversed().bigEndianValue : bytes.bigEndianValue
        }
        let big: Bool
        switch number(2, 2) {
        case 42: big = false
        // A BigTIFF: 8-byte offsets, and its header says so.
        case 43:
            guard number(4, 2) == 8, number(6, 2) == 0 else { return false }
            big = true
        default: return false
        }
        // The sizes of an entry count, an entry, and a value or offset.
        let (countSize, entrySize, valueSize) = big ? (8, UInt64(20), 8) : (2, UInt64(12), 4)
        /// The number of entries of the directory at `offset`, when they fit in `data` with the
        /// offset of the next directory, which follows them; nil when they do not.
        func entryCount(at offset: UInt64) -> UInt64? {
            guard offset >= 8, let entries = number(offset, countSize), entries > 0,
                  entries <= (count - offset) / entrySize,
                  number(offset + UInt64(countSize) + entries * entrySize, valueSize) != nil
            else { return nil }
            return entries
        }
        guard let directory = number(big ? 8 : 4, valueSize), let entries = entryCount(at: directory),
              let next = number(directory + UInt64(countSize) + entries * entrySize, valueSize),
              // A next directory cut short would make a multi-page file look like one page.
              next == 0 || entryCount(at: next) != nil
        else { return false }
        // Where the image data's offsets and byte counts are: their start, value size and count.
        var offsets: (start: UInt64, size: UInt64, values: UInt64)?
        var byteCounts: (start: UInt64, size: UInt64, values: UInt64)?
        for index in 0..<entries {
            let entry = directory + UInt64(countSize) + index * entrySize
            guard let tag = number(entry, 2), let type = number(entry + 2, 2),
                  let values = number(entry + 4, big ? 8 : 4)
            else { return false }
            // A type this check does not know is skipped, as libtiff skips it.
            guard let size = typeSizes[type] else { continue }
            let (bytes, overflow) = values.multipliedReportingOverflow(by: size)
            guard !overflow else { return false }
            let valueField = entry + 4 + UInt64(valueSize)
            // A value that does not fit in the entry is at the offset the entry holds.
            var start = valueField
            if bytes > UInt64(valueSize) {
                guard let offset = number(valueField, valueSize), offset <= count, bytes <= count - offset else { return false }
                start = offset
            }
            guard [stripOffsets, stripByteCounts, tileOffsets, tileByteCounts].contains(tag) else { continue }
            guard [3, 4, 16].contains(type) else { return false }
            if tag == stripOffsets || tag == tileOffsets {
                guard offsets == nil else { return false }
                offsets = (start, size, values)
            } else {
                guard byteCounts == nil else { return false }
                byteCounts = (start, size, values)
            }
        }
        guard let offsets, let byteCounts, offsets.values > 0, offsets.values == byteCounts.values else { return false }
        for index in 0..<offsets.values {
            guard let offset = number(offsets.start + index * offsets.size, Int(offsets.size)),
                  let bytes = number(byteCounts.start + index * byteCounts.size, Int(byteCounts.size)),
                  offset <= count, bytes <= count - offset
            else { return false }
        }
        return true
    }

    private static let stripOffsets: UInt64 = 273
    private static let stripByteCounts: UInt64 = 279
    private static let tileOffsets: UInt64 = 324
    private static let tileByteCounts: UInt64 = 325

    /// The size of one value of each field type: BYTE, ASCII, SBYTE and UNDEFINED; SHORT and
    /// SSHORT; LONG, SLONG, FLOAT and IFD; RATIONAL, SRATIONAL and DOUBLE; and BigTIFF's LONG8,
    /// SLONG8 and IFD8.
    private static let typeSizes: [UInt64: UInt64] = [
        1: 1, 2: 1, 6: 1, 7: 1, 3: 2, 8: 2, 4: 4, 9: 4, 11: 4, 13: 4, 5: 8, 10: 8, 12: 8, 16: 8, 17: 8, 18: 8,
    ]

    /// Shrinks a TIFF and keeps it TIFF, lossless at every preset: ImageIO writes the decoded
    /// image again with each lossless compression in `compressions`, and the smallest is kept, only
    /// when it is smaller than `data`. Every pixel stays as it was. It keeps the **Color profile**
    /// and the **Orientation**, and only the **Metadata** `policy` keeps. A multi-page or HDR TIFF
    /// stays as it is.
    static func optimize(_ data: Data, policy: ScrunchEngine.MetadataPolicy) throws(ImageIOInput.Failure)
        -> ImageIOInput.Outcome
    {
        let (image, source): (CGImage, CGImageSource)
        switch try ImageIOInput.still(data, as: .tiff) {
        case let .image(still, stillSource): (image, source) = (still, stillSource)
        case let .unchanged(reason): return .unchanged(reason)
        }
        let metadata = ImageIOInput.metadata(of: source, policy: policy)
        let best = compressions
            .compactMap { written(image, compression: $0, metadata: metadata, removeLocation: policy.removeLocation) }
            .min { $0.count < $1.count }
        guard let best, best.count < data.count else { return .unchanged(.alreadyOptimal) }
        return .shrunk(best, transparent: ImageIOInput.hasAlpha(image))
    }

    /// The lossless compressions ImageIO writes: LZW (5) and Deflate (Adobe, 8). Neither is always
    /// the smaller: LZW was on a 12 MP photo, Deflate on the 256x192 test photo.
    static let compressions = [5, 8]

    /// `image` as a TIFF with `compression`, and with `metadata` in place of any other. ImageIO
    /// leaves an image uncompressed when it comes with its metadata, so the image is written
    /// first, then copied as it is with the metadata.
    static func written(_ image: CGImage, compression: Int, metadata: CGImageMetadata, removeLocation: Bool) -> Data? {
        let type = ImageType.tiff.rawValue as CFString
        let compressed = NSMutableData()
        guard let first = CGImageDestinationCreateWithData(compressed, type, 1, nil) else { return nil }
        let properties = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: compression]]
        CGImageDestinationAddImage(first, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(first), let source = CGImageSourceCreateWithData(compressed, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: metadata, kCGImageDestinationMergeMetadata: false,
            kCGImageMetadataShouldExcludeGPS: removeLocation,
        ]
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, nil) else { return nil }
        return output as Data
    }
}
