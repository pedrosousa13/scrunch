import Foundation
import ScrunchCore
import Testing

@Suite struct HistoryRowTextTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func entry(_ before: Int, _ after: Int, type: ImageType = .png, hdr: HistoryEntry.HDR? = nil) -> HistoryEntry {
        HistoryEntry(
            id: UUID(), date: now, preset: .balanced, originalType: type, originalSize: before, optimizedType: type,
            optimizedSize: after, hdr: hdr
        )
    }

    @Test func aShrinkShowsThePercentChangeFormatAndTime() {
        let text = HistoryRowText(entry(2_400_000, 380_000))

        #expect(text.detail(showsFormat: true, now: now) == "−84%, PNG, just now")
        #expect(text.detail(showsFormat: false, now: now) == "−84%, just now")
        #expect(text.spokenDetail(showsFormat: true, now: now) == "84 percent smaller, PNG, just now")
        #expect(text.sizesLabel == "Shrunk from 2.4 megabytes to 380 kilobytes, 84 percent smaller")
        #expect(text.hasCompare)
        #expect(text.copyAgainHelp == "Put the smaller image on the clipboard again")
    }

    /// The same size on both sides: no percent change, no "smaller", and the HDR outcome (#13).
    @Test(arguments: [(HistoryEntry.HDR.kept, "HDR kept, metadata removed"), (.lost, "HDR lost")])
    func anHDREntryShowsItsHDRLabelAndNoChange(hdr: HistoryEntry.HDR, label: String) {
        let text = HistoryRowText(entry(2_400_000, 2_400_000, type: .jpeg, hdr: hdr))

        #expect(text.detail(showsFormat: true, now: now) == "\(label), JPEG, just now")
        #expect(text.detail(showsFormat: false, now: now) == "\(label), just now")
        #expect(text.spokenDetail(showsFormat: true, now: now) == "\(label), JPEG, just now")
        #expect(text.sizesLabel == "2.4 megabytes, same size")
        for shown in [
            text.detail(showsFormat: true, now: now), text.spokenDetail(showsFormat: true, now: now), text.sizesLabel, text.copyAgainHelp,
        ] {
            #expect(!shown.contains("%") && !shown.contains("percent") && !shown.contains("smaller"), "\(shown)")
        }
        #expect(!text.hasCompare)
        #expect(text.copyAgainHelp == "Put the image with its metadata removed on the clipboard again")
    }

    /// An HDR image that got smaller and stayed HDR (#171): the percent change, as any shrink,
    /// and "HDR kept". No Compare, which cannot show HDR.
    @Test func aSmallerHDREntryShowsThePercentChangeAndHDRKept() {
        let text = HistoryRowText(entry(2_400_000, 380_000, type: .jpeg, hdr: .kept))

        #expect(text.detail(showsFormat: true, now: now) == "−84%, HDR kept, JPEG, just now")
        #expect(text.detail(showsFormat: false, now: now) == "−84%, HDR kept, just now")
        #expect(text.spokenDetail(showsFormat: true, now: now) == "84 percent smaller, HDR kept, JPEG, just now")
        #expect(text.sizesLabel == "Shrunk from 2.4 megabytes to 380 kilobytes, 84 percent smaller")
        #expect(!text.hasCompare)
        #expect(text.copyAgainHelp == "Put the smaller image on the clipboard again")
    }

    /// A file saved in another format (#159) shows both formats, in History and in Recent. No
    /// Compare for WebP or AVIF, which the engine does not decode.
    @Test func aConvertedEntryShowsBothFormats() {
        let text = HistoryRowText(HistoryEntry(
            id: UUID(), date: now, preset: .balanced, originalType: .png, originalSize: 2_400_000, optimizedType: .webp,
            optimizedSize: 380_000
        ))

        #expect(text.detail(showsFormat: true, now: now) == "−84%, PNG → WebP, just now")
        #expect(text.detail(showsFormat: false, now: now) == "−84%, PNG → WebP, just now")
        #expect(text.spokenDetail(showsFormat: true, now: now) == "84 percent smaller, PNG to WebP, just now")
        #expect(!text.hasCompare)
    }

    /// PNG and JPEG both decode, so a JPEG saved as PNG keeps Compare.
    @Test func aFileConvertedToPNGKeepsCompare() {
        let text = HistoryRowText(HistoryEntry(
            id: UUID(), date: now, preset: .balanced, originalType: .jpeg, originalSize: 2_400_000, optimizedType: .png,
            optimizedSize: 380_000
        ))

        #expect(text.detail(showsFormat: false, now: now) == "−84%, JPEG → PNG, just now")
        #expect(text.hasCompare)
    }

    /// The decoder helper decodes a TIFF (#164), so a shrunk TIFF has Compare.
    @Test func aShrunkTIFFHasCompare() {
        let text = HistoryRowText(HistoryEntry(
            id: UUID(), date: now, preset: .lossless, originalType: .tiff, originalSize: 2_400_000, optimizedType: .tiff,
            optimizedSize: 1_000_000
        ))

        #expect(text.spokenDetail(showsFormat: true, now: now) == "58 percent smaller, TIFF, just now")
        #expect(text.hasCompare)
    }
}
