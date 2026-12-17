import Foundation
import ImageIO
import ScrunchEngine
import Testing

/// What ImageIO reads from a shrunk HDR JPEG (#171): the same gain map type, size and settings
/// as from the original, so the system still shows it as HDR.
@Suite struct GainMapTests {
    /// The gain map ImageIO finds in `image` as `type`: its size and its metadata, each tag's
    /// value by name. Nil when it finds none of that type.
    private static func gainMap(_ image: Data, _ type: CFString) -> (width: Int, height: Int, metadata: [String: String])? {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [CFString: Any],
              let description = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any],
              let width = description["Width"] as? Int, let height = description["Height"] as? Int
        else { return nil }
        var metadata: [String: String] = [:]
        if let tags = (info[kCGImageAuxiliaryDataInfoMetadata] as! CGImageMetadata?).flatMap(CGImageMetadataCopyTags) as? [CGImageMetadataTag] {
            for tag in tags {
                let name = CGImageMetadataTagCopyName(tag).map { $0 as String } ?? "?"
                metadata[name] = describe(tag)
            }
        }
        return (width, height, metadata)
    }

    /// A metadata value as text, nested tags by their values: comparable across images.
    private static func describe(_ value: Any) -> String {
        if CFGetTypeID(value as CFTypeRef) == CGImageMetadataTagGetTypeID() {
            return CGImageMetadataTagCopyValue(value as! CGImageMetadataTag).map(describe) ?? ""
        }
        if let array = value as? [Any] { return "[" + array.map(describe).joined(separator: ", ") + "]" }
        if let dictionary = value as? [String: Any] {
            return "{" + dictionary.keys.sorted().map { "\($0) = \(describe(dictionary[$0]!))" }.joined(separator: ", ") + "}"
        }
        return "\(value)"
    }

    /// The headroom in the maker note of an Apple gain map JPEG: tags 33 and 48.
    private static func makerNoteHeadroom(_ image: Data) -> [String: String] {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let makerNote = properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any]
        else { return [:] }
        return makerNote.filter { ["33", "48"].contains($0.key) }.mapValues { "\($0)" }
    }

    private static func shrink(_ input: Data) throws -> Data {
        let result = try optimize(input: input, options: OptimizeOptions(quality: .balanced, timeBudgetMs: nil, pureRustPng: false, ownPngQuantizer: false, pureRustWebp: false, pureRustJpeg: false))
        #expect(result.report.changed)
        #expect(result.report.unchangedReason == .hdrShrunk)
        #expect(result.bytes.count < input.count)
        return result.bytes
    }

    @Test func anISOGainMapKeepsItsTypeSizeAndHeadroom() throws {
        let input = try Fixture.isoGainMapJPEG
        let before = try #require(Self.gainMap(input, kCGImageAuxiliaryDataTypeISOGainMap))
        #expect(before.metadata["AlternateHeadroom"] == "2.000000")

        let output = try Self.shrink(input)

        let after = try #require(Self.gainMap(output, kCGImageAuxiliaryDataTypeISOGainMap))
        #expect(after.width == before.width && after.height == before.height)
        #expect(after.metadata == before.metadata)
    }

    @Test func anAppleGainMapKeepsItsTypeSizeAndHeadroom() throws {
        let input = try Fixture.appleGainMapJPEG
        let before = try #require(Self.gainMap(input, kCGImageAuxiliaryDataTypeHDRGainMap))
        #expect(Self.makerNoteHeadroom(input) == Fixture.appleHeadroom.mapValues { "\($0)" })

        let output = try Self.shrink(input)

        let after = try #require(Self.gainMap(output, kCGImageAuxiliaryDataTypeHDRGainMap))
        #expect(after.width == before.width && after.height == before.height)
        #expect(after.metadata == before.metadata)
        #expect(Self.makerNoteHeadroom(output) == Self.makerNoteHeadroom(input))
    }

    /// Ultra HDR, which ImageIO reads but cannot write: the shrunk file's gain map reads as the
    /// same type, with the same size and headroom, as the original's.
    @Test func anUltraHDRGainMapKeepsItsTypeSizeAndHeadroom() throws {
        let input = try Fixture.ultraHDRJPEG
        let types = [kCGImageAuxiliaryDataTypeISOGainMap, kCGImageAuxiliaryDataTypeHDRGainMap]
        let type = try #require(types.first { Self.gainMap(input, $0) != nil }, "ImageIO reads no gain map from the input")
        let before = try #require(Self.gainMap(input, type))
        #expect(before.metadata["AlternateHeadroom"] == "2.000000")

        let output = try Self.shrink(input)

        let after = try #require(Self.gainMap(output, type))
        #expect(types.filter { Self.gainMap(output, $0) != nil } == types.filter { Self.gainMap(input, $0) != nil })
        #expect(after.width == before.width && after.height == before.height)
        #expect(after.metadata == before.metadata)
    }
}
