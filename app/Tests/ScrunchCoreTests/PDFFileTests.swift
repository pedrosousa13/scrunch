import Foundation
@testable import ScrunchCore
import ScrunchDecoderProtocol
import Synchronization
import Testing

/// PDF files sent to Scrunch (#134), by a drop or Shrink with Scrunch, take the path an image
/// file takes: the helper shrinks the PDF through file handles, and a smaller result is written
/// in place after a backup, or as a new file in the output folder; Undo puts the original back.
@Suite struct PDFFileTests {
    /// A PDF's header, then filler: the app reads only the signature.
    private static let pdf = Data("%PDF-1.7\n".utf8) + Data(repeating: 7, count: 5_000)
    private static let shrunk = Data("%PDF-1.7\n".utf8) + Data(repeating: 3, count: 2_000)

    private struct Setup {
        let folder: URL
        let backups: BackupStore
        let history: HistoryStore

        init(_ folder: URL) {
            self.folder = folder
            backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
        }

        func shrinker(_ engine: any Engine) -> DroppedFileShrinker {
            DroppedFileShrinker(engine: engine, backups: backups, history: history)
        }

        func file(_ name: String, _ data: Data) throws -> URL {
            let file = folder.appending(path: name)
            try data.write(to: file)
            return file
        }
    }

    private func options(_ destination: ShrunkFileDestination = .inPlace) -> DroppedFileShrinker.Options {
        DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true,
            destination: destination
        )
    }

    @Test func aDroppedPDFIsWrittenInPlaceAfterABackupAndUndoPutsItBack() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", Self.pdf)
            let before = try #require(inode(of: file))
            let engine = PDFEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([file], options: options()).value

            #expect(try Data(contentsOf: file) == Self.shrunk)
            #expect(inode(of: file) == before)
            #expect(result.outcome == .replaced(before: Self.pdf.count, after: Self.shrunk.count))
            #expect(result.userFileRuns.map(\.originalType) == [.pdf])
            // The helper read the PDF through its handle and got the drop's settings.
            let request = try #require(engine.requests.first)
            #expect(request.input == Self.pdf)
            #expect(request.quality == .balanced)
            #expect(request.metadata == MetadataPolicy())
            await setup.history.finishWrites()
            let entry = try #require(await setup.history.pruneAndList().first)
            #expect(entry.originalType == .pdf)
            #expect(entry.optimizedSize == Self.shrunk.count)
            #expect(entry.backup != nil)

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == Self.pdf)
            #expect(inode(of: file) == before)
        }
    }

    /// With an output folder (#109), the shrunk PDF is a new file there and the original stays.
    @Test func aDroppedPDFGoesToTheOutputFolder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", Self.pdf)
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let destination = ShrunkFileDestination.folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))
            let engine = PDFEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([file], options: options(destination)).value

            #expect(try Data(contentsOf: file) == Self.pdf)
            #expect(try Data(contentsOf: output.appending(path: "Scan.pdf")) == Self.shrunk)
            #expect(result.userFileRuns.count == 1)
            await setup.history.finishWrites()
            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(files: [])) { false }
            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
        }
    }

    /// Shrink with Scrunch (the Finder Service) sends files with Settings, as a drop does.
    @Test func aPDFSentWithSettingsGetsThePresetAndPolicy() async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        settings.quality = .smallest
        settings.removeLocation = true
        settings.keepOtherMetadata = true
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", Self.pdf)
            let engine = PDFEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([file], settings: settings).value

            #expect(result.outcome == .replaced(before: Self.pdf.count, after: Self.shrunk.count))
            #expect(engine.requests.first?.quality == .smallest)
            #expect(engine.requests.first?.metadata == MetadataPolicy(removeLocation: true, keepOther: true))
        }
    }

    /// A PDF added to a **Watched folder** (#108) shrinks as a dropped one does: in place after a
    /// backup, even with an output folder chosen, and Undo puts it back.
    @Test func aWatchedPDFIsWrittenInPlaceEvenWithAnOutputFolderChosenAndUndoPutsItBack() async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", Self.pdf)
            let before = try #require(inode(of: file))
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            settings.destination = .folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))
            let engine = PDFEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([file], settings: settings, alwaysInPlace: true).value

            #expect(result.outcome == .replaced(before: Self.pdf.count, after: Self.shrunk.count))
            #expect(try Data(contentsOf: file) == Self.shrunk)
            #expect(inode(of: file) == before)
            #expect(folders(in: output).isEmpty)
            #expect(result.userFileRuns.map(\.originalType) == [.pdf])
            await setup.history.finishWrites()

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == Self.pdf)
        }
    }

    /// A PDF the helper leaves as it is, or a result that is not smaller, is never written, and
    /// nothing is backed up.
    @Test(arguments: [PDFEngine.Answer.unchanged, .larger])
    func aPDFThatDoesNotGetSmallerStaysAsItIs(_ answer: PDFEngine.Answer) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", Self.pdf)
            let engine = PDFEngine(writes: Data(repeating: 1, count: Self.pdf.count + 1), answer: answer)

            let result = await setup.shrinker(engine).enqueue([file], options: options()).value

            #expect(result.outcome == .unchanged(size: Self.pdf.count, reason: .alreadyOptimal))
            #expect(try Data(contentsOf: file) == Self.pdf)
            #expect(result.userFileRuns.isEmpty)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    /// A helper that fails (a damaged PDF) leaves the file as it is, and the drop reports the
    /// failure: nothing is backed up.
    @Test func aPDFTheHelperCannotShrinkIsReportedAndLeftAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Scan.pdf", Self.pdf)
            let engine = PDFEngine(writes: Self.shrunk, answer: .fails)

            let result = await setup.shrinker(engine).enqueue([file], options: options()).value

            guard case .failed = result.outcome else {
                Issue.record("expected a failure, got \(result.outcome)")
                return
            }
            #expect(try Data(contentsOf: file) == Self.pdf)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    /// The PDF the helper reads is opened as an image file is: never through a symbolic link,
    /// which could have taken the file's place since it was checked, and only a regular file.
    @Test func aPDFIsOpenedOnlyAsARegularFileNeverThroughASymbolicLink() async throws {
        try await withTemporaryFolder { folder in
            let file = try Setup(folder).file("Scan.pdf", Self.pdf)
            let link = folder.appending(path: "Link.pdf")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

            let opened = try #require(CopiedFile.openRegularFile(file))
            #expect(try opened.handle.readToEnd() == Self.pdf)
            #expect(Int(opened.info.st_size) == Self.pdf.count)
            #expect(CopiedFile.openRegularFile(link) == nil)
            #expect(CopiedFile.openRegularFile(folder) == nil)
        }
    }

    /// A run where one PDF stays for its attachments and another is already optimal says why the
    /// first stayed: that reason has a way to shrink it, and Already optimal has none.
    @Test func aRunWithAPDFLeftForItsAttachmentsSaysSo() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let attached = try setup.file("Attached.pdf", Self.pdf)
            let optimal = try setup.file("Optimal.pdf", Self.pdf)
            let engine = PDFEngine(writes: Self.shrunk, answers: [.attachment, .unchanged])

            let result = await setup.shrinker(engine).enqueue([attached, optimal], options: options()).value

            #expect(result.outcome == .unchanged(size: Self.pdf.count * 2, reason: .hasAttachment))
        }
    }

    /// The capsule offers Shrink anyway (#135) only for a drop of one PDF left as it is for its
    /// signature: not in a drop of several files, and not for a PDF left for another reason.
    @Test func shrinkAnywayIsOfferedOnlyForADropOfOneSignedPDF() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let signed = try setup.file("Signed.pdf", Self.pdf)
            let other = try setup.file("Other.pdf", Self.pdf)

            let one = await setup.shrinker(PDFEngine(writes: Self.shrunk, answer: .signed)).enqueue([signed], options: options())
            let two = await setup.shrinker(PDFEngine(writes: Self.shrunk, answer: .signed))
                .enqueue([signed, other], options: options()).value
            let attached = await setup.shrinker(PDFEngine(writes: Self.shrunk, answer: .attachment))
                .enqueue([signed], options: options()).value

            let offer = await one.value.signedPDF
            #expect(await one.value.outcome == .skipped(.signedPDF))
            #expect(offer?.file == signed)
            #expect(two.signedPDF == nil)
            #expect(attached.signedPDF == nil)
        }
    }

    /// In a drop of a PDF and a file that is neither an image nor a PDF, the PDF shrinks and the
    /// other file is left as it is.
    @Test func aDroppedPDFAndTextFileEachGoTheirWay() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let pdf = try setup.file("Scan.pdf", Self.pdf)
            let text = try setup.file("Notes.txt", Data("notes".utf8))
            let engine = PDFEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([text, pdf], options: options()).value

            #expect(engine.requests.count == 1)
            #expect(try Data(contentsOf: pdf) == Self.shrunk)
            #expect(result.userFileRuns.count == 1)
        }
    }
}

/// Shrinks PDFs only: writes `writes` to the output and answers as `answer` says.
final class PDFEngine: Engine, @unchecked Sendable {
    enum Answer: Sendable {
        /// The bytes are written, and reported as a smaller PDF.
        case shrunk
        /// Nothing is written: the PDF stays as it is.
        case unchanged
        /// The bytes are written and reported, though they are not smaller.
        case larger
        /// The helper fails, as on a damaged PDF.
        case fails
        /// Nothing is written: the PDF has attachments that Remove location would drop.
        case attachment
        /// The PDF is signed (#135): nothing is written unless the request asks to shrink it
        /// anyway, and then it shrinks.
        case signed
    }

    struct Request: Sendable {
        let input: Data
        let quality: QualityPreset
        let metadata: MetadataPolicy
        let shrinkSigned: Bool
    }

    private let writes: Data
    private let answers: [Answer]
    private let received = Mutex<[Request]>([])

    /// `answers` in turn, one for each PDF; the last one for any PDF after it.
    init(writes: Data, answers: [Answer]) {
        self.writes = writes
        self.answers = answers
    }

    convenience init(writes: Data, answer: Answer = .shrunk) {
        self.init(writes: writes, answers: [answer])
    }

    var requests: [Request] { received.withLock { $0 } }

    func shrinkPDF(
        input: FileHandle, output: FileHandle, quality: QualityPreset, metadata: MetadataPolicy, shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFOutcome {
        let data = (try? input.readToEnd()) ?? Data()
        let answer = received.withLock { received in
            received.append(Request(input: data, quality: quality, metadata: metadata, shrinkSigned: shrinkSigned))
            return answers[min(received.count, answers.count) - 1]
        }
        switch answer {
        case .unchanged: return .unchanged(.alreadyOptimal)
        case .attachment: return .unchanged(.hasAttachment)
        case .fails: throw .rejected("cannot shrink the PDF: Ghostscript failed")
        case .signed where !shrinkSigned: return .signed
        case .shrunk, .larger, .signed:
            try? output.write(contentsOf: writes)
            return .shrunk(size: writes.count)
        }
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        throw .rejected("images are not this engine's")
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        throw .rejected("images are not this engine's")
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        throw .rejected("images are not this engine's")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        throw .rejected("images are not this engine's")
    }

    func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> FitOutcome {
        throw .rejected("images are not this engine's")
    }
}
