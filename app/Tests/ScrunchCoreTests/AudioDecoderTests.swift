import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Testing

/// Sound input (#139) in the decoder helper: a WAV, AIFF or FLAC file is checked and its tags read
/// by the engine, then decoded by AVFoundation to 32-bit float samples, there and nowhere else.
@Suite struct AudioDecoderTests {
    /// Every sample of `data`, interleaved, as the helper reads them.
    static func samples(of input: AudioInput) throws -> [Float] {
        var all: [Float] = []
        try input.readSamples { all += $0 }
        return all
    }

    static let defaultPolicy = ScrunchEngine.MetadataPolicy(removeLocation: true, keepOther: false)

    @Test(arguments: [("WAV", Fixture.songWAV), ("AIFF", Fixture.songAIFF), ("FLAC", Fixture.songFLAC)])
    func aSoundDecodesToItsSamplesAndTags(_ name: String, _ data: Data) throws {
        let input = try AudioInput(data, policy: Self.defaultPolicy)

        #expect(input.sampleRate == 44100, "\(name)")
        #expect(input.channels == 2, "\(name)")
        let samples = try Self.samples(of: input)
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
    func theCoverArtIsRead(_ name: String, _ data: Data) throws {
        let cover = try #require(try AudioInput(data, policy: Self.defaultPolicy).tags.cover, "\(name)")
        #expect(cover.starts(with: [0xFF, 0xD8, 0xFF]), "\(name)")
        #expect(cover.count > 5000, "\(name)")
    }

    /// The FLAC's LOCATION comment is kept only when the policy keeps the location.
    @Test func theLocationIsReadOnlyWhenThePolicyKeepsIt() throws {
        let removed = try AudioInput(Fixture.songFLAC, policy: Self.defaultPolicy)
        let kept = try AudioInput(Fixture.songFLAC, policy: .init(removeLocation: false, keepOther: false))

        #expect(removed.tags.location == nil)
        #expect(kept.tags.location == "Lisbon")
    }

    /// A sound cut short is refused: in its chunks or blocks before AVFoundation reads it, and in
    /// its frames when AVFoundation decodes fewer than the file says. So is a file that is not a
    /// sound.
    @Test(arguments: [("WAV", Fixture.songWAV), ("AIFF", Fixture.songAIFF), ("FLAC", Fixture.songFLAC)])
    func aSoundCutShortIsRefused(_ name: String, _ data: Data) {
        for cut in [data.count / 2, data.count - 1000, 40] {
            #expect(throws: (any Error).self, "\(name) cut at \(cut)") {
                try Self.samples(of: AudioInput(data.prefix(cut), policy: Self.defaultPolicy))
            }
        }
        #expect(throws: (any Error).self) { try AudioInput(Fixture.photoJPEG, policy: Self.defaultPolicy) }
    }
}
