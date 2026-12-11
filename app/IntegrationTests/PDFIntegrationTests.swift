import Foundation
import PDFKit
import ScrunchCore
import Testing

/// A dropped PDF (#134), shrunk by Ghostscript in the real, sandboxed decoder helper: the helper
/// has no file access, so it reads and writes only through the file handles the app sends. A
/// damaged PDF fails in the helper and the app reports it.
@Suite(.serialized) struct PDFIntegrationTests {
    static let resources = Bundle(for: BundleToken.self).resourceURL!
    final class BundleToken {}

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "scrunch-pdf-it-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    private func options() -> DroppedFileShrinker.Options {
        DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false,
            pureRustJPEG: false, keepFileAttributes: true, destination: .inPlace
        )
    }

    /// The pages' text, as PDFKit selects it.
    private func texts(_ url: URL) throws -> [String] {
        let document = try #require(PDFDocument(url: url))
        return (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
    }

    @Test func aDroppedScanIsShrunkInPlaceByTheHelperWithEveryPageAndItsText() async throws {
        try await withFolder { folder in
            let file = folder.appending(path: "scanned.pdf")
            let original = try Data(contentsOf: Self.resources.appending(components: "Fixtures", "scanned.pdf"))
            try original.write(to: file)
            let backups = BackupStore(directory: folder.appending(path: "Backups"))
            let shrinker = DroppedFileShrinker(engine: XPCEngine(), backups: backups)

            let result = await shrinker.enqueue([file], options: options()).value

            let shrunk = try Data(contentsOf: file)
            #expect(result.outcome == .replaced(before: original.count, after: shrunk.count))
            #expect(shrunk.count < original.count)
            #expect(result.userFileRuns.map(\.originalType) == [.pdf])
            #expect(try texts(file) == ["Scanned by Scrunch page one", "Second page of the scan"])
        }
    }

    /// A PDF cut short: Ghostscript stops at the error in the helper, the drop reports a failure,
    /// the file stays as it is, and the helper still answers the next request.
    @Test func aDamagedPDFFailsInTheHelperAndTheFileStaysAsItIs() async throws {
        try await withFolder { folder in
            let file = folder.appending(path: "damaged.pdf")
            let text = try Data(contentsOf: Self.resources.appending(components: "Fixtures", "text.pdf"))
            let damaged = text.prefix(300) + Data(repeating: 0x41, count: 4000)
            try damaged.write(to: file)
            let engine = XPCEngine()
            let shrinker = DroppedFileShrinker(engine: engine, backups: BackupStore(directory: folder.appending(path: "Backups")))

            let result = await shrinker.enqueue([file], options: options()).value

            switch result.outcome {
            case .failed, .unchanged: break
            default: Issue.record("expected a failure or no change, got \(result.outcome)")
            }
            #expect(try Data(contentsOf: file) == damaged)
            let scan = folder.appending(path: "scanned.pdf")
            try Data(contentsOf: Self.resources.appending(components: "Fixtures", "scanned.pdf")).write(to: scan)
            let next = await shrinker.enqueue([scan], options: options()).value
            guard case .replaced = next.outcome else {
                Issue.record("expected the next PDF to shrink, got \(next.outcome)")
                return
            }
        }
    }
}
