import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Testing

/// A fuzz pass over the code that reads untrusted sound bytes in the decoder helper (#139): the
/// signature check (`ImageType(signatureOf:)`), the engine's chunk and block check and tag reader
/// (`readAudio`) and AVFoundation's open and decode behind them (`AudioInput`). Seeded mutations
/// of the sound fixtures: truncations, bit flips, chunk and block size edits, and random bytes
/// behind each signature. Each input must be answered without a crash, and the answers must be
/// sane. Deterministic: the same seed gives the same inputs on every run, and no assertion
/// depends on time.
@Suite struct AudioInputFuzzTests {
    static let seeds: [(name: String, data: Data)] = [
        ("song.wav", Fixture.songWAV), ("song.aiff", Fixture.songAIFF), ("song.flac", Fixture.songFLAC),
        ("silence.flac", Fixture.silenceFLAC),
    ]

    static let policies = [
        ScrunchEngine.MetadataPolicy(removeLocation: true, keepOther: false),
        ScrunchEngine.MetadataPolicy(removeLocation: false, keepOther: true),
    ]

    /// Opens and decodes `data` as the helper does, and checks what holds for any input. Returns
    /// whether it decoded to its end.
    @discardableResult
    static func readEverything(_ data: Data, _ label: @autoclosure () -> String, policy: Int = 0) -> Bool {
        let type = ImageType(signatureOf: data)
        guard let input = try? AudioInput(data, policy: policies[policy % policies.count]) else { return false }
        // Only a sound's signature opens.
        #expect([.wav, .aiff, .flac].contains(type), "\(label())")
        #expect((1...2).contains(input.channels), "\(label())")
        #expect(input.sampleRate > 0, "\(label())")
        if let cover = input.tags.cover {
            #expect(cover.starts(with: [0xFF, 0xD8, 0xFF]) || cover.starts(with: [0x89, 0x50, 0x4E, 0x47]), "\(label())")
        }
        if policy.isMultiple(of: 2) { #expect(input.tags.location == nil, "\(label())") }
        var (count, finite) = (0, true)
        do {
            try input.readSamples { samples in
                count += samples.count
                finite = finite && samples.allSatisfy(\.isFinite)
            }
        } catch {
            return false
        }
        #expect(finite, "\(label())")
        #expect(count.isMultiple(of: input.channels), "\(label())")
        return true
    }

    @Test func theSeedsDecode() {
        for (name, data) in Self.seeds {
            #expect(Self.readEverything(data, name), "\(name)")
        }
    }

    /// No cut of a file decodes: its chunks or blocks are cut short, or its frames are.
    @Test func everyTruncationIsRejected() {
        var random = Seeded(state: 139)
        for (name, data) in Self.seeds {
            var cuts = Set<Int>(0..<min(data.count, 300))
            for _ in 0..<40 { cuts.insert(Int.random(in: 0..<data.count, using: &random)) }
            for cut in cuts.sorted() {
                #expect(!Self.readEverything(data.prefix(cut), "\(name) cut at \(cut)"), "\(name) cut at \(cut)")
            }
        }
    }

    /// Bit flips, half of the rounds in the headers where the parsers read: no crash.
    @Test func bitFlipsAreAnsweredWithoutACrash() {
        var random = Seeded(state: 0x41_55_44)
        for (name, data) in Self.seeds {
            for round in 0..<40 {
                var flipped = data
                let range = round.isMultiple(of: 2) ? 0..<min(data.count, 400) : 0..<data.count
                for _ in 0..<Int.random(in: 1...8, using: &random) {
                    flipped[Int.random(in: range, using: &random)] ^= 1 << UInt8.random(in: 0...7, using: &random)
                }
                Self.readEverything(flipped, "\(name) round \(round)", policy: round)
            }
        }
    }

    /// Any 32-bit value in the size fields of the first chunks or blocks: no crash.
    @Test func sizeEditsAreAnsweredWithoutACrash() {
        var random = Seeded(state: 0x53_49_5A)
        for (name, data) in Self.seeds {
            // The RIFF or FORM size and the first chunks' sizes; a FLAC's first block lengths.
            let offsets = data.starts(with: Array("fLaC".utf8)) ? [5, 43, 47] : [4, 16, 20, 36, 40, 44]
            for offset in offsets where offset + 4 <= data.count {
                var sizes: [UInt32] = [0, 1, 7, 8, 33, 34, UInt32(data.count), UInt32.max, UInt32(Int32.max)]
                for _ in 0..<8 { sizes.append(UInt32.random(in: 0...UInt32.max, using: &random)) }
                for size in sizes {
                    var edited = data
                    withUnsafeBytes(of: size.bigEndian) { edited.replaceSubrange(offset..<offset + 4, with: $0) }
                    Self.readEverything(edited, "\(name) size \(size) at \(offset)")
                    withUnsafeBytes(of: size.littleEndian) { edited.replaceSubrange(offset..<offset + 4, with: $0) }
                    Self.readEverything(edited, "\(name) size \(size) at \(offset), little-endian", policy: 1)
                }
            }
        }
    }

    /// Random bytes behind each sound's header, and slices that do not start at index 0: no
    /// crash, and nothing random decodes.
    @Test func randomBytesAreRejected() {
        var random = Seeded(state: 2026_12_11)
        for (name, data) in Self.seeds {
            let header = data.prefix(12)
            for round in 0..<60 {
                let count = Int.random(in: 0...512, using: &random)
                let bytes = Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &random) })
                let offset = Int.random(in: 0...16, using: &random)
                let sliced = (Data(count: offset) + header + bytes).dropFirst(offset)
                #expect(!Self.readEverything(sliced, "\(name) random \(round)"))
            }
        }
    }
}
