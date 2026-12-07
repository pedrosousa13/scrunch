import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import Testing

/// A fuzz pass over the Swift code that reads untrusted HEIC bytes (#161): the signature check
/// (`ImageType(signatureOf:)`), the box check (`HEIC.topLevelBoxesFit`) and ImageIO's open and
/// decode behind it (`HEIC.open`, `HEIC.still`, `ImageIOInput.pixels`). Seeded random bytes and
/// mutations of the HEIC fixtures and fuzz corpus files: truncations, bit flips and box size
/// edits. Each input must be answered without a crash, and the answers must be sane.
/// Deterministic: the same seed gives the same inputs on every run, and no assertion depends on
/// time.
@Suite struct HEICInputFuzzTests {
    /// SplitMix64: a small seeded generator, so every run makes the same inputs.
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// The HEIC files the mutations start from: the app's fixtures and the engine's fuzz corpus.
    static let seeds: [(name: String, data: Data)] = {
        let corpus = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/fuzz/corpus/untrusted_input").standardized
        let files = (try? FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)) ?? []
        let corpusFiles = files.filter { $0.pathExtension == "heic" }.sorted { $0.path < $1.path }
            .compactMap { url in (try? Data(contentsOf: url)).map { (url.lastPathComponent, $0) } }
        return [("photo.heic", Fixture.photoHEIC), ("gray", Fixture.grayHEIC)] + corpusFiles
    }()

    /// The seeds whose boxes all fit: whole files, not the corpus's truncated one.
    static var wholeSeeds: [(name: String, data: Data)] { seeds.filter { HEIC.topLevelBoxesFit($0.data) } }

    /// The offsets and sizes of a whole file's top-level boxes, from their 32-bit size fields.
    static func boxes(_ data: Data) -> [(offset: Int, size: Int)] {
        var boxes: [(Int, Int)] = []
        var offset = 0
        while offset + 8 <= data.count {
            let size = Int(data[offset..<offset + 4].bigEndianValue)
            guard size >= 8 else { break }
            boxes.append((offset, size))
            offset += size
        }
        return boxes
    }

    /// Runs every reader on `data` and checks what holds for any input. Returns whether ImageIO
    /// opened it.
    @discardableResult
    static func readEverything(_ data: Data, _ label: @autoclosure () -> String) -> Bool {
        let type = ImageType(signatureOf: data)
        // HEIC only from a file type box at the start.
        if type == .heic { #expect(data.count >= 12 && data.prefix(8).suffix(4) == Data("ftyp".utf8), "\(label())") }
        let fits = HEIC.topLevelBoxesFit(data)
        guard let opened = try? HEIC.open(data) else { return false }
        // Nothing with a cut-short box is opened.
        #expect(fits, "\(label())")
        #expect(opened.width > 0 && opened.height > 0, "\(label())")
        #expect(opened.width <= ImageIOInput.maximumDimension && opened.height <= ImageIOInput.maximumDimension, "\(label())")
        if case let .image(image, _) = try? HEIC.still(data), let pixels = try? ImageIOInput.pixels(of: image, format: "HEIC") {
            #expect(pixels.rgba.count == pixels.width * pixels.height * 4, "\(label())")
        }
        return true
    }

    @Test func theSeedsAreReadAsHEIC() {
        #expect(Self.seeds.count >= 4)
        #expect(Self.wholeSeeds.count >= 3)
        for (name, data) in Self.wholeSeeds {
            #expect(ImageType(signatureOf: data) == .heic, "\(name)")
            #expect(Self.readEverything(data, name), "\(name)")
        }
    }

    /// Every cut of a whole file is rejected before ImageIO decodes it: ImageIO reads a cut file
    /// without an error, the missing part gray. That holds for a cut at a top-level box's end too,
    /// right before the media data box, which this fuzz pass found.
    @Test func everyTruncationIsRejected() {
        var random = Seeded(state: 161)
        for (name, data) in Self.wholeSeeds {
            // Every cut of a small file; for a larger one, the box ends and the bytes around them,
            // and random cuts.
            var cuts = Set<Int>()
            if data.count <= 4096 {
                cuts.formUnion(0..<data.count)
            } else {
                for box in Self.boxes(data) {
                    for delta in -9...9 { cuts.insert(box.offset + box.size + delta) }
                    for delta in 0...20 { cuts.insert(box.offset + delta) }
                }
                for _ in 0..<300 { cuts.insert(Int.random(in: 0..<data.count, using: &random)) }
            }
            for cut in cuts.sorted() where (0..<data.count).contains(cut) {
                let prefix = data.prefix(cut)
                #expect(!Self.readEverything(prefix, "\(name) cut at \(cut)"))
            }
        }
    }

    /// A box size off by 1 to 7 bytes, either way, makes the boxes not fit; and no size, however
    /// wrong, crashes a reader or opens a file whose boxes do not fit.
    @Test func boxSizeEditsAreRejected() {
        var random = Seeded(state: 0x48_45_49_43)
        for (name, data) in Self.wholeSeeds {
            for box in Self.boxes(data) {
                for delta in [-7, -4, -1, 1, 3, 7] where box.size + delta > 0 {
                    var edited = data
                    edited.replaceSubrange(box.offset..<box.offset + 4, with: Self.bigEndian(UInt32(box.size + delta)))
                    #expect(!HEIC.topLevelBoxesFit(edited), "\(name) box at \(box.offset) size \(delta)")
                    Self.readEverything(edited, "\(name) box at \(box.offset) size \(delta)")
                }
                var sizes: [UInt32] = [0, 1, 7, 8, 16, UInt32(data.count), UInt32.max, UInt32(Int32.max)]
                for _ in 0..<12 { sizes.append(UInt32.random(in: 0...UInt32.max, using: &random)) }
                for size in sizes {
                    var edited = data
                    edited.replaceSubrange(box.offset..<box.offset + 4, with: Self.bigEndian(size))
                    Self.readEverything(edited, "\(name) box at \(box.offset) size \(size)")
                    // A 64-bit size after a size of 1, as a large box has.
                    guard size == 1, box.size >= 16 else { continue }
                    for large in [UInt64(0), 15, 16, UInt64(box.size), UInt64.max, UInt64(Int.max)] {
                        var large64 = edited
                        large64.replaceSubrange(box.offset + 8..<box.offset + 16, with: Self.bigEndian(large))
                        Self.readEverything(large64, "\(name) box at \(box.offset) largesize \(large)")
                    }
                }
            }
        }
    }

    /// Bit flips anywhere, as a damaged file has: no crash, and a flip past the signature never
    /// changes what the signature says.
    @Test func bitFlipsAreAnsweredWithoutACrash() {
        var random = Seeded(state: 0x5C_4B_C4)
        for (name, data) in Self.wholeSeeds {
            for round in 0..<60 {
                var flipped = data
                let flips = Int.random(in: 1...8, using: &random)
                // Half the rounds flip only the headers, where the box check and ImageIO's parser
                // read.
                let range = round.isMultiple(of: 2) ? 0..<min(data.count, 600) : 0..<data.count
                var past = true
                for _ in 0..<flips {
                    let index = Int.random(in: range, using: &random)
                    past = past && index >= 64
                    flipped[index] ^= 1 << UInt8.random(in: 0...7, using: &random)
                }
                if past { #expect(ImageType(signatureOf: flipped) == .heic, "\(name) round \(round)") }
                Self.readEverything(flipped, "\(name) round \(round)")
            }
        }
    }

    /// Random bytes, alone or behind a HEIC's file type box, and slices that do not start at
    /// index 0: no crash, and nothing random opens.
    @Test func randomBytesAreRejected() {
        var random = Seeded(state: 2026_12_07)
        let header = Fixture.photoHEIC.prefix(36)
        for round in 0..<400 {
            let count = Int.random(in: 0...512, using: &random)
            let bytes = Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &random) })
            #expect(!Self.readEverything(bytes, "random \(round)"))
            #expect(!Self.readEverything(header + bytes, "header and random \(round)"))
            let offset = Int.random(in: 0...16, using: &random)
            let sliced = (Data(count: offset) + header + bytes).dropFirst(offset)
            #expect(ImageType(signatureOf: sliced) == .heic)
            #expect(!Self.readEverything(sliced, "slice \(round)"))
        }
    }

    /// A whole file read through a slice that does not start at index 0 reads as the file does.
    @Test func aSliceReadsAsTheWholeFile() {
        for (name, data) in Self.wholeSeeds {
            let sliced = (Data(count: 7) + data).dropFirst(7)
            #expect(HEIC.topLevelBoxesFit(sliced), "\(name)")
            #expect(Self.readEverything(sliced, "\(name) slice"))
        }
    }

    static func bigEndian(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
