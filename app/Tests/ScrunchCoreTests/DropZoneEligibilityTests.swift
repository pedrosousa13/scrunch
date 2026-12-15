import Foundation
import ScrunchCore
import Testing

/// #104: only a drag whose files include an image Scrunch can shrink shows the drop zone and
/// highlights the menu bar icon. Decided from the dragged URLs alone, without reading a file.
@Suite struct DropZoneEligibilityTests {
    @Test func aPNGIsEligible() {
        #expect(DropZone.isEligible(fileURLs: [URL(fileURLWithPath: "/tmp/shot.png")]))
    }

    @Test func aJPEGIsEligible() {
        #expect(DropZone.isEligible(fileURLs: [URL(fileURLWithPath: "/tmp/photo.jpg")]))
    }

    /// A PDF is eligible (#134): a drop shrinks it.
    @Test func aPDFIsEligible() {
        #expect(DropZone.isEligible(fileURLs: [URL(fileURLWithPath: "/tmp/report.pdf")]))
    }

    @Test func aTextFileIsNotEligible() {
        #expect(!DropZone.isEligible(fileURLs: [URL(fileURLWithPath: "/tmp/notes.rtf")]))
    }

    @Test func aFolderIsNotEligible() {
        #expect(!DropZone.isEligible(fileURLs: [URL(fileURLWithPath: "/tmp/Shots", isDirectory: true)]))
    }

    @Test func aFolderNamedLikeAnImageIsNotEligible() {
        #expect(!DropZone.isEligible(fileURLs: [URL(fileURLWithPath: "/tmp/Shots.png", isDirectory: true)]))
    }

    @Test func aPNGWithATextFileIsEligible() {
        let urls = [URL(fileURLWithPath: "/tmp/notes.rtf"), URL(fileURLWithPath: "/tmp/shot.png")]
        #expect(DropZone.isEligible(fileURLs: urls))
    }

    @Test func anImageScrunchCannotShrinkIsNotEligible() {
        #expect(!DropZone.isEligible(fileURLs: [URL(fileURLWithPath: "/tmp/scan.bmp")]))
    }

    /// A TIFF is eligible (#164), by either extension.
    @Test(arguments: ["/tmp/scan.tiff", "/tmp/scan.TIF"])
    func aTIFFIsEligible(_ path: String) {
        #expect(DropZone.isEligible(fileURLs: [URL(fileURLWithPath: path)]))
    }

    /// A GIF is eligible (#131).
    @Test(arguments: ["/tmp/anim.gif", "/tmp/anim.GIF"])
    func aGIFIsEligible(_ path: String) {
        #expect(DropZone.isEligible(fileURLs: [URL(fileURLWithPath: path)]))
    }

    @Test func noFilesIsNotEligible() {
        #expect(!DropZone.isEligible(fileURLs: []))
    }
}
