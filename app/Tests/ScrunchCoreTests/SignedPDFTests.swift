import Foundation
@testable import ScrunchCore
import ScrunchDecoderProtocol
import Testing

/// A digitally signed PDF (#135) stays as it is, as a shrink would make its signature invalid.
/// These run the helper's own PDF path in the test process (`LocalEngine`): the engine's
/// signature check and Ghostscript, on a scan with a signature added the way a signing app adds
/// one.
@Suite struct SignedPDFTests {
    /// A signature dictionary, as a signing app writes it: no real signature, which nothing here
    /// checks.
    private static let signature = "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached "
        + "/ByteRange [0 840 1866 310] /Contents <30820a1b> /M (D:20261216120000Z) >>"
    /// A signature field no one signed: no value, so no signature dictionary.
    private static let emptyField = "<< /FT /Sig /T (Signature1) /Type /Annot /Subtype /Widget /Rect [0 0 0 0] >>"

    /// `pdf` with `object` added in an incremental update, as a signing app adds its signature:
    /// the object, a cross-reference section for it, and a trailer that points to the one before.
    static func updated(_ pdf: Data, adding object: String) throws -> Data {
        func after(_ token: String) throws -> [Substring] {
            let range = try #require(pdf.range(of: Data(token.utf8), options: .backwards))
            return String(decoding: pdf[range.upperBound...].prefix(40), as: UTF8.self)
                .split(whereSeparator: \.isWhitespace)
        }
        let previous = try #require(Int(try after("startxref")[0]))
        let size = try #require(Int(try after("/Size")[0]))
        let root = try after("/Root").prefix(3).joined(separator: " ")
        var updated = pdf + Data("\n".utf8)
        let offset = updated.count
        updated += Data("\(size) 0 obj\n\(object)\nendobj\n".utf8)
        let xref = updated.count
        updated += Data((
            "xref\n\(size) 1\n\(String(format: "%010d", offset)) 00000 n \ntrailer\n"
                + "<< /Size \(size + 1) /Root \(root) /Prev \(previous) >>\nstartxref\n\(xref)\n%%EOF\n"
        ).utf8)
        return updated
    }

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
    }

    private func options() -> DroppedFileShrinker.Options {
        DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true,
            destination: .inPlace
        )
    }

    /// Settings in a defaults domain of their own, deleted after `body`.
    private func withSettings(_ body: (Settings) async throws -> Void) async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(Settings(defaults: defaults))
    }

    /// A dropped signed PDF is the same bytes after the drop, with no backup and no History
    /// entry. The capsule says why, "Skipped: signed PDF", and offers Shrink anyway.
    @Test func aDroppedSignedPDFStaysByteIdenticalAndTheCapsuleOffersShrinkAnyway() async throws {
        let signed = try Self.updated(Fixture.pdf("scanned"), adding: Self.signature)
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Contract.pdf", signed)

            let result = await setup.shrinker.enqueue([file], options: options()).value

            #expect(try Data(contentsOf: file) == signed)
            #expect(result.outcome == .skipped(.signedPDF))
            #expect(result.outcome.summary == "Skipped: signed PDF")
            #expect(ResultCapsule(result.outcome) == .skipped(reason: "signed PDF"))
            #expect(result.showsCapsule)
            #expect(result.signedPDF?.file == file)
            #expect(ResultCapsule.shrinkAnywayHelp.contains("signature becomes invalid"))
            #expect(result.userFileRuns.isEmpty)
            #expect(folders(in: setup.backups.directory).isEmpty)
            await setup.history.finishWrites()
            #expect(await setup.history.pruneAndList().isEmpty)
        }
    }

    /// Shrink anyway shrinks the signed PDF as any PDF shrinks, in place after a backup, and its
    /// Undo puts the signed original back, byte for byte.
    @Test func shrinkAnywayShrinksTheSignedPDFAndUndoPutsItBack() async throws {
        let signed = try Self.updated(Fixture.pdf("scanned"), adding: Self.signature)
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Contract.pdf", signed)
            let skipped = await setup.shrinker.enqueue([file], options: options()).value
            let offer = try #require(skipped.signedPDF)

            let result = await setup.shrinker.shrinkAnyway(offer).value

            let shrunk = try Data(contentsOf: file)
            #expect(result.outcome == .replaced(before: signed.count, after: shrunk.count))
            #expect(shrunk.count < signed.count)
            #expect(ImageType(signatureOf: shrunk) == .pdf)
            #expect(result.signedPDF == nil)
            #expect(result.userFileRuns.map(\.originalType) == [.pdf])

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == signed)
        }
    }

    /// A signed PDF dropped with another file stays byte for byte as it was, and the other file
    /// shrinks. Shrink anyway is offered only for a drop of one file.
    @Test func aSignedPDFDroppedWithAnotherFileStaysAsItIsAndTheOtherShrinks() async throws {
        let signed = try Self.updated(Fixture.pdf("scanned"), adding: Self.signature)
        let other = Fixture.pdf("scanned")
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let signedFile = try setup.file("Contract.pdf", signed)
            let otherFile = try setup.file("Scan.pdf", other)

            let result = await setup.shrinker.enqueue([signedFile, otherFile], options: options()).value

            let shrunk = try Data(contentsOf: otherFile)
            #expect(try Data(contentsOf: signedFile) == signed)
            #expect(shrunk.count < other.count)
            #expect(result.outcome == .filesReplaced(shrunk: 1, files: 2, before: other.count, after: shrunk.count))
            #expect(result.userFileRuns.map(\.originalType) == [.pdf])
            #expect(result.signedPDF == nil)
            #expect(result.showsCapsule)
        }
    }

    /// A PDF with an empty signature field, which no one signed, shrinks as any PDF does.
    @Test func aPDFWithAnEmptySignatureFieldShrinks() async throws {
        let unsigned = try Self.updated(Fixture.pdf("scanned"), adding: Self.emptyField)
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Form.pdf", unsigned)

            let result = await setup.shrinker.enqueue([file], options: options()).value

            let shrunk = try Data(contentsOf: file)
            #expect(result.outcome == .replaced(before: unsigned.count, after: shrunk.count))
            #expect(shrunk.count < unsigned.count)
            #expect(result.signedPDF == nil)
        }
    }

    /// A signed PDF in a **Watched folder** stays as it is with no capsule, and History records
    /// the skip: its size, as a PDF, with nothing to restore.
    @Test func aWatchedFolderSkipsASignedPDFSilentlyAndHistoryRecordsTheSkip() async throws {
        let signed = try Self.updated(Fixture.pdf("scanned"), adding: Self.signature)
        try await withSettings { settings in
            try await withTemporaryFolder { folder in
                let setup = Setup(folder)
                let file = try setup.file("Contract.pdf", signed)

                let result = await setup.shrinker.enqueue(
                    [file], settings: settings, watchedFolder: WatchedFolder(bookmark: Data([1]))
                ).value

                #expect(try Data(contentsOf: file) == signed)
                #expect(result.outcome == .skipped(.signedPDF))
                #expect(!result.showsCapsule)
                await setup.history.finishWrites()
                let entries = await setup.history.pruneAndList()
                let entry = try #require(entries.first)
                #expect(entries.count == 1)
                #expect(entry.skipped == .signedPDF)
                #expect(entry.originalType == .pdf)
                #expect(entry.originalSize == signed.count)
                #expect(entry.optimizedSize == signed.count)
                #expect(!entry.restoresFile)
                #expect(HistoryRowText(entry).change == "Skipped: signed PDF")
                #expect(!HistoryRowText(entry).hasCompare)
            }
        }
    }
}
