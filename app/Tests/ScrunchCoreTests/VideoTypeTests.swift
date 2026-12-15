import Foundation
import ScrunchCore
import Testing

/// MP4 and MOV files (#125) are told apart from images by their first bytes only, as the image
/// formats are: an ISO base media file type box ("ftyp") and its major brand, or a QuickTime
/// movie's first atom.
@Suite struct VideoTypeTests {
    /// A file type box with `major` as its major brand and `compatible` after it.
    private func fileTypeBox(_ major: String, _ compatible: [String]) -> Data {
        let size = 16 + 4 * compatible.count
        var box = Data([0, 0, 0, UInt8(size)]) + Data("ftyp\(major)".utf8) + Data([0, 0, 0, 0])
        for brand in compatible { box += Data(brand.utf8) }
        return box
    }

    @Test(arguments: [
        ("qt  ", ["qt  "], .mov),
        ("isom", ["isom", "iso2", "avc1", "mp41"], .mp4),
        ("mp42", ["isom", "mp42"], .mp4),
        ("mp41", ["mp41"], .mp4),
        ("iso5", ["iso5", "dash"], .mp4),
        ("avc1", ["isom"], .mp4),
        // Camera and iTunes MPEG-4 videos.
        ("XAVC", ["XAVC", "mp42", "iso2"], .mp4),
        ("M4V ", ["M4V ", "M4A ", "mp42", "isom"], .mp4),
        ("M4VH", ["M4VH", "M4A ", "mp42", "isom"], .mp4),
        ("M4VP", ["M4VP", "M4A ", "mp42", "isom"], .mp4),
        // 3GPP, 3GPP2, DASH and Flash videos are other containers: written as MP4, they would
        // change container.
        ("3gp4", ["3gp4", "isom"], nil),
        ("3gp5", ["3gp5", "isom"], nil),
        ("3gp6", ["3gp6", "isom"], nil),
        ("3g2a", ["3g2a"], nil),
        ("dash", ["iso6", "dash"], nil),
        ("f4v ", ["isom", "mp42", "m4v "], nil),
        // An MPEG-4 sound file is not a video.
        ("M4A ", ["M4A ", "mp42", "isom"], nil),
        // HEIF still images stay images.
        ("heic", ["mif1", "heic"], .heic),
        ("avif", ["mif1", "avif"], .avif),
    ] as [(String, [String], ImageType?)])
    func aFileTypeBoxTellsAVideoByItsMajorBrand(_ major: String, _ compatible: [String], _ expected: ImageType?) {
        #expect(ImageType(signatureOf: fileTypeBox(major, compatible) + Data(count: 100)) == expected)
    }

    /// A QuickTime movie written before file type boxes starts with a movie, media data,
    /// padding or preview atom.
    @Test(arguments: ["moov", "mdat", "wide", "pnot"])
    func aQuickTimeMovieWithNoFileTypeBoxIsAMOV(_ atom: String) {
        let header = Data([0, 0, 0, 8]) + Data(atom.utf8)

        #expect(ImageType(signatureOf: header + Data(count: 100)) == .mov)
    }

    /// Free space ("free", "skip") can lead any ISO base media file: the atom after it tells.
    @Test(arguments: ["free", "skip"])
    func freeSpaceAloneIsNotAVideo(_ atom: String) {
        let header = Data([0, 0, 0, 8]) + Data(atom.utf8)

        #expect(ImageType(signatureOf: header + Data(count: 100)) == nil)
    }

    @Test func freeSpaceThenAnMPEG4FileTypeBoxIsAnMP4() {
        let head = Data([0, 0, 0, 8]) + Data("free".utf8) + fileTypeBox("mp42", ["isom", "mp42"])

        #expect(ImageType(signatureOf: head + Data(count: 100)) == .mp4)
    }

    @Test func freeSpaceThenAMovieAtomIsAMOV() {
        let head = Data([0, 0, 0, 8]) + Data("free".utf8) + Data([0, 0, 0, 8]) + Data("moov".utf8)

        #expect(ImageType(signatureOf: head + Data(count: 100)) == .mov)
    }

    /// Free space bigger than the bytes read hides the atom after it.
    @Test func freeSpacePastTheBytesReadIsNotAVideo() {
        let head = Data([0, 0, 1, 0]) + Data("free".utf8) + fileTypeBox("mp42", ["isom", "mp42"])

        #expect(ImageType(signatureOf: head + Data(count: 300)) == nil)
    }

    /// Only the first 64 bytes count: what follows them does not change the type.
    @Test func onlyTheFirstBytesAreRead() {
        let head = fileTypeBox("qt  ", ["qt  "]) + Data(count: 64)

        #expect(ImageType(signatureOf: head.prefix(64)) == .mov)
        #expect(ImageType(signatureOf: head.prefix(64) + Data(fileTypeBox("isom", ["isom"]))) == .mov)
    }

    @Test func videoTypesAreVideos() {
        #expect(ImageType.mp4.isVideo)
        #expect(ImageType.mov.isVideo)
        #expect(!ImageType.png.isVideo)
        #expect(ImageType.mp4.fileExtension == "mp4")
        #expect(ImageType.mov.fileExtension == "mov")
    }
}
