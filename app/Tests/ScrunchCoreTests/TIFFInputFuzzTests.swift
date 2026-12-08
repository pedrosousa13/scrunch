import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Testing

/// A fuzz pass over the Swift code that reads untrusted TIFF bytes (#164): the signature check
/// (`ImageType(signatureOf:)`), the directory check (`TIFF.firstDirectoryFits`) and ImageIO's open
/// and decode behind it (`ImageIOInput.open`, `ImageIOInput.still`, `ImageIOInput.pixels`), the
/// PNG the engine converts from (`ImageIOInput.png`) and the TIFF written again (`TIFF.optimize`).
/// Seeded random bytes and mutations of the TIFF fixtures and fuzz corpus files: truncations, bit
/// flips and directory edits. Each input must be answered without a crash, and the answers must
/// be sane. Deterministic: the same seed gives the same inputs on every run, and no assertion
/// depends on time.
@Suite struct TIFFInputFuzzTests {
    /// The TIFF files the mutations start from: the app's fixtures and the engine's fuzz corpus.
    static let seeds: [(name: String, data: Data)] = {
        let corpus = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/fuzz/corpus/untrusted_input").standardized
        let files = (try? FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)) ?? []
        let corpusFiles = files.filter { $0.pathExtension == "tiff" }.sorted { $0.path < $1.path }
            .compactMap { url in (try? Data(contentsOf: url)).map { (url.lastPathComponent, $0) } }
        return [("photo.tiff at 16x12", smallPhoto), ("multipage.tiff", Fixture.multipageTIFF)] + corpusFiles
    }()

    /// `Fixture.photoTIFF` with its image cut to 16x12 pixels and its one tile to 16x16: the same
    /// directory, the only seed with tiles, EXIF, GPS, XMP and IPTC, but quick to decode and write
    /// again. The tests below read it hundreds of times on the shared test threads, as wide as the
    /// machine has cores; at 256x192 they held a 3-core CI runner's threads for so long that
    /// `DecoderServiceTests` timed out waiting for one.
    static let smallPhoto: Data = {
        var data = Fixture.photoTIFF
        let directory = Directory(data)
        // Each field's tag, its value's size and the value: the width, the height, the tile width
        // and height, and the tile's byte count (16x16 pixels of 3 bytes).
        let edits: [UInt64: (size: Int, value: UInt64)] = [
            256: (2, 16), 257: (2, 12), 322: (2, 16), 323: (2, 16), 325: (4, 16 * 16 * 3),
        ]
        for entry in directory.entryOffsets {
            guard let edit = edits[Directory.number(data, entry, 2, little: directory.little)] else { continue }
            let start = data.startIndex + entry + 4 + directory.valueSize
            data.replaceSubrange(start..<start + edit.size, with: directory.bytes(edit.value, edit.size))
        }
        return data
    }()

    /// The seeds whose first directory fits: whole files, not the corpus's truncated one.
    static var wholeSeeds: [(name: String, data: Data)] { seeds.filter { TIFF.firstDirectoryFits($0.data) } }

    /// The first directory of a whole file: where it is, its entries, and the file's layout.
    struct Directory {
        let little: Bool
        let big: Bool
        let offset: Int
        let entries: Int

        var countSize: Int { big ? 8 : 2 }
        var entrySize: Int { big ? 20 : 12 }
        var valueSize: Int { big ? 8 : 4 }
        /// Where each entry starts.
        var entryOffsets: [Int] { (0..<entries).map { offset + countSize + $0 * entrySize } }

        init(_ data: Data) {
            little = data[data.startIndex] == 0x49
            big = Self.number(data, 2, 2, little: little) == 43
            offset = Int(Self.number(data, big ? 8 : 4, big ? 8 : 4, little: little))
            entries = Int(Self.number(data, offset, big ? 8 : 2, little: little))
        }

        static func number(_ data: Data, _ offset: Int, _ size: Int, little: Bool) -> UInt64 {
            let bytes = data[(data.startIndex + offset)..<(data.startIndex + offset + size)]
            return little ? bytes.reversed().bigEndianValue : bytes.bigEndianValue
        }

        /// `value` as `size` bytes in the file's byte order.
        func bytes(_ value: UInt64, _ size: Int) -> Data {
            let big = withUnsafeBytes(of: value.bigEndian) { Data($0.suffix(size)) }
            return little ? Data(big.reversed()) : big
        }
    }

    /// Runs every reader on `data` and checks what holds for any input. Returns whether Scrunch
    /// would change the file: ImageIO opened it, and it is one still image.
    @discardableResult
    static func readEverything(_ data: Data, _ label: @autoclosure () -> String) -> Bool {
        let type = ImageType(signatureOf: data)
        // TIFF only from a TIFF header at the start.
        if type == .tiff { #expect(data.count >= 4 && [0x49, 0x4D].contains(data[data.startIndex]), "\(label())") }
        let fits = TIFF.firstDirectoryFits(data)
        guard let opened = try? ImageIOInput.open(data, as: .tiff) else { return false }
        // Nothing with a cut-short directory or image data is opened.
        #expect(fits, "\(label())")
        #expect(opened.width > 0 && opened.height > 0, "\(label())")
        #expect(opened.width <= ImageIOInput.maximumDimension && opened.height <= ImageIOInput.maximumDimension, "\(label())")
        var still = false
        if case let .image(image, _) = try? ImageIOInput.still(data, as: .tiff) {
            still = true
            if let pixels = try? ImageIOInput.pixels(of: image, format: .tiff) {
                #expect(pixels.rgba.count == pixels.width * pixels.height * 4, "\(label())")
            }
        }
        let policy = ScrunchEngine.MetadataPolicy(removeLocation: false, keepOther: true)
        if case let .png(png)? = try? ImageIOInput.png(of: data, as: .tiff, policy: policy) {
            #expect(ImageType(signatureOf: png) == .png, "\(label())")
        }
        if case let .shrunk(tiff, _)? = try? TIFF.optimize(data, policy: policy, budgetMilliseconds: nil, cancellation: Cancellation()) {
            #expect(ImageType(signatureOf: tiff) == .tiff, "\(label())")
            #expect(tiff.count < data.count, "\(label())")
        }
        return still
    }

    @Test func theSeedsAreReadAsTIFF() {
        #expect(Self.seeds.count >= 8)
        #expect(Self.wholeSeeds.count >= 7)
        for (name, data) in Self.wholeSeeds {
            #expect(ImageType(signatureOf: data) == .tiff, "\(name)")
            let multiPage = name.hasPrefix("multipage")
            #expect(Self.readEverything(data, name) == !multiPage, "\(name)")
        }
        #expect(!Self.seeds.contains { $0.name == "truncated.tiff" && TIFF.firstDirectoryFits($0.data) })
    }

    /// No cut of a whole file is shrunk or converted: a cut in the first directory, the values it
    /// points to or the image data is rejected before ImageIO decodes it, and a cut later in a
    /// multi-page file leaves it multi-page or rejected.
    @Test func noTruncationIsChanged() {
        var random = Seeded(state: 164)
        for (name, data) in Self.wholeSeeds {
            // Every cut of a small file; for a larger one, the cuts around its directory and
            // random cuts.
            var cuts = Set<Int>()
            if data.count <= 4096 {
                cuts.formUnion(0..<data.count)
            } else {
                let directory = Directory(data)
                let end = directory.offset + directory.countSize + directory.entries * directory.entrySize + directory.valueSize
                cuts.formUnion(max(0, directory.offset - 16)..<min(data.count, end + 16))
                cuts.formUnion(max(0, data.count - 600)..<data.count)
                for _ in 0..<300 { cuts.insert(Int.random(in: 0..<data.count, using: &random)) }
            }
            for cut in cuts.sorted() where (0..<data.count).contains(cut) {
                #expect(!Self.readEverything(data.prefix(cut), "\(name) cut at \(cut)"))
            }
        }
    }

    /// Edits to the first directory's entry count and to each entry's value count and value or
    /// offset, set to edge and random values: no crash, and nothing whose directory does not fit
    /// opens.
    @Test func directoryEditsAreAnsweredWithoutACrash() {
        var random = Seeded(state: 0x54_49_46_46)
        for (name, data) in Self.wholeSeeds {
            let directory = Directory(data)
            func edited(_ offset: Int, _ size: Int, _ value: UInt64) -> Data {
                var edited = data
                let start = edited.startIndex + offset
                edited.replaceSubrange(start..<start + size, with: directory.bytes(value, size))
                return edited
            }
            let maximum = directory.big ? UInt64.max : UInt64(UInt32.max)
            var values: [UInt64] = [0, 1, 2, 7, 8, UInt64(data.count - 1), UInt64(data.count), UInt64(data.count + 1), maximum]
            for _ in 0..<6 { values.append(UInt64.random(in: 0...maximum, using: &random)) }
            for value in values + [UInt64(directory.entries + 1), UInt64(directory.entries - 1)] {
                Self.readEverything(
                    edited(directory.offset, directory.countSize, value & (directory.big ? maximum : 0xFFFF)),
                    "\(name) entries \(value)"
                )
            }
            for entry in directory.entryOffsets {
                let countField = entry + 4
                let valueField = countField + directory.valueSize
                for value in values {
                    Self.readEverything(edited(countField, directory.valueSize, value), "\(name) entry \(entry) count \(value)")
                    Self.readEverything(edited(valueField, directory.valueSize, value), "\(name) entry \(entry) value \(value)")
                }
            }
        }
    }

    /// Bit flips anywhere, as a damaged file has: no crash, and a flip past the header never
    /// changes what the signature says.
    @Test func bitFlipsAreAnsweredWithoutACrash() {
        var random = Seeded(state: 0x0164_F11B)
        for (name, data) in Self.wholeSeeds {
            let directory = Directory(data)
            let directoryBytes = directory.offset..<min(data.count, directory.offset + 2 + directory.entries * directory.entrySize + 8)
            for round in 0..<60 {
                var flipped = data
                let flips = Int.random(in: 1...8, using: &random)
                // Half the rounds flip only the header and the first directory, where the check
                // and ImageIO's parser read.
                var past = true
                for _ in 0..<flips {
                    let index = round.isMultiple(of: 2) && Bool.random(using: &random)
                        ? Int.random(in: directoryBytes, using: &random)
                        : round.isMultiple(of: 2) ? Int.random(in: 0..<min(16, data.count), using: &random)
                        : Int.random(in: 0..<data.count, using: &random)
                    past = past && index >= 4
                    flipped[index] ^= 1 << UInt8.random(in: 0...7, using: &random)
                }
                if past { #expect(ImageType(signatureOf: flipped) == .tiff, "\(name) round \(round)") }
                Self.readEverything(flipped, "\(name) round \(round)")
            }
        }
    }

    /// Random bytes, alone or behind a TIFF's header, and slices that do not start at index 0: no
    /// crash, and nothing random opens.
    @Test func randomBytesAreRejected() {
        var random = Seeded(state: 2026_12_08)
        let headers = [Data([0x49, 0x49, 0x2A, 0x00]), Data([0x4D, 0x4D, 0x00, 0x2A]), Data([0x49, 0x49, 0x2B, 0x00, 8, 0, 0, 0])]
        for round in 0..<400 {
            let count = Int.random(in: 0...512, using: &random)
            let bytes = Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &random) })
            let header = headers[round % headers.count]
            #expect(!Self.readEverything(bytes, "random \(round)"))
            #expect(!Self.readEverything(header + bytes, "header and random \(round)"))
            let offset = Int.random(in: 0...16, using: &random)
            let sliced = (Data(count: offset) + header + bytes).dropFirst(offset)
            #expect(ImageType(signatureOf: sliced) == .tiff)
            #expect(!Self.readEverything(sliced, "slice \(round)"))
        }
    }

    /// A whole file read through a slice that does not start at index 0 reads as the file does.
    @Test func aSliceReadsAsTheWholeFile() {
        for (name, data) in Self.wholeSeeds {
            let sliced = (Data(count: 7) + data).dropFirst(7)
            #expect(TIFF.firstDirectoryFits(sliced), "\(name)")
            #expect(Self.readEverything(sliced, "\(name) slice") == Self.readEverything(data, name), "\(name)")
        }
    }
}
