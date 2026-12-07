import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Testing

/// A fuzz pass over the Swift code that reads untrusted WebP bytes (#162): the signature check
/// (`ImageType(signatureOf:)`), the chunk check (`WebP.chunksFit`) and ImageIO's open and decode
/// behind it (`ImageIOInput.open`, `ImageIOInput.still`, `ImageIOInput.pixels`), and the PNG the
/// engine converts from (`ImageIOInput.png`). Seeded random bytes and mutations of the WebP
/// fixtures and fuzz corpus files: truncations, bit flips, and RIFF and chunk size edits. Each
/// input must be answered without a crash, and the answers must be sane. Deterministic: the same
/// seed gives the same inputs on every run, and no assertion depends on time.
@Suite struct WebPInputFuzzTests {
    /// The WebP files the mutations start from: the app's fixtures and the engine's fuzz corpus.
    static let seeds: [(name: String, data: Data)] = {
        let corpus = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/fuzz/corpus/untrusted_input").standardized
        let files = (try? FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)) ?? []
        let corpusFiles = files.filter { $0.pathExtension == "webp" }.sorted { $0.path < $1.path }
            .compactMap { url in (try? Data(contentsOf: url)).map { (url.lastPathComponent, $0) } }
        return [("photo.webp", Fixture.photoWebP), ("animated.webp", Fixture.animatedWebP)] + corpusFiles
    }()

    /// The seeds whose chunks all fit: whole files, not the corpus's truncated one.
    static var wholeSeeds: [(name: String, data: Data)] { seeds.filter { WebP.chunksFit($0.data) } }

    /// The offsets and sizes of a whole file's chunks, after the 12-byte RIFF header.
    static func chunks(_ data: Data) -> [(offset: Int, size: Int)] {
        var chunks: [(Int, Int)] = []
        var offset = 12
        while offset + 8 <= data.count {
            let size = Int(data[offset + 4..<offset + 8].reversed().bigEndianValue)
            chunks.append((offset, size))
            offset += 8 + size + size % 2
        }
        return chunks
    }

    /// Runs every reader on `data` and checks what holds for any input. Returns whether ImageIO
    /// opened it.
    @discardableResult
    static func readEverything(_ data: Data, _ label: @autoclosure () -> String) -> Bool {
        let type = ImageType(signatureOf: data)
        // WebP only from a RIFF header of form type WebP at the start.
        if type == .webp {
            #expect(data.count >= 12 && data.prefix(4) == Data("RIFF".utf8), "\(label())")
            #expect(data.dropFirst(8).prefix(4) == Data("WEBP".utf8), "\(label())")
        }
        let fits = WebP.chunksFit(data)
        guard let opened = try? ImageIOInput.open(data, as: .webp) else { return false }
        // Nothing with a cut-short chunk is opened.
        #expect(fits, "\(label())")
        #expect(opened.width > 0 && opened.height > 0, "\(label())")
        #expect(opened.width <= ImageIOInput.maximumDimension && opened.height <= ImageIOInput.maximumDimension, "\(label())")
        if case let .image(image, _) = try? ImageIOInput.still(data, as: .webp),
           let pixels = try? ImageIOInput.pixels(of: image, format: .webp) {
            #expect(pixels.rgba.count == pixels.width * pixels.height * 4, "\(label())")
        }
        if case let .png(png)? = try? ImageIOInput.png(
               of: data, as: .webp, policy: ScrunchEngine.MetadataPolicy(removeLocation: false, keepOther: true)
           ) {
            #expect(ImageType(signatureOf: png) == .png, "\(label())")
        }
        return true
    }

    @Test func theSeedsAreReadAsWebP() {
        #expect(Self.seeds.count >= 5)
        #expect(Self.wholeSeeds.count >= 4)
        for (name, data) in Self.wholeSeeds {
            #expect(ImageType(signatureOf: data) == .webp, "\(name)")
            #expect(Self.readEverything(data, name), "\(name)")
        }
        #expect(!Self.seeds.contains { $0.name == "truncated.webp" && WebP.chunksFit($0.data) })
    }

    /// Every cut of a whole file is rejected before ImageIO decodes it.
    @Test func everyTruncationIsRejected() {
        var random = Seeded(state: 162)
        for (name, data) in Self.wholeSeeds {
            // Every cut of a small file; for a larger one, the chunk ends and the bytes around
            // them, and random cuts.
            var cuts = Set<Int>()
            if data.count <= 4096 {
                cuts.formUnion(0..<data.count)
            } else {
                for chunk in Self.chunks(data) {
                    for delta in -9...9 { cuts.insert(chunk.offset + 8 + chunk.size + delta) }
                    for delta in 0...20 { cuts.insert(chunk.offset + delta) }
                }
                for _ in 0..<300 { cuts.insert(Int.random(in: 0..<data.count, using: &random)) }
            }
            for cut in cuts.sorted() where (0..<data.count).contains(cut) {
                #expect(!Self.readEverything(data.prefix(cut), "\(name) cut at \(cut)"))
            }
        }
    }

    /// A RIFF or chunk size off by a few bytes, either way, makes the chunks not fit; and no size,
    /// however wrong, crashes a reader or opens a file whose chunks do not fit.
    @Test func sizeEditsAreRejected() {
        var random = Seeded(state: 0x57_45_42_50)
        for (name, data) in Self.wholeSeeds {
            // The RIFF size, then each chunk's size.
            let fields: [(offset: Int, size: Int)] = [(4, data.count - 8)] + Self.chunks(data).map { ($0.offset + 4, $0.size) }
            for field in fields {
                // An odd chunk size one under its padded size still fits: its pad byte is read as
                // padding. Every other change does not.
                for delta in [-7, -4, -2, 2, 3, 7] where field.size + delta > 0 {
                    var edited = data
                    edited.replaceSubrange(field.offset..<field.offset + 4, with: Self.littleEndian(UInt32(field.size + delta)))
                    #expect(!WebP.chunksFit(edited), "\(name) size at \(field.offset) \(delta)")
                    Self.readEverything(edited, "\(name) size at \(field.offset) \(delta)")
                }
                var sizes: [UInt32] = [0, 1, 7, 8, UInt32(data.count), UInt32.max, UInt32(Int32.max)]
                for _ in 0..<12 { sizes.append(UInt32.random(in: 0...UInt32.max, using: &random)) }
                for size in sizes {
                    var edited = data
                    edited.replaceSubrange(field.offset..<field.offset + 4, with: Self.littleEndian(size))
                    Self.readEverything(edited, "\(name) size at \(field.offset) \(size)")
                }
            }
        }
    }

    /// Bit flips anywhere, as a damaged file has: no crash, and a flip past the signature never
    /// changes what the signature says.
    @Test func bitFlipsAreAnsweredWithoutACrash() {
        var random = Seeded(state: 0x5C_4B_C5)
        for (name, data) in Self.wholeSeeds {
            for round in 0..<60 {
                var flipped = data
                let flips = Int.random(in: 1...8, using: &random)
                // Half the rounds flip only the headers, where the chunk check and ImageIO's
                // parser read.
                let range = round.isMultiple(of: 2) ? 0..<min(data.count, 600) : 0..<data.count
                var past = true
                for _ in 0..<flips {
                    let index = Int.random(in: range, using: &random)
                    past = past && index >= 12
                    flipped[index] ^= 1 << UInt8.random(in: 0...7, using: &random)
                }
                if past { #expect(ImageType(signatureOf: flipped) == .webp, "\(name) round \(round)") }
                Self.readEverything(flipped, "\(name) round \(round)")
            }
        }
    }

    /// Random bytes, alone or behind a WebP's RIFF header, and slices that do not start at index
    /// 0: no crash, and nothing random opens.
    @Test func randomBytesAreRejected() {
        var random = Seeded(state: 2026_12_08)
        let header = Fixture.photoWebP.prefix(12)
        for round in 0..<400 {
            let count = Int.random(in: 0...512, using: &random)
            let bytes = Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &random) })
            #expect(!Self.readEverything(bytes, "random \(round)"))
            #expect(!Self.readEverything(header + bytes, "header and random \(round)"))
            let offset = Int.random(in: 0...16, using: &random)
            let sliced = (Data(count: offset) + header + bytes).dropFirst(offset)
            #expect(ImageType(signatureOf: sliced) == .webp)
            #expect(!Self.readEverything(sliced, "slice \(round)"))
        }
    }

    /// A whole file read through a slice that does not start at index 0 reads as the file does.
    @Test func aSliceReadsAsTheWholeFile() {
        for (name, data) in Self.wholeSeeds {
            let sliced = (Data(count: 7) + data).dropFirst(7)
            #expect(WebP.chunksFit(sliced), "\(name)")
            #expect(Self.readEverything(sliced, "\(name) slice"))
        }
    }

    static func littleEndian(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
