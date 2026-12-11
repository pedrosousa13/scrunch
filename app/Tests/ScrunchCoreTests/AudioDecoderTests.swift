import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Testing

/// Sound input (#139) in the decoder helper: a WAV, AIFF or FLAC file is checked and its tags read
/// by the engine, then decoded by AVFoundation to 32-bit float samples, there and nowhere else.
@Suite struct AudioDecoderTests {
    /// A sound as the helper opens and decodes it: its format, every sample, interleaved, and
    /// its tags.
    struct Decoded: @unchecked Sendable {
        let sampleRate: Int
        let channels: Int
        let samples: [Float]
        let tags: AudioTags
    }

    /// Opens and decodes `data` on a dispatch queue, as the helper does on its request queue:
    /// AVFoundation's reader waits on Swift's cooperative pool, so tests running at once must not
    /// block every thread of that pool in it.
    static func decode(_ data: Data, policy: ScrunchEngine.MetadataPolicy = defaultPolicy) async throws -> Decoded {
        try await offThePool {
            let input = try AudioInput(data, policy: policy)
            var all: [Float] = []
            try input.readSamples { all += $0 }
            return Decoded(sampleRate: input.sampleRate, channels: input.channels, samples: all, tags: input.tags)
        }
    }

    static func offThePool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(with: Result { try work() }) }
        }
    }

    static let defaultPolicy = ScrunchEngine.MetadataPolicy(removeLocation: true, keepOther: false)

    @Test(arguments: [("WAV", Fixture.songWAV), ("AIFF", Fixture.songAIFF), ("FLAC", Fixture.songFLAC)])
    func aSoundDecodesToItsSamplesAndTags(_ name: String, _ data: Data) async throws {
        let input = try await Self.decode(data)

        #expect(input.sampleRate == 44100, "\(name)")
        #expect(input.channels == 2, "\(name)")
        let samples = input.samples
        #expect(samples.count == 44100 * 2, "\(name)")
        // The tone is there: not silence, and within full scale.
        #expect(samples.contains { abs($0) > 0.05 }, "\(name)")
        #expect(samples.allSatisfy { abs($0) <= 1 }, "\(name)")
        #expect(input.tags.title == "Test Tone", "\(name)")
        #expect(input.tags.artist == "Scrunch", "\(name)")
        #expect(input.tags.album == "Fixtures", "\(name)")
        #expect(input.tags.track == "3", "\(name)")
    }

    /// The AIFF's ID3 cover and the FLAC's picture are read as the JPEG they are.
    @Test(arguments: [("AIFF", Fixture.songAIFF), ("FLAC", Fixture.songFLAC)])
    func theCoverArtIsRead(_ name: String, _ data: Data) async throws {
        let cover = try #require(try await Self.decode(data).tags.cover, "\(name)")
        #expect(cover.starts(with: [0xFF, 0xD8, 0xFF]), "\(name)")
        #expect(cover.count > 5000, "\(name)")
    }

    /// The FLAC's LOCATION comment is kept only when the policy keeps the location.
    @Test func theLocationIsReadOnlyWhenThePolicyKeepsIt() async throws {
        let removed = try await Self.decode(Fixture.songFLAC)
        let kept = try await Self.decode(Fixture.songFLAC, policy: .init(removeLocation: false, keepOther: false))

        #expect(removed.tags.location == nil)
        #expect(kept.tags.location == "Lisbon")
    }

    /// `songWAV` with its RIFF size and its data chunk's size set as a recording or streaming tool
    /// leaves them: nil keeps the true size.
    static func songWAV(riffSize: UInt32?, dataSize: UInt32?) throws -> Data {
        var data = Fixture.songWAV
        func set(_ size: UInt32, at offset: Int) {
            withUnsafeBytes(of: size.littleEndian) { data.replaceSubrange(offset..<offset + 4, with: $0) }
        }
        if let riffSize { set(riffSize, at: 4) }
        // The data chunk is the last: its header is the last "data" in the file before the samples.
        let header = try #require(data.range(of: Data("data".utf8), options: [], in: 12..<data.count))
        #expect(data.count - header.upperBound - 4 == 44100 * 4, "the data chunk is the last")
        if let dataSize { set(dataSize, at: header.upperBound) }
        return data
    }

    /// A WAV whose RIFF size is 0xFFFFFFFF or larger than the file, or whose data chunk's size is
    /// 0xFFFFFFFF, as recording and streaming tools write it, decodes to all its samples.
    @Test(arguments: [
        (UInt32?(0xFFFF_FFFF), UInt32?.none), (UInt32(Fixture.songWAV.count) + 1000, nil), (nil, 0xFFFF_FFFF),
        (0xFFFF_FFFF, 0xFFFF_FFFF),
    ])
    func aWAVWithPlaceholderSizesDecodes(_ riffSize: UInt32?, _ dataSize: UInt32?) async throws {
        let input = try await Self.decode(try Self.songWAV(riffSize: riffSize, dataSize: dataSize))

        #expect(input.channels == 2)
        #expect(input.samples.count == 44100 * 2)
        #expect(input.tags.title == "Test Tone")
    }

    /// A WAV whose last chunk has an odd size and no pad byte, with a RIFF size that counts the
    /// pad, decodes to all its samples.
    @Test func aWAVWhoseLastChunkHasNoPadByteDecodes() async throws {
        var data = Fixture.songWAV + Data("junk".utf8) + Data([3, 0, 0, 0]) + Data("abc".utf8)
        withUnsafeBytes(of: UInt32(data.count - 8 + 1).littleEndian) { data.replaceSubrange(4..<8, with: $0) }

        let input = try await Self.decode(data)

        #expect(input.samples.count == 44100 * 2)
    }

    /// The engine reads a WAV whose RIFF or data size is 0 to the end of the file, but
    /// AVFoundation refuses to decode it (macOS 27): the helper fails such a sound, with an error.
    @Test(arguments: [(UInt32?(0), UInt32?.none), (nil, 0), (0, 0)])
    func aWAVWithASizeOf0IsRefusedByAVFoundation(_ riffSize: UInt32?, _ dataSize: UInt32?) async throws {
        let data = try Self.songWAV(riffSize: riffSize, dataSize: dataSize)
        #expect(try readAudio(input: data, policy: Self.defaultPolicy).frames == 44100)

        await #expect(throws: (any Error).self) { try await Self.decode(data) }
    }

    /// A sound cut short is refused: in its chunks or blocks before AVFoundation reads it, and in
    /// its frames when AVFoundation decodes fewer than the file says. So is a file that is not a
    /// sound.
    @Test(arguments: [("WAV", Fixture.songWAV), ("AIFF", Fixture.songAIFF), ("FLAC", Fixture.songFLAC)])
    func aSoundCutShortIsRefused(_ name: String, _ data: Data) async {
        for cut in [data.count / 2, data.count - 1000, 40] {
            await #expect(throws: (any Error).self, "\(name) cut at \(cut)") { try await Self.decode(data.prefix(cut)) }
        }
        await #expect(throws: (any Error).self) { try await Self.decode(Fixture.photoJPEG) }
    }
}
