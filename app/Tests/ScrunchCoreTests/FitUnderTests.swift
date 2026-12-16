import Foundation
@testable import ScrunchCore
import Testing

/// Fit under (#121) on the capsule: the run's result is shrunk again from its original, under the
/// size picked, with the real engine, and written where the run wrote it, as the minus button
/// (#116) writes it. The capsule's Fit under and minus button come from the same
/// `ResultDownscaler`, made for the run as the app makes it.
@Suite struct FitUnderTests {
    private let settings = ResultDownscaler.Settings(
        metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true
    )

    /// A clipboard run on `Fixture.photoJPEG` and the capsule's downscaler for it, as the app
    /// makes them. `pasteTargets` promises the paste target formats, as the setting does.
    private struct Clipboard {
        let pasteboard: FakePasteboard
        let original: OriginalKeeper
        let downscaler: ResultDownscaler
        /// The run's result, in bytes.
        let shrunkSize: Int
    }

    private func clipboardRun(in folder: URL, pasteTargets: Bool = false) async throws -> Clipboard {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let outcome = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), pasteContext: pasteTargets ? PasteContext { nil } : nil,
            clock: TestClock(), original: original, metadata: MetadataPolicy()
        ).run(quality: .balanced)
        guard case let .replaced(_, after, _, _, _) = outcome else { throw Unexpected(outcome) }
        let downscaler = try #require(ResultDownscaler(
            for: outcome, userFileRuns: [], fileSource: nil, clipboard: original,
            backups: BackupStore(directory: folder.appending(path: "Backups")), engine: LocalEngine(), settings: settings
        ))
        return Clipboard(pasteboard: pasteboard, original: original, downscaler: downscaler, shrunkSize: after)
    }

    private struct Unexpected: Error {
        let outcome: ClipboardOutcome
        init(_ outcome: ClipboardOutcome) { self.outcome = outcome }
    }

    @Test func pickingASizeWritesTheFittedResultAndUndoRestoresTheOriginal() async throws {
        try await withTemporaryFolder { folder in
            let run = try await clipboardRun(in: folder)
            let limit = run.shrunkSize / 2

            let result = await run.downscaler.fit(under: limit)

            let image = try #require(await run.pasteboard.image)
            guard case let .fitted(before, after, fittedLimit, _) = result else {
                Issue.record("not fitted: \(result)")
                return
            }
            #expect(before == Fixture.photoJPEG.count)
            #expect(after == image.count)
            #expect(fittedLimit == limit)
            #expect(image.count <= limit)
            #expect(await run.pasteboard.imageType == .jpeg)
            #expect(ImageType(signatureOf: image) == .jpeg)

            #expect(await run.original.restore())

            #expect(await run.pasteboard.image == Fixture.photoJPEG)
        }
    }

    /// After Convert to WebP or AVIF (#122), Fit under fits in that format (#246): the clipboard
    /// holds a WebP or an AVIF at or under the limit, below the converted result.
    @Test(arguments: [ImageType.webp, .avif])
    func afterConvertToWebPOrAVIFFitUnderFitsInThatFormat(_ format: ImageType) async throws {
        try await withTemporaryFolder { folder in
            let run = try await clipboardRun(in: folder)
            guard case let .converted(_, converted, _, _, _, _) = await run.downscaler.convert(to: format) else {
                Issue.record("not converted")
                return
            }
            let limit = converted * 7 / 10

            let result = await run.downscaler.fit(under: limit)

            let image = try #require(await run.pasteboard.image)
            #expect(result == .fitted(before: Fixture.photoJPEG.count, after: image.count, limit: limit, downscaled: false))
            #expect(image.count <= limit)
            #expect(await run.pasteboard.imageType == format)
            #expect(ImageType(signatureOf: image) == format)
        }
    }

    /// The clipboard updates as for any result: the fitted image is promised in the formats a
    /// paste target prefers, each made from it. The minus button still works after a fit, and
    /// Undo after both puts the original back.
    @Test func theFittedClipboardImageIsPromisedInThePasteTargetFormatsAndTheMinusButtonStillWorks() async throws {
        try await withTemporaryFolder { folder in
            let run = try await clipboardRun(in: folder, pasteTargets: true)

            guard case let .fitted(_, after, _, _) = await run.downscaler.fit(under: run.shrunkSize / 2) else {
                Issue.record("not fitted")
                return
            }

            let promise = try #require(await run.pasteboard.promise)
            #expect(promise.promisedTypes == [.jpeg, .png])
            await promise.prepared()
            #expect(promise.data(for: .jpeg)?.count == after)
            let png = try #require(promise.data(for: .png))
            let fitted = try #require(await run.pasteboard.image)
            #expect(try await LocalEngine().decode(png).width == LocalEngine().decode(fitted).width)

            let pressed = try #require(await run.downscaler.press())

            let image = try #require(await run.pasteboard.image)
            #expect(image.count == pressed.size)
            // The fixture is 256 × 192; the first press is 75% of the original.
            #expect(try await LocalEngine().decode(image).width == 192)
            #expect(await run.original.restore())
            #expect(await run.pasteboard.image == Fixture.photoJPEG)
        }
    }

    @Test func aResultAlreadyUnderTheLimitChangesNothing() async throws {
        try await withTemporaryFolder { folder in
            let run = try await clipboardRun(in: folder)
            let writes = await run.pasteboard.writeCount

            let result = await run.downscaler.fit(under: run.shrunkSize)

            #expect(result == .alreadyUnder(limit: run.shrunkSize))
            #expect(await run.pasteboard.writeCount == writes)
            // Undo still puts the original back.
            #expect(await run.original.restore())
            #expect(await run.pasteboard.image == Fixture.photoJPEG)
        }
    }

    @Test func aLimitNothingReachesLeavesTheResultAsItWas() async throws {
        try await withTemporaryFolder { folder in
            let run = try await clipboardRun(in: folder)
            let before = await run.pasteboard.image
            let writes = await run.pasteboard.writeCount

            let result = await run.downscaler.fit(under: 100)

            #expect(result == .doesNotFit(limit: 100))
            #expect(await run.pasteboard.writeCount == writes)
            #expect(await run.pasteboard.image == before)
        }
    }

    /// An engine that fails leaves the result as it was, and the capsule says it could not fit.
    @Test func anEngineFailureSaysItCouldNotFit() async throws {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let source = DownscaleSource(original: Fixture.photoJPEG, type: .jpeg, preset: .balanced)
        let downscaler = ResultDownscaler(
            source: source, target: .clipboard(OriginalKeeper(pasteboard: pasteboard)), engine: Unchanged(reason: .alreadyOptimal),
            settings: settings
        )

        let result = await downscaler.fit(under: 1_000)

        #expect(result == .doesNotFit(limit: 1_000))
        #expect(await pasteboard.image == Fixture.photoJPEG)
    }

    /// A larger size after a smaller one starts again from the run's result, not from the last
    /// fit: the image gets its quality back, and the capsule does not say it is already under.
    @Test func aLargerSizeAfterASmallerOneGivesTheQualityBack() async throws {
        try await withTemporaryFolder { folder in
            let run = try await clipboardRun(in: folder)
            guard case let .fitted(_, small, _, _) = await run.downscaler.fit(under: run.shrunkSize / 2) else {
                Issue.record("not fitted")
                return
            }

            let result = await run.downscaler.fit(under: run.shrunkSize)

            guard case let .fitted(_, after, _, downscaled) = result else {
                Issue.record("not fitted again: \(result)")
                return
            }
            let image = try #require(await run.pasteboard.image)
            #expect(after == image.count)
            #expect(image.count > small)
            #expect(image.count <= run.shrunkSize)
            #expect(!downscaled)
        }
    }

    /// A size the original itself is under, after a smaller one, also starts again from the
    /// run's result: the run's preset shrinks the original again, and the original does not come
    /// back.
    @Test func aSizeTheOriginalIsUnderAfterASmallerOneGivesTheRunsResultBack() async throws {
        try await withTemporaryFolder { folder in
            let run = try await clipboardRun(in: folder)
            guard case .fitted = await run.downscaler.fit(under: run.shrunkSize / 2) else {
                Issue.record("not fitted")
                return
            }

            let result = await run.downscaler.fit(under: Fixture.photoJPEG.count)

            #expect(result == .fitted(before: Fixture.photoJPEG.count, after: run.shrunkSize, limit: Fixture.photoJPEG.count, downscaled: false))
            #expect(await run.pasteboard.image?.count == run.shrunkSize)
        }
    }

    /// A dropped file is fitted in its file, in place or in the output folder (#109), as the
    /// minus button writes it; History shows the fitted result, and Undo puts the original back.
    @Test(arguments: [false, true])
    func aDroppedFileIsFittedInItsFileAndUndoPutsTheOriginalBack(intoOutputFolder: Bool) async throws {
        try await withTemporaryFolder { folder in
            let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            let history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
            let file = folder.appending(path: "Photo.jpg")
            try Fixture.photoJPEG.write(to: file)
            var destination = ShrunkFileDestination.inPlace
            var written = file
            if intoOutputFolder {
                let output = folder.appending(path: "Out", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                destination = .folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))
                written = output.appending(path: "Photo.jpg")
            }
            let shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups, history: history)
            let result = await shrinker.enqueue([file], options: DroppedFileShrinker.Options(
                quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), destination: destination
            )).value
            guard case let .replaced(_, shrunkSize, entry?, _, _) = result.outcome else {
                Issue.record("not shrunk: \(result.outcome)")
                return
            }
            let downscaler = try #require(ResultDownscaler(
                for: result.outcome, userFileRuns: result.userFileRuns, fileSource: result.downscaleSource,
                clipboard: OriginalKeeper(pasteboard: FakePasteboard(png: nil)), backups: backups, engine: LocalEngine(),
                settings: settings, history: history
            ))

            let fit = await downscaler.fit(under: shrunkSize / 2)

            let data = try Data(contentsOf: written)
            guard case let .fitted(_, after, _, _) = fit else {
                Issue.record("not fitted: \(fit)")
                return
            }
            #expect(data.count == after)
            #expect(data.count <= shrunkSize / 2)
            // One History entry, showing the result the file holds now.
            let recorded = try #require(await history.entry(entry))
            #expect(recorded.optimizedSize == data.count)
            #expect(await history.optimizedData(of: recorded) == data)
            #expect(await history.pruneAndList().count == 1)

            let undo = await history.undo(result.userFileRuns, keepFileAttributes: true, to: FakePasteboard(png: nil)) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == Fixture.photoJPEG)
            #expect(FileManager.default.fileExists(atPath: written.path) == !intoOutputFolder)
        }
    }

    /// Fit under shows where the minus button shows: for one result in its own format. Not for
    /// an HDR image, which keeps its quality and size to stay HDR, nor a file saved in another
    /// format, nor several files.
    @Test func otherResultsOfferNoFitUnder() async throws {
        try await withTemporaryFolder { folder in
            let run = try await clipboardRun(in: folder)
            let outcomes: [ClipboardOutcome] = [
                .replaced(before: Fixture.photoJPEG.count, after: run.shrunkSize, hdr: .kept),
                .replaced(before: Fixture.photoJPEG.count, after: run.shrunkSize, formats: FormatChange(from: .jpeg, to: .webp)),
                .unchanged(size: Fixture.photoJPEG.count, reason: .alreadyOptimal),
                .filesReplaced(shrunk: 2, files: 3, before: 4_000_000, after: 1_000_000),
            ]

            for outcome in outcomes {
                let downscaler = ResultDownscaler(
                    for: outcome, userFileRuns: [], fileSource: nil, clipboard: run.original,
                    backups: BackupStore(directory: folder.appending(path: "Backups")), engine: LocalEngine(), settings: settings
                )

                #expect(downscaler == nil, "\(outcome)")
            }
        }
    }
}
