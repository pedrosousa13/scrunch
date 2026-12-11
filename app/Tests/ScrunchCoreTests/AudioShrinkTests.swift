import AVFoundation
import Foundation
@testable import ScrunchCore
import Testing

/// Sound files (#139), dropped and shrunk through the real decoder helper's code: a WAV becomes
/// an MP3, an AIFF or a FLAC an AAC file (M4A), saved as a file in another format is (#159), with
/// their tags and their cover art, smaller. At Lossless a sound is left as it is.
@Suite struct AudioShrinkTests {
    /// The backups and History in `folder/Store`, the dropped files in `folder`.
    private struct Setup {
        let folder: URL
        let backups: BackupStore
        let history: HistoryStore

        init(_ folder: URL) {
            self.folder = folder
            backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000),
                backups: backups, copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
        }

        func shrinker() -> DroppedFileShrinker {
            DroppedFileShrinker(engine: InProcessHelper().engine(), backups: backups, history: history)
        }

        func file(_ name: String, _ data: Data) throws -> URL {
            let file = folder.appending(path: name)
            try data.write(to: file)
            return file
        }

        /// The names in the drop's folder, but the store.
        var names: Set<String> { Set(folders(in: folder)).subtracting(["Store"]) }
    }

    private func drop(
        _ urls: [URL], on shrinker: DroppedFileShrinker, quality: QualityPreset = .balanced,
        metadata: MetadataPolicy = MetadataPolicy(), destination: ShrunkFileDestination = .inPlace
    ) async -> DroppedFileShrinker.Result {
        // Settings > Formats' choice does not apply to a sound.
        let options = DroppedFileShrinker.Options(
            quality: quality, metadata: metadata, shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false,
            pureRustJPEG: false, keepFileAttributes: true, destination: destination, outputFormat: .webp
        )
        return await shrinker.enqueue(urls, options: options).value
    }

    /// What AVFoundation reads of a sound file: its duration in seconds, its first track's
    /// format, its estimated bit rate, and its metadata by identifier.
    private struct Sound {
        let duration: Double
        let format: AudioFormatID
        let bitRate: Float
        let metadata: [String: Any]

        init(_ file: URL) async throws {
            let asset = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            duration = try await asset.load(.duration).seconds
            let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let description = try #require(try await track.load(.formatDescriptions).first)
            format = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)).pointee.mFormatID
            bitRate = try await track.load(.estimatedDataRate)
            var metadata: [String: Any] = [:]
            for format in try await asset.load(.availableMetadataFormats) {
                for item in try await asset.loadMetadata(for: format) {
                    if let identifier = item.identifier?.rawValue, let value = try await item.load(.value) {
                        metadata[identifier] = value
                    }
                }
            }
            self.metadata = metadata
        }

        func text(_ identifier: String) -> String? { metadata[identifier] as? String }
        func data(_ identifier: String) -> Data? { metadata[identifier] as? Data }
    }

    /// A WAV at Balanced becomes an MP3 beside it, smaller and as long within 50 ms, with its
    /// tags; the WAV goes to the backup.
    @Test func aWAVBecomesASmallerMP3WithItsTags() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Song.wav", Fixture.songWAV)

            let result = await drop([file], on: setup.shrinker())

            #expect(setup.names == ["Song.mp3"])
            let mp3 = folder.appending(path: "Song.mp3")
            let written = try Data(contentsOf: mp3)
            #expect(written.count < Fixture.songWAV.count)
            #expect(result.outcome == .replaced(
                before: Fixture.songWAV.count, after: written.count, historyEntry: result.outcome.historyEntry,
                formats: FormatChange(from: .wav, to: .mp3)
            ))
            let sound = try await Sound(mp3)
            #expect(sound.format == kAudioFormatMPEGLayer3)
            #expect(abs(sound.duration - 1.0) <= 0.05, "\(sound.duration) s")
            #expect(sound.text("id3/TIT2") == "Test Tone")
            #expect(sound.text("id3/TPE1") == "Scrunch")
            #expect(sound.text("id3/TALB") == "Fixtures")
            #expect(sound.text("id3/TRCK") == "3")
        }
    }

    /// Smallest makes the MP3 smaller than Balanced does: about V5 against V2.
    @Test func smallestMakesASmallerMP3ThanBalanced() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let balanced = try setup.file("Balanced.wav", Fixture.songWAV)
            let smallest = try setup.file("Smallest.wav", Fixture.songWAV)

            _ = await drop([balanced], on: setup.shrinker(), quality: .balanced)
            _ = await drop([smallest], on: setup.shrinker(), quality: .smallest)

            let sizes = try ["Balanced.mp3", "Smallest.mp3"].map { try Data(contentsOf: folder.appending(path: $0)).count }
            #expect(sizes[1] < sizes[0], "\(sizes)")
        }
    }

    /// An AIFF or a FLAC becomes an AAC file in M4A, smaller and as long, with its tags and its
    /// cover art, which is smaller than it was; at Balanced about 256 kbps, at Smallest 160.
    @Test(arguments: [
        ("Song.aiff", Fixture.songAIFF, QualityPreset.balanced), ("Song.flac", Fixture.songFLAC, .balanced),
        ("Song.aiff", Fixture.songAIFF, .smallest), ("Song.flac", Fixture.songFLAC, .smallest),
    ])
    func anAIFFOrFLACBecomesASmallerAACFile(_ name: String, _ data: Data, _ quality: QualityPreset) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file(name, data)
            let type = try #require(ImageType(signatureOf: data))

            let result = await drop([file], on: setup.shrinker(), quality: quality)

            #expect(setup.names == ["Song.m4a"])
            let m4a = folder.appending(path: "Song.m4a")
            let written = try Data(contentsOf: m4a)
            #expect(written.count < data.count)
            #expect(result.outcome == .replaced(
                before: data.count, after: written.count, historyEntry: result.outcome.historyEntry,
                formats: FormatChange(from: type, to: .m4a)
            ))
            let sound = try await Sound(m4a)
            #expect(sound.format == kAudioFormatMPEG4AAC)
            #expect(abs(sound.duration - 1.0) <= 0.05, "\(sound.duration) s")
            // The encoder's average bit rate: at most the preset's, less on this quiet sound.
            let target: Float = quality == .balanced ? 256_000 : 160_000
            #expect(sound.bitRate <= target * 1.05 && sound.bitRate >= target * 0.5, "\(sound.bitRate) bps")
            #expect(sound.text("itsk/%A9nam") == "Test Tone")
            #expect(sound.text("itsk/%A9ART") == "Scrunch")
            #expect(sound.text("itsk/%A9alb") == "Fixtures")
            #expect(sound.data("itsk/trkn")?.prefix(4) == Data([0, 0, 0, 3]))
            let cover = try #require(sound.data("itsk/covr"))
            #expect(cover.starts(with: [0xFF, 0xD8, 0xFF]))
            #expect(cover.count < Fixture.songCoverSize, "the cover is \(cover.count) bytes")
        }
    }

    /// A one-channel AIFF of `seconds` of loud white noise at `sampleRate`, 16-bit, written by
    /// AVFoundation: noise makes the AAC encoder spend all the bit rate it may.
    private func monoNoiseAIFF(sampleRate: Double, seconds: Double = 1) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appending(path: "scrunch-mono-\(UUID().uuidString).aiff")
        defer { try? FileManager.default.removeItem(at: url) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: true,
        ]
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        var random = SystemRandomNumberGenerator()
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = Float.random(in: -0.5...0.5, using: &random) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    /// A one-channel sound gets the preset's whole AAC bit rate, as two channels do: 256 kbps at
    /// Balanced, 160 kbps at Smallest, which the encoder takes for one channel at 44.1 kHz. At
    /// 22.05 kHz the encoder takes at most 64 kbps for one channel, so it gets that.
    @Test(arguments: [
        (44100.0, QualityPreset.balanced, Float(256_000)), (44100, .smallest, 160_000), (22050, .balanced, 64000),
    ])
    func aOneChannelSoundGetsThePresetsWholeBitRate(
        _ sampleRate: Double, _ quality: QualityPreset, _ target: Float
    ) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Mono.aiff", try monoNoiseAIFF(sampleRate: sampleRate))

            _ = await drop([file], on: setup.shrinker(), quality: quality)

            #expect(setup.names == ["Mono.m4a"])
            let sound = try await Sound(folder.appending(path: "Mono.m4a"))
            // Noise takes the whole rate, and over 1 s the encoder's average may pass it a little;
            // half the rate would be under the lower bound.
            #expect(sound.bitRate <= target * 1.15 && sound.bitRate >= target * 0.8, "\(sound.bitRate) bps")
        }
    }

    /// At Lossless every sound stays as it is: MP3 and AAC lose detail.
    @Test func atLosslessEverySoundIsLeftAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let files = [
                ("Song.wav", Fixture.songWAV), ("Song.aiff", Fixture.songAIFF), ("Song.flac", Fixture.songFLAC),
            ]
            for (name, data) in files {
                let file = try setup.file(name, data)

                let result = await drop([file], on: setup.shrinker(), quality: .lossless)

                #expect(result.outcome == .skipped(.losslessPreset), "\(name)")
                #expect(try Data(contentsOf: file) == data, "\(name)")
            }
            #expect(setup.names == ["Song.wav", "Song.aiff", "Song.flac"])
        }
    }

    /// A sound whose AAC file is not smaller is left as it is: no M4A is written.
    @Test func aSoundThatDoesNotGetSmallerIsLeftAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Silence.flac", Fixture.silenceFLAC)

            let result = await drop([file], on: setup.shrinker())

            #expect(result.outcome == .unchanged(size: Fixture.silenceFLAC.count, reason: .alreadyOptimal))
            #expect(setup.names == ["Silence.flac"])
            #expect(try Data(contentsOf: file) == Fixture.silenceFLAC)
        }
    }

    /// "Remove location" (the default) removes the FLAC's LOCATION tag; with it off, the tag
    /// stays.
    @Test(arguments: [true, false])
    func removeLocationRemovesTheLocationTag(_ removeLocation: Bool) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Song.flac", Fixture.songFLAC)

            _ = await drop([file], on: setup.shrinker(), metadata: MetadataPolicy(removeLocation: removeLocation))

            let sound = try await Sound(folder.appending(path: "Song.m4a"))
            #expect(sound.text("itlk/com.apple.iTunes.LOCATION") == (removeLocation ? nil : "Lisbon"))
            #expect(sound.text("itsk/%A9nam") == "Test Tone")
        }
    }

    /// Undo puts the original sound back under its name and removes the converted file.
    @Test func undoPutsTheOriginalSoundBack() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Song.wav", Fixture.songWAV)
            let result = await drop([file], on: setup.shrinker())
            await setup.history.finishWrites()
            #expect(setup.names == ["Song.mp3"])

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredInFile)
            #expect(setup.names == ["Song.wav"])
            #expect(try Data(contentsOf: file) == Fixture.songWAV)
        }
    }

    /// History > Restore of a converted sound puts the original back under its name and removes
    /// the converted file, as for a file in another format (#159).
    @Test func historyRestorePutsTheOriginalSoundBack() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Song.flac", Fixture.songFLAC)
            _ = await drop([file], on: setup.shrinker())
            await setup.history.finishWrites()
            #expect(setup.names == ["Song.m4a"])
            let entry = try #require(await setup.history.pruneAndList().first)

            let restore = await setup.history.copyOriginal(
                of: entry, keepFileAttributes: false, to: FakePasteboard(png: Fixture.minimal)
            )

            #expect(restore == .restoredInFile)
            #expect(setup.names == ["Song.flac"])
            #expect(try Data(contentsOf: file) == Fixture.songFLAC)
        }
    }

    /// With an output folder (#109), a dropped sound's MP3 is written there under the original's
    /// name with its new extension, and the original stays as it was; History > Restore deletes
    /// the MP3.
    @Test func aSoundGoesToTheOutputFolderInItsNewFormat() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Song.wav", Fixture.songWAV)
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let destination = ShrunkFileDestination.folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))

            let result = await drop([file], on: setup.shrinker(), destination: destination)

            #expect(try Data(contentsOf: file) == Fixture.songWAV)
            #expect(setup.names == ["Song.wav", "Out"])
            #expect(folders(in: output) == ["Song.mp3"])
            let written = try Data(contentsOf: output.appending(path: "Song.mp3"))
            #expect(written.count < Fixture.songWAV.count)
            #expect(result.outcome == .replaced(
                before: Fixture.songWAV.count, after: written.count, historyEntry: result.outcome.historyEntry,
                formats: FormatChange(from: .wav, to: .mp3)
            ))
            #expect(try await Sound(output.appending(path: "Song.mp3")).format == kAudioFormatMPEGLayer3)
            await setup.history.finishWrites()
            let entry = try #require(await setup.history.pruneAndList().first)

            let restore = await setup.history.copyOriginal(
                of: entry, keepFileAttributes: false, to: FakePasteboard(png: Fixture.minimal)
            )

            #expect(restore == .restoredInFile)
            #expect(folders(in: output).isEmpty)
            #expect(try Data(contentsOf: file) == Fixture.songWAV)
        }
    }
}
