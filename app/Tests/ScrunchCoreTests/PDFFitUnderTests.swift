import Foundation
@testable import ScrunchCore
import ScrunchDecoderProtocol
import ScrunchDecoderService
import Testing

/// Fit under for a PDF result (#136): the capsule offers it for a drop's one PDF the run
/// shrank, and the helper's ladder fits the original under the size, written where the result
/// went; Undo puts the original back. These run the helper's own PDF path in the test process
/// (`LocalEngine`): the engine's ladder and Ghostscript, on a small scan.
@Suite struct PDFFitUnderTests {
    private struct Setup {
        let folder: URL
        let backups: BackupStore
        let history: HistoryStore
        let shrinker: DroppedFileShrinker

        init(_ folder: URL) {
            self.folder = folder
            backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
            shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups, history: history)
        }

        func file(_ name: String, _ data: Data) throws -> URL {
            let file = folder.appending(path: name)
            try data.write(to: file)
            return file
        }

        func fitter(_ source: PDFSource) -> PDFFitter {
            PDFFitter(source: source, backups: backups, engine: LocalEngine(), keepFileAttributes: true, history: history)
        }
    }

    private func options(_ destination: ShrunkFileDestination = .inPlace) -> DroppedFileShrinker.Options {
        DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true,
            destination: destination
        )
    }

    /// A dropped PDF the run shrank is fitted under a size smaller than its result, in place: the
    /// capsule says so, History's entry shows the new size, and Undo puts the original back.
    @Test func aShrunkPDFFitsUnderASizeInPlaceAndUndoPutsTheOriginalBack() async throws {
        let original = Fixture.pdf("scanned")
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", original)
            let run = await setup.shrinker.enqueue([file], options: options()).value
            let shrunk = try Data(contentsOf: file)
            let source = try #require(run.pdfSource)
            #expect(ResultCapsule.offersPDFFitUnder(source, showing: ResultCapsule(run.outcome)))
            let limit = shrunk.count - 1

            let result = await setup.fitter(source).fit(under: limit)

            let fitted = try Data(contentsOf: file)
            guard case let .fitted(before, after, fitLimit, _) = result else {
                Issue.record("not fitted: \(result)")
                return
            }
            #expect(before == original.count)
            #expect(after == fitted.count)
            #expect(fitLimit == limit)
            #expect(fitted.count <= limit)
            #expect(ImageType(signatureOf: fitted) == .pdf)
            await setup.history.finishWrites()
            let entry = try #require(await setup.history.pruneAndList().first)
            #expect(entry.optimizedSize == fitted.count)

            let undo = await setup.history.undo(run.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == original)
        }
    }

    /// With an output folder (#109), the fitted PDF takes the new file's place there, and the
    /// original stays as it is.
    @Test func aPDFInTheOutputFolderIsFittedThere() async throws {
        let original = Fixture.pdf("scanned")
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", original)
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let destination = ShrunkFileDestination.folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))
            let run = await setup.shrinker.enqueue([file], options: options(destination)).value
            let written = output.appending(path: "Scan.pdf")
            let limit = try Data(contentsOf: written).count - 1

            let result = await setup.fitter(try #require(run.pdfSource)).fit(under: limit)

            guard case .fitted = result else {
                Issue.record("not fitted: \(result)")
                return
            }
            #expect(try Data(contentsOf: written).count <= limit)
            #expect(try Data(contentsOf: file) == original)
        }
    }

    /// A PDF that cannot fit under the size shows the could-not-fit message, and the last
    /// result stays as it was.
    @Test func aPDFThatCannotFitLeavesTheLastResult() async throws {
        let original = Fixture.pdf("scanned")
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", original)
            let run = await setup.shrinker.enqueue([file], options: options()).value
            let shrunk = try Data(contentsOf: file)

            let result = await setup.fitter(try #require(run.pdfSource)).fit(under: 1_000)

            #expect(result == .doesNotFit(limit: 1_000))
            #expect(ResultCapsule(result) == .doesNotFit(limit: "1 KB"))
            #expect(ResultCapsule.doesNotFitText(limit: "1 KB") == "Could not fit under 1 KB")
            #expect(try Data(contentsOf: file) == shrunk)
        }
    }

    /// A run's result already under the size is left as it is.
    @Test func aResultAlreadyUnderTheSizeIsLeftAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", Fixture.pdf("scanned"))
            let run = await setup.shrinker.enqueue([file], options: options()).value
            let shrunk = try Data(contentsOf: file)

            let result = await setup.fitter(try #require(run.pdfSource)).fit(under: 25_000_000)

            #expect(result == .alreadyUnder(limit: 25_000_000))
            #expect(try Data(contentsOf: file) == shrunk)
        }
    }

    /// Fit under is offered for a drop's one PDF the run shrank: not for a signed PDF left as it
    /// is (#135), nor for a drop of two files; a signed PDF shrunk anyway gets it, and fits as
    /// signed. Not for a capsule other than Shrunk.
    @Test func fitUnderIsOfferedOnlyForADropsOneShrunkPDF() async throws {
        let signed = try SignedPDFTests.updated(Fixture.pdf("scanned"), adding: Self.signature)
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let signedFile = try setup.file("Contract.pdf", signed)
            let skipped = await setup.shrinker.enqueue([signedFile], options: options()).value
            #expect(skipped.pdfSource == nil)
            #expect(!ResultCapsule.offersPDFFitUnder(skipped.pdfSource, showing: ResultCapsule(skipped.outcome)))

            let anyway = await setup.shrinker.shrinkAnyway(try #require(skipped.signedPDF)).value
            let source = try #require(anyway.pdfSource)
            #expect(source.shrinkSigned)
            let shrunk = try Data(contentsOf: signedFile)
            let fit = await setup.fitter(source).fit(under: shrunk.count - 1)
            guard case .fitted = fit else {
                Issue.record("not fitted: \(fit)")
                return
            }

            let first = try setup.file("One.pdf", Fixture.pdf("scanned"))
            let second = try setup.file("Two.pdf", Fixture.pdf("scanned"))
            let two = await setup.shrinker.enqueue([first, second], options: options()).value
            #expect(two.pdfSource == nil)
            #expect(!ResultCapsule.offersPDFFitUnder(source, showing: .skipped(reason: "signed")))
            #expect(!ResultCapsule.offersPDFFitUnder(nil, showing: .shrunk(before: "2 MB", after: "1 MB", change: "−50%")))
        }
    }

    /// A PDF the run left as it is, already optimal, gets Fit under too, on its Already optimal
    /// capsule; one left for its attachments under Remove location does not, as no step would
    /// change it.
    @Test func fitUnderIsOfferedForAnUnchangedPDFButNotForOneLeftForItsAttachments() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let pdf = Data("%PDF-1.7\n".utf8) + Data(repeating: 7, count: 5_000)
            let file = try setup.file("Scan.pdf", pdf)
            let shrinker = { (answer: PDFEngine.Answer) in
                DroppedFileShrinker(engine: PDFEngine(writes: pdf, answer: answer), backups: setup.backups)
            }

            let unchanged = await shrinker(.unchanged).enqueue([file], options: options()).value
            let attached = await shrinker(.attachment).enqueue([file], options: options()).value

            #expect(unchanged.outcome == .unchanged(size: pdf.count, reason: .alreadyOptimal))
            #expect(ResultCapsule.offersPDFFitUnder(unchanged.pdfSource, showing: ResultCapsule(unchanged.outcome)))
            #expect(unchanged.pdfSource?.resultSize == pdf.count)
            #expect(attached.pdfSource == nil)
            #expect(!ResultCapsule.offersPDFFitUnder(attached.pdfSource, showing: ResultCapsule(attached.outcome)))
        }
    }

    /// The spec's case: a scan whose images are already at Balanced's resolution, which the run
    /// leaves as it is, is fitted from the file itself, in place after a backup of its own;
    /// History records it, a second fit starts from the original again, and Undo of the fit's
    /// run puts the file back as it was.
    @Test func anUnchangedPDFFitsUnderASizeInPlaceAndUndoPutsItBack() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            // Balanced's own result, shrunk again until Balanced leaves it as it is: its images
            // are at 150 dpi, and its JPEGs are copied as they are.
            var (original, file) = (Fixture.pdf("scanned"), folder)
            var last: DroppedFileShrinker.Result?
            for pass in 1...4 {
                file = try setup.file("Scan \(pass).pdf", original)
                last = await setup.shrinker.enqueue([file], options: options()).value
                guard case .replaced? = last?.outcome else { break }
                original = try Data(contentsOf: file)
            }
            let run = try #require(last)
            #expect(run.outcome == .unchanged(size: original.count, reason: .alreadyOptimal))
            #expect(run.userFileRuns.isEmpty)
            let fitter = setup.fitter(try #require(run.pdfSource))
            #expect(await fitter.userFileRun == nil)

            let result = await fitter.fit(under: original.count - 1)

            guard case let .fitted(before, after, _, _) = result else {
                Issue.record("not fitted: \(result)")
                return
            }
            let fitted = try Data(contentsOf: file)
            #expect(before == original.count)
            #expect(after == fitted.count)
            #expect(fitted.count < original.count)
            #expect(ImageType(signatureOf: fitted) == .pdf)
            let fitRun = try #require(await fitter.userFileRun)
            await setup.history.finishWrites()
            #expect(await setup.history.pruneAndList().contains { $0.optimizedSize == fitted.count })

            let again = await fitter.fit(under: fitted.count - 1)

            guard case let .fitted(againBefore, againAfter, _, _) = again else {
                Issue.record("not fitted again: \(again)")
                return
            }
            #expect(againBefore == original.count)
            #expect(againAfter == (try Data(contentsOf: file)).count)
            #expect(await fitter.userFileRun == fitRun)

            let undo = await setup.history.undo([fitRun], to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == original)
        }
    }

    private static let signature = "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached "
        + "/ByteRange [0 840 1866 310] /Contents <30820a1b> /M (D:20261216120000Z) >>"

    /// A Fit under whose cancel reached the helper first ends at once as cancelled, and writes
    /// nothing.
    @Test func aPDFFitCancelledInTheHelperWritesNothing() async throws {
        try await withTemporaryFolder { folder in
            let input = folder.appending(path: "in.pdf")
            let outputURL = folder.appending(path: "out.pdf")
            try Fixture.pdf("scanned").write(to: input)
            try Data().write(to: outputURL)
            let (reading, output) = (try FileHandle(forReadingFrom: input), try FileHandle(forUpdating: outputURL))
            defer {
                try? reading.close()
                try? output.close()
            }
            let request = PDFRequest(input: reading, output: output, quality: .balanced, metadata: MetadataPolicy())
            let service = DecoderService()
            await withCheckedContinuation { continuation in
                service.cancelOptimize(id: request.id) { continuation.resume() }
            }

            let reply: (PDFFitReply?, String?) = await withCheckedContinuation { continuation in
                service.fitPDF(request, maxBytes: 1_000) { continuation.resume(returning: ($0, $1)) }
            }

            #expect(reply.0 == nil)
            #expect(reply.1 == DecoderHelper.cancelled)
            #expect(try Data(contentsOf: outputURL).isEmpty)
        }
    }
}
