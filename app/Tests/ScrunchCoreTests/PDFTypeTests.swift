import Foundation
import ScrunchCore
import Testing

/// PDF files (#134) are told apart from images by their first bytes only, as the image formats
/// are: the PDF header, "%PDF-" and the version.
@Suite struct PDFTypeTests {
    @Test(arguments: ["%PDF-1.4\n%\u{E2}\u{E3}\u{CF}\u{D3}\n", "%PDF-1.7\n", "%PDF-2.0\r\n", "%PDF-"])
    func aPDFHeaderIsAPDF(_ header: String) {
        #expect(ImageType(signatureOf: Data(header.utf8) + Data(repeating: 0, count: 100)) == .pdf)
    }

    /// A PostScript file, a header that is cut short or not at the start, and text that only
    /// mentions a PDF are not PDFs.
    @Test(arguments: ["%!PS-Adobe-3.0\n", "%PDF", "%PD", " %PDF-1.7\n", "pdf %PDF-1.7", "%pdf-1.7\n"])
    func otherBytesAreNotAPDF(_ header: String) {
        #expect(ImageType(signatureOf: Data(header.utf8)) == nil)
    }

    /// A PDF is not an image: it has no image extension or name of its own among them, and the
    /// other formats are still told apart as before.
    @Test func aPDFHasItsOwnNameAndExtension() {
        #expect(ImageType.pdf.rawValue == "com.adobe.pdf")
        #expect(ImageType.pdf.fileExtension == "pdf")
        #expect(ImageType.pdf.name == "PDF")
        #expect(ImageType.pdf.isPDF)
        #expect(ImageType.allCases.filter(\.isPDF) == [.pdf])
    }
}
