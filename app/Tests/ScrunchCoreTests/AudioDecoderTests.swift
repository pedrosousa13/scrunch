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
