import Foundation
@testable import ScrunchCore
import ScrunchServiceProtocol
import Synchronization
import Testing

/// Settings > Formats > "When you shrink files" (#159): a shrunk file saved in another format
/// gets that format's extension, beside its original (which goes to the backup) or in the output
/// folder, and only when it is smaller.
@Suite struct OutputFormatTests {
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

        func shrinker(engine: any Engine = LocalEngine()) -> DroppedFileShrinker {
            DroppedFileShrinker(engine: engine, backups: backups, history: history)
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
        _ urls: [URL], on shrinker: DroppedFileShrinker, as format: OutputFormat,
        to destination: ShrunkFileDestination = .inPlace, quality: QualityPreset = .balanced
    ) async -> DroppedFileShrinker.Result {
        let options = DroppedFileShrinker.Options(
            quality: quality, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true, destination: destination, outputFormat: format
        )
        return await shrinker.enqueue(urls, options: options).value
    }

    private static func isWebP(_ data: Data) -> Bool {
        data.count > 12 && data.prefix(4) == Data("RIFF".utf8) && data[8 ..< 12] == Data("WEBP".utf8)
    }

    /// "Same as original", or the file's own format: the file is written over in place, as before.
    @Test(arguments: [OutputFormat.sameAsOriginal, .png])
    func theFilesOwnFormatShrinksItInPlace(_ format: OutputFormat) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)

            let result = await drop([file], on: setup.shrinker(), as: format)

            #expect(setup.names == ["Photo.png"])
            let written = try Data(contentsOf: file)
            #expect(written.count < Fixture.compressible.count)
            #expect(written.starts(with: [0x89, 0x50, 0x4E, 0x47]))
            #expect(result.outcome == .replaced(
                before: Fixture.compressible.count, after: written.count, historyEntry: result.outcome.historyEntry
            ))
        }
    }

    /// In place, the converted file goes beside the original under its name with the new
    /// extension; the original goes to the backup and is removed.
    @Test func aConvertedFileReplacesItsOriginalUnderTheNewExtension() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)

            let result = await drop([file], on: setup.shrinker(), as: .webp)
            await setup.history.finishWrites()

            #expect(setup.names == ["Photo.webp"])
            let written = try Data(contentsOf: folder.appending(path: "Photo.webp"))
            #expect(Self.isWebP(written))
            #expect(written.count < Fixture.compressible.count)
            let entry = try #require(result.outcome.historyEntry, "expected an entry, got \(result.outcome)")
            #expect(result.outcome == .replaced(
                before: Fixture.compressible.count, after: written.count, historyEntry: entry,
                formats: FormatChange(from: .png, to: .webp)
            ))
            let recorded = try #require(await setup.history.entry(entry))
            #expect(recorded.originalType == .png)
            #expect(recorded.optimizedType == .webp)
            #expect(result.userFileRuns.count == 1)
            #expect(ShrunkMark.isMarked(folder.appending(path: "Photo.webp")))
        }
    }

    /// Undo puts the original back under its own name and removes the converted file.
    @Test func undoOfAConvertedFileBringsBackTheOriginalUnderItsName() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let result = await drop([file], on: setup.shrinker(), as: .webp)
            await setup.history.finishWrites()

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredInFile)
            #expect(setup.names == ["Photo.png"])
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(!ShrunkMark.isMarked(file))
        }
    }

    /// History > Restore does the same as Undo.
    @Test func historyRestoreOfAConvertedFileBringsBackTheOriginal() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            _ = await drop([file], on: setup.shrinker(), as: .webp)
            await setup.history.finishWrites()
            let entry = try #require(await setup.history.pruneAndList().first)

            let restore = await setup.history.copyOriginal(of: entry, to: FakePasteboard(png: Fixture.minimal))

            #expect(restore == .restoredInFile)
            #expect(setup.names == ["Photo.png"])
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }

    /// In a watched folder (#108), the original that Restore puts back under its name is not new:
    /// the folder does not shrink and convert it again.
    @Test func aWatchedFolderLeavesTheRestoredOriginal() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let result = await drop([file], on: setup.shrinker(), as: .webp)
            await setup.history.finishWrites()
            let clock = TestClock()
            let watch = FolderWatch<TestClock.Instant>(
                list: { folder in
                    FolderWatcher.list(folder)?.map { .init(name: $0.name, isFile: $0.isFile, size: $0.size, modified: $0.modified) }
                },
                isScrunchsOwn: FolderWatcher.isScrunchsOwn, signature: FolderWatcher.signature
            )
            watch.watch(folder)

            _ = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }
            #expect(setup.names == ["Photo.png"])
            _ = watch.folderChanged(folder, at: clock.now)
            clock.advance(by: .seconds(1))

            #expect(watch.check(at: clock.now).run.isEmpty)
            // The user's own change makes it a new file again.
            try Fixture.compressible.write(to: file)
            #expect(!FolderWatcher.isScrunchsOwn(file))
        }
    }

    /// A converted file the user changed since is theirs: Restore leaves it, and puts the
    /// original on the clipboard as a new file.
    @Test func restoreLeavesAConvertedFileThatChangedSince() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let result = await drop([file], on: setup.shrinker(), as: .webp)
            await setup.history.finishWrites()
            let converted = folder.appending(path: "Photo.webp")
            try DroppedFileShrinker.writeInPlace(Data("edited".utf8), into: converted)

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .fileChanged)
            #expect(setup.names == ["Photo.webp"])
            #expect(try Data(contentsOf: converted) == Data("edited".utf8))
        }
    }

    /// A file already under the new name is never written over: the drop's file is skipped.
    @Test func aFileAlreadyUnderTheNewNameIsNotWrittenOver() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let other = try setup.file("Photo.webp", Data("mine".utf8))

            let result = await drop([file], on: setup.shrinker(), as: .webp)

            #expect(result.outcome == .skipped(.convertedFileNotWritten))
            #expect(try Data(contentsOf: other) == Data("mine".utf8))
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    /// In the output folder (#109), the converted file goes there under the new extension; the
    /// original stays.
    @Test func aConvertedFileGoesInTheOutputFolder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let destination = ShrunkFileDestination.folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))

            let result = await drop([file], on: setup.shrinker(), as: .webp, to: destination)
            await setup.history.finishWrites()

            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(folders(in: output) == ["Photo.webp"])
            #expect(Self.isWebP(try Data(contentsOf: output.appending(path: "Photo.webp"))))

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
        }
    }

    /// JPEG has no transparency: an image with any is left as it is, never flattened.
    @Test func anImageWithTransparencyIsNotConvertedToJPEG() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Logo.png", Fixture.transparentPNG)

            let result = await drop([file], on: setup.shrinker(), as: .jpeg)

            #expect(result.outcome == .skipped(.hasTransparency))
            #expect(ResultCapsule(result.outcome) == .skipped(reason: "has transparency"))
            #expect(setup.names == ["Logo.png"])
            #expect(try Data(contentsOf: file) == Fixture.transparentPNG)
        }
    }

    /// Lossless never writes a lossy file: JPEG and AVIF output leave the file as it is, and the
    /// engine is not asked for them.
    @Test(arguments: [OutputFormat.jpeg, .avif])
    func losslessDoesNotConvertToALossyFormat(_ format: OutputFormat) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let engine = ConvertsTo(Data([1]))

            let result = await drop([file], on: setup.shrinker(engine: engine), as: format, quality: .lossless)

            #expect(result.outcome == .skipped(.lossyFormatAtLossless))
            #expect(ResultCapsule(result.outcome) == .skipped(reason: "lossy format at Lossless"))
            #expect(setup.names == ["Photo.png"])
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(engine.requests.isEmpty)
        }
    }

    /// WebP at Lossless is lossless (the engine encodes it so): the file is converted.
    @Test func losslessConvertsToWebP() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)

            _ = await drop([file], on: setup.shrinker(), as: .webp, quality: .lossless)

            #expect(setup.names == ["Photo.webp"])
        }
    }

    /// A converted result that is not smaller than the original is not written.
    @Test func aLargerConvertedResultIsNotWritten() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let engine = ConvertsTo(Data(repeating: 1, count: Fixture.compressible.count + 1))

            let result = await drop([file], on: setup.shrinker(engine: engine), as: .avif)

            #expect(result.outcome == .unchanged(size: Fixture.compressible.count, reason: .alreadyOptimal))
            #expect(setup.names == ["Photo.png"])
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(engine.requests == [.avif])
        }
    }

    /// The conversion runs to its end, as a file's shrink does (ADR-0002): no budget.
    @Test func theConversionHasNoBudget() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let engine = ConvertsTo(Data([1]))

            _ = await drop([file], on: setup.shrinker(engine: engine), as: .avif)

            #expect(engine.budgets == [nil])
        }
    }

    /// Cancel during a long conversion, as a large image to AVIF (#207), cancels the conversion:
    /// the engine's conversion ends by the cancel, not by finishing, and the file and its
    /// original stay as they were, as for a cancelled shrink.
    @Test func cancelDuringAConversionCancelsItAndLeavesTheFile() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let engine = ConvertsUntilCancelled()
            let shrinker = setup.shrinker(engine: engine)
            let options = DroppedFileShrinker.Options(
                quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true,
                destination: .inPlace, outputFormat: .avif
            )

            let run = shrinker.enqueue([file], options: options)
            await engine.started()
            shrinker.cancel()
            let result = await run.value

            #expect(engine.cancelled)
            #expect(result.outcome == .filesCancelled && result.userFileRuns.isEmpty)
            #expect(setup.names == ["Photo.png"])
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    // MARK: Which files the setting applies to

    /// Files sent by a drop, the drop zone or Shrink with Scrunch take the output format of the
    /// preset in Settings.
    @Test func sentFilesTakeThePresetsOutputFormat() async throws {
        try await withSettings { settings in
            settings.quality = .balanced
            settings.setOutputFormat(.webp, for: .balanced)
            settings.setOutputFormat(.avif, for: .smallest)
            try await withTemporaryFolder { folder in
                let setup = Setup(folder)
                let file = try setup.file("Photo.png", Fixture.compressible)

                _ = await setup.shrinker().enqueue([file], settings: settings).value

                #expect(setup.names == ["Photo.webp"])
            }
        }
    }

    /// The files of a watched folder (#108) take it too.
    @Test func watchedFilesTakeThePresetsOutputFormat() async throws {
        try await withSettings { settings in
            settings.setOutputFormat(.webp, for: .balanced)
            try await withTemporaryFolder { folder in
                let setup = Setup(folder)
                let file = try setup.file("Photo.png", Fixture.compressible)

                _ = await setup.shrinker().enqueue([file], settings: settings, alwaysInPlace: true).value

                #expect(setup.names == ["Photo.webp"])
            }
        }
    }

    // MARK: A watched folder's own preset and format (#144)

    /// A folder at Default for both runs at Settings' preset and its output format, as before
    /// #144, in place whatever Save shrunk files says.
    @Test func aWatchedFolderAtDefaultFollowsSettings() async throws {
        try await withSettings { settings in
            settings.quality = .lossless
            settings.setOutputFormat(.png, for: .lossless)
            settings.setOutputFormat(.avif, for: .smallest)
            settings.destination = .folder(bookmark: Data([9]))

            let options = DroppedFileShrinker.Options(settings: settings, watchedFolder: WatchedFolder(bookmark: Data([1])))

            #expect(options.quality == .lossless)
            #expect(options.outputFormat == .png)
            #expect(options.destination == .inPlace)
        }
    }

    /// A folder with a preset and a Default format takes that preset's output format in Settings.
    @Test func aWatchedFoldersPresetTakesThatPresetsOutputFormat() async throws {
        try await withSettings { settings in
            settings.quality = .balanced
            settings.setOutputFormat(.webp, for: .balanced)
            settings.setOutputFormat(.avif, for: .smallest)

            let options = DroppedFileShrinker.Options(
                settings: settings, watchedFolder: WatchedFolder(bookmark: Data([1]), preset: .smallest)
            )

            #expect(options.quality == .smallest)
            #expect(options.outputFormat == .avif)
        }
    }

    /// A folder with both set runs at those, whatever Settings says.
    @Test func aWatchedFolderWithBothSetUsesThem() async throws {
        try await withSettings { settings in
            settings.quality = .balanced
            settings.setOutputFormat(.webp, for: .balanced)
            settings.setOutputFormat(.avif, for: .lossless)

            let options = DroppedFileShrinker.Options(
                settings: settings, watchedFolder: WatchedFolder(bookmark: Data([1]), preset: .lossless, format: .sameAsOriginal)
            )

            #expect(options.quality == .lossless)
            #expect(options.outputFormat == .sameAsOriginal)
        }
    }

    /// A new PNG in a folder set to Smallest and WebP becomes a WebP at Smallest beside its
    /// backed-up original; one in a folder at Default shrinks at Settings' preset and format.
    @Test func eachWatchedFolderShrinksAtItsOwnPresetAndFormat() async throws {
        try await withSettings { settings in
            settings.quality = .balanced
            try await withTemporaryFolder { folder in
                let setup = Setup(folder)
                let shrinker = setup.shrinker()
                let custom = try setup.file("Custom.png", Fixture.compressible)
                let plain = try setup.file("Plain.png", Fixture.compressible)

                let converted = await shrinker.enqueue(
                    [custom], settings: settings, watchedFolder: WatchedFolder(bookmark: Data([1]), preset: .smallest, format: .webp)
                ).value
                let shrunk = await shrinker.enqueue([plain], settings: settings, watchedFolder: WatchedFolder(bookmark: Data([2]))).value
                await setup.history.finishWrites()

                #expect(setup.names == ["Custom.webp", "Plain.png"])
                #expect(Self.isWebP(try Data(contentsOf: folder.appending(path: "Custom.webp"))))
                let webpEntry = try #require(converted.outcome.historyEntry)
                let webp = try #require(await setup.history.entry(webpEntry))
                #expect(webp.preset == .smallest)
                #expect(webp.originalType == .png)
                #expect(webp.optimizedType == .webp)
                let pngEntry = try #require(shrunk.outcome.historyEntry)
                let png = try #require(await setup.history.entry(pngEntry))
                #expect(png.preset == .balanced)
                #expect(png.optimizedType == .png)
                // The original went to the backup: Undo brings it back.
                let undo = await setup.history.undo(converted.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }
                #expect(undo == .restoredInFile)
                #expect(try Data(contentsOf: custom) == Fixture.compressible)
            }
        }
    }

    /// The clipboard is unchanged by the setting: with Balanced set to WebP, a copied image and a
    /// copied file both stay PNG.
    @Test func theClipboardKeepsItsFormat() async throws {
        try await withSettings { settings in
            settings.quality = .balanced
            settings.setOutputFormat(.webp, for: .balanced)
            try await withTemporaryFolder { folder in
                let image = FakePasteboard(png: Fixture.compressible)
                _ = await ClipboardOptimizer(
                    pasteboard: image, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()
                ).runAutomatic(sourceApp: nil, rules: ClipboardRules(), quality: settings.quality)

                let shrunk = try #require(await image.png)
                #expect(shrunk.starts(with: [0x89, 0x50, 0x4E, 0x47]))

                let file = folder.appending(path: "Photo.png")
                try Fixture.compressible.write(to: file)
                let files = FakePasteboard(files: [file])
                _ = await ClipboardOptimizer(
                    pasteboard: files, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(),
                    copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
                ).runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: settings.quality)

                let copy = try #require(await files.writtenFile)
                #expect(copy.lastPathComponent == "Photo.png")
                #expect(await files.imageType == .png)
                #expect(try Data(contentsOf: copy).starts(with: [0x89, 0x50, 0x4E, 0x47]))
                #expect(try Data(contentsOf: file) == Fixture.compressible)
            }
        }
    }

    /// A dropped TIFF (#164) shrinks in place and stays TIFF by default, through the decoder
    /// helper; with WebP chosen, it becomes a WebP beside its original.
    @Test(arguments: [(OutputFormat.sameAsOriginal, "Photo.tiff", ImageType.tiff), (.webp, "Photo.webp", .webp)])
    func aDroppedTIFFShrinksIntoTheChosenFormat(_ format: OutputFormat, _ name: String, _ type: ImageType) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.tiff", Fixture.photoTIFF)
            let helper = InProcessHelper()

            let result = await drop([file], on: setup.shrinker(engine: helper.engine()), as: format)

            #expect(setup.names == [name])
            let written = try Data(contentsOf: folder.appending(path: name))
            #expect(ImageType(signatureOf: written) == type)
            #expect(written.count < Fixture.photoTIFF.count)
            #expect(!Fixture.hasLocation(written))
            #expect(result.outcome == .replaced(
                before: Fixture.photoTIFF.count, after: written.count, historyEntry: result.outcome.historyEntry,
                formats: FormatChange(from: .tiff, to: type)
            ))
        }
    }

    /// A multi-page TIFF stays as it is, whatever the output format: "Skipped: multi-page image".
    @Test(arguments: [OutputFormat.sameAsOriginal, .webp])
    func aDroppedMultiPageTIFFStaysAsItIs(_ format: OutputFormat) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Pages.tiff", Fixture.multipageTIFF)
            let helper = InProcessHelper()

            let result = await drop([file], on: setup.shrinker(engine: helper.engine()), as: format)

            #expect(result.outcome == .unchanged(size: Fixture.multipageTIFF.count, reason: .multiPage))
            #expect(setup.names == ["Pages.tiff"])
            #expect(try Data(contentsOf: file) == Fixture.multipageTIFF)
            #expect(ResultCapsule(result.outcome) == .skipped(reason: "multi-page image"))
        }
    }

    /// A GIF (#131) stays a GIF whatever the output format: another format would lose its frames
    /// or its look, so Scrunch never converts one.
    @Test(arguments: OutputFormat.allCases)
    func aGIFKeepsItsFormat(_ format: OutputFormat) {
        #expect(format.type(for: .gif) == .gif)
    }

    /// A dropped GIF (#131) shrinks in place and stays a GIF, whatever the output format. The
    /// capsule offers no downscale, crop, conversion or Fit under for it: each would flatten it.
    @Test(arguments: [OutputFormat.sameAsOriginal, .webp, .png])
    func aDroppedGIFShrinksInPlaceAndStaysAGIF(_ format: OutputFormat) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Anim.gif", Fixture.animatedGIF)

            let result = await drop([file], on: setup.shrinker(), as: format)

            #expect(setup.names == ["Anim.gif"])
            let written = try Data(contentsOf: file)
            #expect(ImageType(signatureOf: written) == .gif)
            #expect(written.count < Fixture.animatedGIF.count)
            #expect(result.outcome == .replaced(
                before: Fixture.animatedGIF.count, after: written.count, historyEntry: result.outcome.historyEntry
            ))
            #expect(result.downscaleSource == nil)
        }
    }

    private func withSettings(_ body: (Settings) async throws -> Void) async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(Settings(defaults: defaults))
    }
}

/// An engine whose final search finds nothing smaller, and whose conversion gives `converted`;
/// it records each conversion's format and budget.
private final class ConvertsTo: Engine, @unchecked Sendable {
    private let converted: Data
    private let lock = NSLock()
    private var recorded: [(format: ImageType, budget: Duration?)] = []

    init(_ converted: Data) {
        self.converted = converted
    }

    var requests: [ImageType] { lock.withLock { recorded.map(\.format) } }
    var budgets: [Duration?] { lock.withLock { recorded.map(\.budget) } }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(.alreadyOptimal)
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(.alreadyOptimal)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        Issue.record("a file's conversion must say its budget")
        return converted
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        lock.withLock { recorded.append((format, budget)) }
        return converted
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        throw .rejected("not used")
    }
}

/// A conversion that runs until its task is cancelled, as `XPCEngine`'s fails then (#207).
private final class ConvertsUntilCancelled: Engine, Sendable {
    private let state = Mutex((started: false, cancelled: false))

    /// The conversion ended because its task was cancelled.
    var cancelled: Bool { state.withLock { $0.cancelled } }

    /// Returns once the conversion has started.
    func started() async {
        while !state.withLock({ $0.started }) { await Task.yield() }
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(.alreadyOptimal)
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(.alreadyOptimal)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        state.withLock { $0.started = true }
        // Ends uncancelled only after a hang guard, so a test that never cancels fails, not hangs.
        let giveUp = ContinuousClock.now + InProcessHelper.hangGuard
        while !Task.isCancelled, ContinuousClock.now < giveUp { try? await Task.sleep(for: .milliseconds(5)) }
        guard Task.isCancelled else { return Data([1]) }
        state.withLock { $0.cancelled = true }
        throw .cancelled
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        throw .rejected("not used")
    }
}
