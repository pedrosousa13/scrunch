import Foundation
@testable import ScrunchCore
import Testing

/// Convert (#122) on the capsule: the run's original is converted to another format at the run's
/// preset, with the conversion a file saved in another format gets (#159), and written where the
/// run wrote its result, as Fit under (#121) writes it. The capsule's Convert comes from the
/// run's `ResultDownscaler`, made as the app makes it, with `CappingEngine` for the engine.
@Suite struct ConvertTests {
    /// A PNG signature, so the clipboard and a file read it as a PNG.
    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 1, count: 92)
    /// A JPEG signature, so a file of it reads as a JPEG.
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 1, count: 96)
    private static let size = PixelSize(width: 1000, height: 800)

    private let settings = ResultDownscaler.Settings(
        metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: false
    )

    /// A clipboard run on a copied PNG and the capsule's downscaler for it.
    private struct Clipboard {
        let pasteboard: FakePasteboard
        let original: OriginalKeeper
        let downscaler: ResultDownscaler
    }

    private func clipboardRun(_ engine: CappingEngine, quality: QualityPreset = .balanced) async throws -> Clipboard {
        let pasteboard = FakePasteboard(png: Self.png)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let outcome = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, original: original, metadata: MetadataPolicy(), encoders: EncoderSwitches()
        ).run(quality: quality)
        let downscaler = try #require(ResultDownscaler(
            for: outcome, userFileRuns: [], fileSource: nil, clipboard: original,
            backups: BackupStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)),
            engine: engine, settings: settings
        ))
        return Clipboard(pasteboard: pasteboard, original: original, downscaler: downscaler)
    }

    @Test func aCopiedPNGConvertedToWebPPutsAWebPOnTheClipboardAndUndoPutsThePNGBack() async throws {
        let engine = CappingEngine(size: Self.size)
        let run = try await clipboardRun(engine)

        let result = await run.downscaler.convert(to: .webp)

        #expect(result == .converted(before: Self.png.count, after: CappingEngine.converted.count, from: .png, to: .webp, dimensions: nil))
        #expect(await run.pasteboard.image == CappingEngine.converted)
        #expect(await run.pasteboard.imageType == .webp)
        // From the run's original, not from the shrunk result.
        #expect(await engine.requests.last == .convert(Self.png, to: .webp))

        #expect(await run.original.restore())

        #expect(await run.pasteboard.image == Self.png)
        #expect(await run.pasteboard.imageType == .png)
    }

    /// A conversion the format cannot take (an HDR image it would flatten), or one the engine
    /// fails, writes nothing: the last result stays as it was, and the capsule says it skipped.
    @Test(arguments: [
        (EngineFailure.unchanged(.hdr), ConvertResult.unchanged(.hdr)),
        (EngineFailure.helperFailed("the helper crashed"), ConvertResult.failed),
    ])
    func aConversionThatFailsLeavesTheLastResultAsItWas(failure: EngineFailure, expected: ConvertResult) async throws {
        let run = try await clipboardRun(CappingEngine(size: Self.size, convertFailure: failure))
        let writes = await run.pasteboard.writeCount

        let result = await run.downscaler.convert(to: .webp)

        #expect(result == expected)
        #expect(await run.pasteboard.writeCount == writes)
        #expect(await run.pasteboard.image == CappingEngine.optimized)
        #expect(await run.pasteboard.imageType == .png)
        // The minus button still works on the result in its own format.
        let pressed = try #require(await run.downscaler.press())
        #expect(pressed.formats == nil)
        #expect(await run.pasteboard.imageType == .png)
    }

    /// As for a file saved in another format (#159): at Lossless, no JPEG or AVIF, which the
    /// engine makes lossy even then.
    @Test(arguments: [ImageType.jpeg, .avif])
    func aLossyFormatAtLosslessIsSkipped(format: ImageType) async throws {
        let engine = CappingEngine(size: Self.size)
        let run = try await clipboardRun(engine, quality: .lossless)
        let requests = await engine.requests.count

        #expect(await run.downscaler.convert(to: format) == .refused(.lossyFormatAtLossless))
        #expect(await engine.requests.count == requests)
        #expect(await run.pasteboard.imageType == .png)
    }

    /// After a conversion, the minus button and Fit under keep the new format: the original is
    /// downscaled at the highest quality, then converted at the preset; or converted at the
    /// highest quality, then fitted. A conversion after a press keeps the press's size.
    @Test func downscaleAndFitUnderAfterAConversionKeepTheNewFormat() async throws {
        let engine = CappingEngine(size: Self.size)
        let run = try await clipboardRun(engine)
        _ = await run.downscaler.convert(to: .jpeg)

        let pressed = try #require(await run.downscaler.press())

        #expect(pressed.formats == FormatChange(from: .png, to: .jpeg))
        #expect(pressed.size == CappingEngine.converted.count)
        #expect(await run.pasteboard.imageType == .jpeg)
        #expect(await engine.requests.suffix(2) == [
            .downscale(Self.png, crop: nil, percent: 75, longestSide: nil, quality: .lossless),
            .convert(CappingEngine.capped, to: .jpeg),
        ])

        let fitted = await run.downscaler.fit(under: 25)

        #expect(fitted == .fitted(before: Self.png.count, after: CappingEngine.fitted.count, limit: 25, downscaled: false))
        #expect(await run.pasteboard.image == CappingEngine.fitted)
        #expect(await run.pasteboard.imageType == .jpeg)
        #expect(await engine.requests.suffix(2) == [.convert(Self.png, to: .jpeg), .fit(CappingEngine.converted, as: .jpeg)])

        let webp = await run.downscaler.convert(to: .webp)

        #expect(webp == .converted(
            before: Self.png.count, after: CappingEngine.converted.count, from: .png, to: .webp,
            dimensions: PixelSize(width: 2560, height: 1600)
        ))
        #expect(await engine.requests.suffix(2) == [
            .downscale(Self.png, crop: nil, percent: 75, longestSide: nil, quality: .lossless),
            .convert(CappingEngine.capped, to: .webp),
        ])
        // A WebP is fitted from the original, in WebP, with no conversion first (#246).
        let fittedWebP = await run.downscaler.fit(under: 25)

        #expect(fittedWebP == .fitted(before: Self.png.count, after: CappingEngine.fitted.count, limit: 25, downscaled: false))
        #expect(await run.pasteboard.image == CappingEngine.fitted)
        #expect(await run.pasteboard.imageType == .webp)
        #expect(await engine.requests.last == .fit(Self.png, as: .webp))
    }

    /// Over Maximum size (#119), the conversion starts from the capped result, as the minus
    /// button and Fit under do.
    @Test func aConversionOfACappedCopyStartsFromTheCappedResult() async throws {
        let pasteboard = FakePasteboard(png: Self.png)
        let engine = CappingEngine(size: PixelSize(width: 2880, height: 1800))
        let original = OriginalKeeper(pasteboard: pasteboard)
        let outcome = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, original: original, metadata: MetadataPolicy(), encoders: EncoderSwitches(), maximumSize: .pixels2560
        ).run(quality: .balanced)
        let downscaler = try #require(ResultDownscaler(
            for: outcome, userFileRuns: [], fileSource: nil, clipboard: original,
            backups: BackupStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)),
            engine: engine, settings: settings
        ))

        let result = await downscaler.convert(to: .webp)

        #expect(result == .converted(before: Self.png.count, after: CappingEngine.converted.count, from: .png, to: .webp, dimensions: nil))
        #expect(await engine.requests.last == .convert(CappingEngine.capped, to: .webp))
    }

    /// A drop of `Photo.jpg`, or of `original`, in place or into the output folder (#109), saved
    /// in `outputFormat` (#159), and the capsule's downscaler for it, as the app makes them.
    private struct Drop {
        let file: URL
        /// Where the run wrote its result: the file itself, or the new file in the output folder.
        let written: URL
        let backups: BackupStore
        let history: HistoryStore
        let result: DroppedFileShrinker.Result
        let downscaler: ResultDownscaler
    }

    private func drop(
        in folder: URL, engine: CappingEngine, intoOutputFolder: Bool = false,
        original: (name: String, data: Data) = ("Photo.jpg", Self.jpeg), outputFormat: OutputFormat = .sameAsOriginal
    ) async throws -> Drop {
        let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
        let history = HistoryStore(
            directory: folder.appending(path: "Store/History"),
            limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
            copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
        )
        let file = folder.appending(path: original.name)
        try original.data.write(to: file)
        var destination = ShrunkFileDestination.inPlace
        var written = file
        if intoOutputFolder {
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            destination = .folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))
            written = output.appending(path: original.name)
        }
        let result = await DroppedFileShrinker(engine: engine, backups: backups, history: history).enqueue([file], options: .init(
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true, destination: destination, outputFormat: outputFormat
        )).value
        let downscaler = try #require(ResultDownscaler(
            for: result.outcome, userFileRuns: result.userFileRuns, fileSource: result.downscaleSource,
            clipboard: OriginalKeeper(pasteboard: FakePasteboard(png: nil)), backups: backups, engine: engine,
            settings: settings, history: history
        ))
        return Drop(file: file, written: written, backups: backups, history: history, result: result, downscaler: downscaler)
    }

    /// In place, the JPEG gives way to `Photo.png`, as a file saved in another format (#159);
    /// Restore puts `Photo.jpg` back and removes `Photo.png`.
    @Test func aDroppedJPEGConvertedToPNGInPlaceIsSavedUnderTheNewExtensionAndRestorePutsTheJPEGBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = CappingEngine(size: Self.size)
            let drop = try await drop(in: folder, engine: engine)
            let png = folder.appending(path: "Photo.png")

            let result = await drop.downscaler.convert(to: .png)

            #expect(result == .converted(before: Self.jpeg.count, after: CappingEngine.converted.count, from: .jpeg, to: .png, dimensions: nil))
            #expect(try Data(contentsOf: png) == CappingEngine.converted)
            #expect(!FileManager.default.fileExists(atPath: drop.file.path))
            #expect(await engine.requests.last == .convert(Self.jpeg, to: .png))
            // History's entry shows the result in its new format.
            let entry = try #require(await drop.history.pruneAndList().first)
            #expect(entry.optimizedType == .png)
            #expect(entry.optimizedSize == CappingEngine.converted.count)
            // The minus button writes the new file, in its format.
            let pressed = try #require(await drop.downscaler.press())
            #expect(pressed.formats == FormatChange(from: .jpeg, to: .png))
            #expect(try Data(contentsOf: png) == CappingEngine.converted)
            #expect(!FileManager.default.fileExists(atPath: drop.file.path))

            let restore = drop.backups.restore(try #require(drop.result.userFileRuns.first).backup, keepFileAttributes: false)

            #expect(restore == .restored)
            #expect(try Data(contentsOf: drop.file) == Self.jpeg)
            #expect(!FileManager.default.fileExists(atPath: png.path))
        }
    }

    /// In the output folder (#109), the new file gets the new extension and the run's new file
    /// goes; the original was never changed, and Restore deletes the new file.
    @Test func aResultInTheOutputFolderGetsTheNewExtensionAndThePreviousNewFileIsRemoved() async throws {
        try await withTemporaryFolder { folder in
            let drop = try await drop(in: folder, engine: CappingEngine(size: Self.size), intoOutputFolder: true)
            let webp = drop.written.deletingLastPathComponent().appending(path: "Photo.webp")
            #expect(FileManager.default.fileExists(atPath: drop.written.path))

            let result = await drop.downscaler.convert(to: .webp)

            #expect(result == .converted(before: Self.jpeg.count, after: CappingEngine.converted.count, from: .jpeg, to: .webp, dimensions: nil))
            #expect(try Data(contentsOf: webp) == CappingEngine.converted)
            #expect(!FileManager.default.fileExists(atPath: drop.written.path))
            #expect(try Data(contentsOf: drop.file) == Self.jpeg)

            let restore = drop.backups.restore(try #require(drop.result.userFileRuns.first).backup, keepFileAttributes: false)

            #expect(restore == .restored)
            #expect(!FileManager.default.fileExists(atPath: webp.path))
            #expect(try Data(contentsOf: drop.file) == Self.jpeg)
        }
    }

    /// A second conversion replaces the first: in place, the file in the first new format goes,
    /// and back in the original's format the file is under the original's name again, where
    /// Restore puts the original back.
    @Test func aSecondConversionReplacesTheFirstAndTheOriginalsFormatTakesTheOriginalsName() async throws {
        try await withTemporaryFolder { folder in
            let drop = try await drop(in: folder, engine: CappingEngine(size: Self.size))
            let png = folder.appending(path: "Photo.png")
            let webp = folder.appending(path: "Photo.webp")

            _ = await drop.downscaler.convert(to: .png)
            _ = await drop.downscaler.convert(to: .webp)

            #expect(!FileManager.default.fileExists(atPath: png.path))
            #expect(try Data(contentsOf: webp) == CappingEngine.converted)

            let back = await drop.downscaler.convert(to: .jpeg)

            #expect(back == .converted(before: Self.jpeg.count, after: CappingEngine.converted.count, from: .jpeg, to: .jpeg, dimensions: nil))
            #expect(!FileManager.default.fileExists(atPath: webp.path))
            #expect(try Data(contentsOf: drop.file) == CappingEngine.converted)

            let restore = drop.backups.restore(try #require(drop.result.userFileRuns.first).backup, keepFileAttributes: false)

            #expect(restore == .restored)
            #expect(try Data(contentsOf: drop.file) == Self.jpeg)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("Photo") } == ["Photo.jpg"])
        }
    }

    /// A file the preset's output format saved in another format (#159) converts too: from the
    /// run's original, with the menu leaving out the result's format, first the one the run
    /// saved it in, then the one Convert chose. The new file takes the place of the run's, and
    /// Restore puts the original back.
    @Test func aFileSavedInAnotherFormatConvertsFromTheOriginal() async throws {
        try await withTemporaryFolder { folder in
            let engine = CappingEngine(size: Self.size)
            let drop = try await drop(in: folder, engine: engine, original: ("Photo.png", Self.png), outputFormat: .webp)
            let webp = folder.appending(path: "Photo.webp")
            let jpeg = folder.appending(path: "Photo.jpg")
            #expect(try Data(contentsOf: webp) == CappingEngine.converted)
            #expect(ResultCapsule.convertFormats(from: drop.downscaler.runResultFormat) == [.avif, .jpeg, .png])

            let result = await drop.downscaler.convert(to: .jpeg)

            #expect(result == .converted(before: Self.png.count, after: CappingEngine.converted.count, from: .png, to: .jpeg, dimensions: nil))
            #expect(await engine.requests.last == .convert(Self.png, to: .jpeg))
            #expect(try Data(contentsOf: jpeg) == CappingEngine.converted)
            #expect(!FileManager.default.fileExists(atPath: webp.path))
            #expect(ResultCapsule.convertFormats(from: try #require(result.convertedFormat)) == [.webp, .avif, .png])

            let restore = drop.backups.restore(try #require(drop.result.userFileRuns.first).backup, keepFileAttributes: false)

            #expect(restore == .restored)
            #expect(try Data(contentsOf: drop.file) == Self.png)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("Photo") } == ["Photo.png"])
        }
    }

    /// On a file saved in another format (#159), the minus button writes the new file in its
    /// format, as after Convert, and Restore still puts the original back. Fit under shows and
    /// fits in that format: a WebP from the original's pixels (#246), a JPEG converted first.
    @Test func theMinusButtonAndFitUnderOnAFileSavedInAnotherFormatKeepItsFormat() async throws {
        try await withTemporaryFolder { folder in
            let engine = CappingEngine(size: Self.size)
            let drop = try await drop(in: folder, engine: engine, original: ("Photo.png", Self.png), outputFormat: .webp)
            let webp = folder.appending(path: "Photo.webp")
            #expect(drop.downscaler.offersFitUnder)

            let pressed = try #require(await drop.downscaler.press())

            #expect(pressed.formats == FormatChange(from: .png, to: .webp))
            #expect(await engine.requests.suffix(2) == [
                .downscale(Self.png, crop: nil, percent: 75, longestSide: nil, quality: .lossless),
                .convert(CappingEngine.capped, to: .webp),
            ])
            #expect(try Data(contentsOf: webp) == CappingEngine.converted)

            let fitted = await drop.downscaler.fit(under: 25)

            #expect(fitted == .fitted(before: Self.png.count, after: CappingEngine.fitted.count, limit: 25, downscaled: false))
            #expect(await engine.requests.last == .fit(Self.png, as: .webp))
            #expect(try Data(contentsOf: webp) == CappingEngine.fitted)

            let restore = drop.backups.restore(try #require(drop.result.userFileRuns.first).backup, keepFileAttributes: false)

            #expect(restore == .restored)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("Photo") } == ["Photo.png"])
        }
        try await withTemporaryFolder { folder in
            let engine = CappingEngine(size: Self.size)
            let drop = try await drop(in: folder, engine: engine, original: ("Photo.png", Self.png), outputFormat: .jpeg)
            #expect(drop.downscaler.offersFitUnder)

            let fitted = await drop.downscaler.fit(under: 25)

            #expect(fitted == .fitted(before: Self.png.count, after: CappingEngine.fitted.count, limit: 25, downscaled: false))
            #expect(await engine.requests.suffix(2) == [.convert(Self.png, to: .jpeg), .fit(CappingEngine.converted, as: .jpeg)])
            #expect(try Data(contentsOf: folder.appending(path: "Photo.jpg")) == CappingEngine.fitted)
        }
    }

    /// A result in its original's format offers Fit under, as before Convert (#121).
    @Test func aResultInItsOwnFormatOffersFitUnder() async throws {
        let run = try await clipboardRun(CappingEngine(size: Self.size))

        #expect(run.downscaler.offersFitUnder)
        #expect(run.downscaler.runResultFormat == .png)
    }

    /// A JPEG pressed after Convert is never encoded as a JPEG again on its way: it is turned
    /// into a PNG, without loss, downscaled as that PNG, then converted at the preset.
    @Test func aJPEGDownscaledAfterAConversionGoesThroughALosslessPNG() async throws {
        try await withTemporaryFolder { folder in
            let engine = CappingEngine(size: Self.size)
            let drop = try await drop(in: folder, engine: engine)
            _ = await drop.downscaler.convert(to: .webp)

            let pressed = try #require(await drop.downscaler.press())

            #expect(pressed.formats == FormatChange(from: .jpeg, to: .webp))
            #expect(await engine.requests.suffix(3) == [
                .convert(Self.jpeg, to: .png),
                .downscale(CappingEngine.converted, crop: nil, percent: 75, longestSide: nil, quality: .lossless),
                .convert(CappingEngine.capped, to: .webp),
            ])
        }
    }
}
