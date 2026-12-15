import CoreGraphics
import Foundation
import PDFKit
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import Testing

/// The helper's PDF shrink (#134): Ghostscript reads the PDF from one file handle and writes the
/// result to another, as the app sends them over XPC. A result that is not smaller is never
/// kept, and the location goes with Remove location on.
@Suite struct PDFShrinkTests {
    /// A folder for one test's files, deleted after it.
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PDFShrinkTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// Shrinks the fixture `name`, or `pdf` under that name, with `DecoderService`, through file
    /// handles, into a new file.
    private func shrink(
        _ name: String, pdf: Data? = nil, quality: QualityPreset, metadata: MetadataPolicy = MetadataPolicy(),
        in folder: URL
    ) async throws -> (PDFOutcome, input: URL, output: URL) {
        let input = folder.appending(path: "\(name).pdf")
        try (pdf ?? Fixture.pdf(name)).write(to: input)
        let output = folder.appending(path: "out.pdf")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let reading = try FileHandle(forReadingFrom: input)
        let writing = try FileHandle(forUpdating: output)
        defer {
            try? reading.close()
            try? writing.close()
        }
        let request = PDFRequest(input: reading, output: writing, quality: quality, metadata: metadata)
        let reply: (PDFReply?, String?) = await withCheckedContinuation { continuation in
            DecoderService().shrinkPDF(request) { continuation.resume(returning: ($0, $1)) }
        }
        let outcome = try #require(reply.0?.outcome, "\(reply.1 ?? "no reply")")
        return (outcome, input, output)
    }

    private func size(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
    }

    /// The text of each page, as PDFKit selects it.
    private func pageTexts(_ url: URL) throws -> [String] {
        let document = try #require(PDFDocument(url: url))
        return (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
    }

    /// A scan of two pages at 300 dpi comes out smaller at Balanced, with both pages and the
    /// invisible text over each still there to select.
    @Test func aScannedPDFAtBalancedComesOutSmallerWithEveryPageAndItsText() async throws {
        try await withFolder { folder in
            let (outcome, input, output) = try await shrink("scanned", quality: .balanced, in: folder)

            #expect(outcome == .shrunk(size: try size(output)))
            #expect(try size(output) < size(input))
            #expect(ImageType(signatureOf: try Data(contentsOf: output)) == .pdf)
            #expect(try pageTexts(output) == pageTexts(input))
            #expect(try pageTexts(output) == ["Scanned by Scrunch page one", "Second page of the scan"])
        }
    }

    /// A PDF already as small as Ghostscript writes it stays as it is at every preset: nothing
    /// is written, and the input is not touched.
    @Test(arguments: QualityPreset.allCases)
    func aPDFThatDoesNotGetSmallerIsLeftUnchanged(_ quality: QualityPreset) async throws {
        try await withFolder { folder in
            let (outcome, input, output) = try await shrink("text", quality: quality, in: folder)

            #expect(outcome == .unchanged(.alreadyOptimal))
            #expect(try size(output) == 0)
            #expect(try Data(contentsOf: input) == Fixture.pdf("text"))
        }
    }

    /// With Remove location on, the location in the document's XMP, in its document information
    /// and in its JPEG's EXIF and XMP is gone from the result, at Lossless, which copies the
    /// JPEG as it is, and at Balanced. The page and its text stay.
    @Test(arguments: [QualityPreset.lossless, .balanced])
    func withRemoveLocationOnTheLocationGoes(_ quality: QualityPreset) async throws {
        let original = Fixture.pdf("location")
        // The fixture has each of them.
        for value in Self.locationValues { #expect(original.range(of: Data(value.utf8)) != nil) }
        #expect(Self.jpegs(in: original).contains(where: Fixture.hasLocation))
        try await withFolder { folder in
            let (outcome, input, output) = try await shrink(
                "location", quality: quality, metadata: MetadataPolicy(removeLocation: true, keepOther: true), in: folder
            )

            #expect(outcome == .shrunk(size: try size(output)))
            let shrunk = try Data(contentsOf: output)
            for value in Self.locationValues { #expect(shrunk.range(of: Data(value.utf8)) == nil, "\(value)") }
            let jpegs = Self.jpegs(in: shrunk)
            #expect(!jpegs.isEmpty)
            #expect(!jpegs.contains(where: Fixture.hasLocation))
            let attributes = try #require(PDFDocument(url: output)).documentAttributes ?? [:]
            #expect(attributes.keys.allSatisfy { !"\($0)".contains("GPS") })
            #expect(try pageTexts(output) == pageTexts(input))
        }
    }

    /// With Remove location on, a PDF with an attachment stays as it is (#134), and the outcome
    /// says why, not "Already optimal". The attachment here is an embedded file added to `text`
    /// after its end; the helper looks for it in the bytes, before Ghostscript runs.
    @Test func withRemoveLocationOnAPDFWithAnAttachmentStaysAsItIsAndSaysWhy() async throws {
        let attached = Fixture.pdf("text")
            + Data("9 0 obj\n<< /Type /EmbeddedFile /Length 5 >>\nstream\nhello\nendstream\nendobj\n".utf8)
        try await withFolder { folder in
            let (outcome, input, output) = try await shrink(
                "attached", pdf: attached, quality: .balanced,
                metadata: MetadataPolicy(removeLocation: true, keepOther: false), in: folder
            )

            #expect(outcome == .unchanged(.hasAttachment))
            #expect(try size(output) == 0)
            #expect(try Data(contentsOf: input) == attached)
        }
    }

    /// With "Keep other metadata" off, the result keeps none of the document information the
    /// fixture has (its title, author, subject, keywords, creator and producer) and no document
    /// XMP, with Remove location on or off. The page and its text stay.
    @Test(arguments: [QualityPreset.lossless, .balanced], [true, false])
    func withKeepOtherMetadataOffTheDocumentInformationAndXMPGo(_ quality: QualityPreset, removeLocation: Bool) async throws {
        let original = Self.information(of: Fixture.pdf("location"))
        #expect(original.filter { Self.fixtureInformation[$0.key] != nil } == Self.fixtureInformation)
        #expect(Self.hasXMP(Fixture.pdf("location")))
        try await withFolder { folder in
            let (outcome, input, output) = try await shrink(
                "location", quality: quality, metadata: MetadataPolicy(removeLocation: removeLocation, keepOther: false),
                in: folder
            )

            #expect(outcome == .shrunk(size: try size(output)))
            let shrunk = try Data(contentsOf: output)
            let information = Self.information(of: shrunk)
            for (key, value) in Self.fixtureInformation {
                #expect(information[key] ?? "" != value, "\(key)")
                if key != "Producer" { #expect(information[key] ?? "" == "", "\(key)") }
            }
            #expect(!Self.hasXMP(shrunk))
            #expect(try pageTexts(output) == pageTexts(input))
        }
    }

    /// With "Keep other metadata" on, the result keeps the fixture's title, author, subject,
    /// keywords and creator, and has document XMP. Its producer is Ghostscript.
    @Test func withKeepOtherMetadataOnTheDocumentInformationStays() async throws {
        try await withFolder { folder in
            let (outcome, _, output) = try await shrink(
                "location", quality: .balanced, metadata: MetadataPolicy(removeLocation: true, keepOther: true), in: folder
            )

            #expect(outcome == .shrunk(size: try size(output)))
            let shrunk = try Data(contentsOf: output)
            var kept = Self.fixtureInformation
            kept["Producer"] = nil
            #expect(Self.information(of: shrunk).filter { kept[$0.key] != nil } == kept)
            #expect(Self.hasXMP(shrunk))
        }
    }

    /// The document information of `location.pdf` but its location.
    private static let fixtureInformation = [
        "Title": "A photo with a location", "Author": "Ana Lisboa", "Subject": "Holiday scan",
        "Keywords": "beach, Lisbon", "Creator": "Acme Scan App", "Producer": "Acme PDF Library",
    ]

    /// The text strings of the document information of `pdf`, by key.
    private static func information(of pdf: Data) -> [String: String] {
        // The document stays while its dictionaries are read: they are its.
        guard let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider),
              let info = document.info
        else { return [:] }
        final class Found { var values: [String: String] = [:] }
        let found = Found()
        defer { withExtendedLifetime(document) {} }
        CGPDFDictionaryApplyBlock(info, { key, object, _ in
            var string: CGPDFStringRef?
            if CGPDFObjectGetValue(object, .string, &string), let string, let text = CGPDFStringCopyTextString(string) {
                found.values[String(cString: key)] = text as String
            }
            return true
        }, nil)
        return found.values
    }

    /// Whether the catalog of `pdf` has document XMP.
    private static func hasXMP(_ pdf: Data) -> Bool {
        guard let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider),
              let catalog = document.catalog
        else { return false }
        var stream: CGPDFStreamRef?
        return withExtendedLifetime(document) { CGPDFDictionaryGetStream(catalog, "Metadata", &stream) }
    }

    /// The location values in `location.pdf`: its XMP's and its document information's.
    private static let locationValues = ["38,43.2057N", "9,8.9463W", "38.7 N 9.1 W"]

    /// The JPEG images of every page of `pdf`, as stored.
    private static func jpegs(in pdf: Data) -> [Data] {
        guard let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider) else { return [] }
        final class Found { var jpegs: [Data] = [] }
        let found = Found()
        for number in 1...max(document.numberOfPages, 1) {
            guard let resources = document.page(at: number)?.dictionary.flatMap({ $0.dictionary("Resources") }),
                  let objects = resources.dictionary("XObject")
            else { continue }
            CGPDFDictionaryApplyBlock(objects, { _, object, _ in
                var stream: CGPDFStreamRef?
                guard CGPDFObjectGetValue(object, .stream, &stream), let stream else { return true }
                var format = CGPDFDataFormat.raw
                if let data = CGPDFStreamCopyData(stream, &format), format == .jpegEncoded { found.jpegs.append(data as Data) }
                return true
            }, nil)
        }
        return found.jpegs
    }
}

private extension CGPDFDictionaryRef {
    func dictionary(_ key: String) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(self, key, &value) ? value : nil
    }
}
