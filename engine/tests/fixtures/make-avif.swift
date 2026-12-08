// Makes the AVIF test fixtures (#163) from photo.heic (see make-heic.swift) with libavif's avifenc
// (from Homebrew's libavif), as make-webp.swift makes the WebP ones: ImageIO writes AVIF only on
// some macOS versions, and never a lossless one or an image sequence.
// - photo.avif: photo.heic's pixels as a lossless AVIF at avifenc's fastest speed, so the
//   engine's own encode is smaller, with photo.heic's Display P3 profile, its EXIF (a GPS
//   location and a lens model) and an XMP packet with a keyword (Dublin Core's subject), which
//   no EXIF tag holds. Its orientation is an irot property (270° anti-clockwise, EXIF
//   orientation 6), which ImageIO reads as orientation 6, as the EXIF says.
// - animated.avif: two 16 × 12 frames of it, as a lossless AVIF image sequence.
// - hdr.avif: the first frame as a 10-bit AVIF with the PQ transfer (CICP 9/16/9): an HDR image.
// Usage, in app/Tests/ScrunchCoreTests/Fixtures (the fixtures are documented in Fixtures.swift):
// swift ../../../../engine/tests/fixtures/make-avif.swift photo.heic photo.avif animated.avif \
//     hdr.avif
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: arguments[1]) as CFURL, nil)!
let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
let work = FileManager.default.temporaryDirectory.appending(path: "make-avif-\(getpid())")
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: work) }

func write(_ image: CGImage, as type: UTType, to url: URL, properties: CFDictionary? = nil) {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, properties)
    precondition(CGImageDestinationFinalize(destination))
}

func run(_ tool: String, _ arguments: [String]) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [tool] + arguments
    process.standardOutput = FileHandle.nullDevice
    try! process.run()
    process.waitUntilExit()
    precondition(process.terminationStatus == 0, "\(tool) failed")
}

/// The EXIF block (a TIFF file) of a JPEG that ImageIO writes with `properties`. The JPEG is
/// 1 × 1, so the thumbnail ImageIO puts in the EXIF is small.
func exif(_ properties: [CFString: Any]) -> Data {
    let jpeg = work.appending(path: "exif.jpg")
    write(image.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1))!, as: .jpeg, to: jpeg, properties: properties as CFDictionary)
    let bytes = [UInt8](try! Data(contentsOf: jpeg))
    var offset = 2
    while offset + 4 < bytes.count, bytes[offset] == 0xFF {
        let length = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
        let segment = bytes[(offset + 4)..<(offset + 2 + length)]
        if bytes[offset + 1] == 0xE1, segment.starts(with: Array("Exif\0\0".utf8)) { return Data(segment.dropFirst(6)) }
        offset += 2 + length
    }
    fatalError("no EXIF")
}

let png = work.appending(path: "photo.png")
write(image, as: .png, to: png)
let icc = work.appending(path: "photo.icc")
try (image.colorSpace!.copyICCData()! as Data).write(to: icc)
let exifFile = work.appending(path: "photo.exif")
let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
precondition(properties[kCGImagePropertyOrientation] as? Int == 6)
try exif([
    kCGImagePropertyOrientation: 6,
    kCGImagePropertyGPSDictionary: properties[kCGImagePropertyGPSDictionary]!,
    kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Test lens"],
]).write(to: exifFile)
let xmpFile = work.appending(path: "photo.xmp")
try Data((
    #"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">"#
        + #"<rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">"#
        + "<dc:subject><rdf:Bag><rdf:li>Test keyword</rdf:li></rdf:Bag></dc:subject>"
        + "</rdf:Description></rdf:RDF></x:xmpmeta>"
).utf8).write(to: xmpFile)
// irot 3: 270° anti-clockwise, which is 90° clockwise, as EXIF orientation 6.
run("avifenc", [
    "--lossless", "--speed", "10", "--icc", icc.path, "--exif", exifFile.path, "--xmp", xmpFile.path, "--irot", "3",
    png.path, arguments[2],
])

// Two frames: 16 × 12 pixels at the top edge, half the red square and half the photo, and the
// same turned upside down.
let frame = image.cropping(to: CGRect(x: 8, y: 0, width: 16, height: 12))!
let context = CGContext(
    data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
    space: frame.colorSpace!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
context.translateBy(x: 0, y: 12)
context.scaleBy(x: 1, y: -1)
context.draw(frame, in: CGRect(x: 0, y: 0, width: 16, height: 12))
let frames = [frame, context.makeImage()!].enumerated().map { index, frame in
    let url = work.appending(path: "frame\(index).png")
    write(frame, as: .png, to: url)
    return url.path
}
run("avifenc", ["--lossless", "--speed", "10"] + frames + [arguments[3]])
run("avifenc", ["--depth", "10", "--speed", "10", "--qcolor", "90", "--cicp", "9/16/9", "--ignore-icc", frames[0], arguments[4]])
