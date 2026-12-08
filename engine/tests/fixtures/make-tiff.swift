// Makes the TIFF test fixtures (#164) from photo.heic (see make-heic.swift). ImageIO writes them,
// but for the BigTIFF, which libtiff's tiffcp (from Homebrew's libtiff) writes, and the files
// whose directory comes first, which this script writes byte by byte: ImageIO and tiffcp write
// the directory after the image data.
// - photo.tiff: photo.heic's pixels as an uncompressed TIFF, so a compressed one is smaller, with
//   photo.heic's Display P3 profile, orientation 6, its EXIF (a GPS location and a lens model)
//   and an XMP keyword (Dublin Core's subject), which no EXIF tag holds.
// - multipage.tiff: two 16 × 12 pages of it.
// - photo-16bit.tiff: 128 × 96 with 16 bits per sample (RGB, Display P3), uncompressed: a flat
//   color that 8 bits cannot hold, so a compressed one is smaller, and photo.heic drawn at 64 × 48
//   in the middle.
// - untagged-cmyk.tiff: photo.heic drawn at 128 × 96 in CMYK, uncompressed, with no ICC profile.
// Fuzz corpus files, 16 × 12, from its top edge:
// - photo-16x12.tiff (uncompressed), photo-16x12-lzw.tiff (LZW), bigtiff-16x12.tiff (a BigTIFF,
//   little-endian), multipage-16x12.tiff (two pages), directory-first-16x12.tiff (little-endian,
//   its directory before its one strip) and truncated.tiff (that file cut in its strip).
// Usage, in app/Tests/ScrunchCoreTests/Fixtures (the fixtures are documented in Fixtures.swift):
// swift ../../../../engine/tests/fixtures/make-tiff.swift photo.heic photo.tiff multipage.tiff \
//     ../../../../engine/fuzz/corpus/untrusted_input photo-16bit.tiff untagged-cmyk.tiff
import CoreGraphics
import Foundation
import ImageIO

let arguments = CommandLine.arguments
let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: arguments[1]) as CFURL, nil)!
let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
let corpus = URL(fileURLWithPath: arguments[4])

/// `images` as one TIFF, a page each, with `compression` (a TIFF compression scheme).
func tiff(_ images: [CGImage], compression: Int = 1) -> Data {
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, "public.tiff" as CFString, images.count, nil)!
    let properties = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: compression]] as CFDictionary
    for image in images { CGImageDestinationAddImage(destination, image, properties) }
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
}

// photo.tiff: photo.heic's metadata, with the keyword added. ImageIO writes no compression when
// the image comes with metadata.
let metadata = CGImageMetadataCreateMutableCopy(CGImageSourceCopyMetadataAtIndex(source, 0, nil)!)!
let subject = CGImageMetadataTagCreate(
    kCGImageMetadataNamespaceDublinCore, kCGImageMetadataPrefixDublinCore, "subject" as CFString, .arrayUnordered,
    ["Test keyword"] as CFArray
)!
precondition(CGImageMetadataSetTagWithPath(metadata, nil, "dc:subject" as CFString, subject))
let photo = NSMutableData()
let destination = CGImageDestinationCreateWithData(photo, "public.tiff" as CFString, 1, nil)!
CGImageDestinationAddImageAndMetadata(destination, image, metadata, [kCGImagePropertyOrientation: 6] as CFDictionary)
precondition(CGImageDestinationFinalize(destination))
try (photo as Data).write(to: URL(fileURLWithPath: arguments[2]))

// The pages: 16 × 12 pixels at the top edge, half the red square and half the photo, and the
// same turned upside down.
let frame = image.cropping(to: CGRect(x: 8, y: 0, width: 16, height: 12))!
let context = CGContext(
    data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
    space: frame.colorSpace!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
context.translateBy(x: 0, y: 12)
context.scaleBy(x: 1, y: -1)
context.draw(frame, in: CGRect(x: 0, y: 0, width: 16, height: 12))
let pages = [frame, context.makeImage()!]
try tiff(pages).write(to: URL(fileURLWithPath: arguments[3]))

try tiff([frame]).write(to: corpus.appending(path: "photo-16x12.tiff"))
try tiff([frame], compression: 5).write(to: corpus.appending(path: "photo-16x12-lzw.tiff"))
try tiff(pages).write(to: corpus.appending(path: "multipage-16x12.tiff"))

let work = FileManager.default.temporaryDirectory.appending(path: "make-tiff-\(getpid())")
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: work) }
let plain = work.appending(path: "plain.tiff")
try tiff([frame]).write(to: plain)
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
process.arguments = ["tiffcp", "-8", plain.path, corpus.appending(path: "bigtiff-16x12.tiff").path]
try process.run()
process.waitUntilExit()
precondition(process.terminationStatus == 0, "tiffcp failed")

// The frame's RGB pixels in a little-endian TIFF whose directory comes first, then one strip.
let rgb = CGContext(
    data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 64,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
rgb.draw(frame, in: CGRect(x: 0, y: 0, width: 16, height: 12))
let pixels = UnsafeBufferPointer(start: rgb.data!.assumingMemoryBound(to: UInt8.self), count: 16 * 12 * 4)
let strip = Data(pixels.enumerated().filter { $0.offset % 4 != 3 }.map(\.element))
func short(_ value: Int) -> Data { withUnsafeBytes(of: UInt16(value).littleEndian) { Data($0) } }
func long(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
// Tag, type (3 SHORT, 4 LONG) and value, one value each.
let entries: [(Int, Int, Int)] = [
    (256, 3, 16), (257, 3, 12), (258, 3, 8), (259, 3, 1), (262, 3, 2), (273, 4, 0), (277, 3, 3), (278, 3, 12),
    (279, 4, strip.count),
]
let stripOffset = 8 + 2 + entries.count * 12 + 4
var first = Data("II".utf8) + short(42) + long(8) + short(entries.count)
for (tag, type, value) in entries {
    first += short(tag) + short(type) + long(1)
    first += type == 3 ? short(value) + short(0) : long(tag == 273 ? stripOffset : value)
}
first += long(0) + strip
try first.write(to: corpus.appending(path: "directory-first-16x12.tiff"))
try first.prefix(first.count - 100).write(to: corpus.appending(path: "truncated.tiff"))

// photo-16bit.tiff: 16 bits per sample, in photo.heic's profile.
let deep = CGContext(
    data: nil, width: 128, height: 96, bitsPerComponent: 16, bytesPerRow: 0, space: image.colorSpace!,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
deep.setFillColor(CGColor(colorSpace: image.colorSpace!, components: [0.3, 0.55, 0.7, 1])!)
deep.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
deep.interpolationQuality = .high
deep.draw(image, in: CGRect(x: 32, y: 24, width: 64, height: 48))
try tiff([deep.makeImage()!]).write(to: URL(fileURLWithPath: arguments[5]))

// untagged-cmyk.tiff: ImageIO writes the profile of the image's color space, and none for a
// device color space.
let cmyk = CGContext(
    data: nil, width: 128, height: 96, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.genericCMYK)!, bitmapInfo: CGImageAlphaInfo.none.rawValue)!
cmyk.draw(image, in: CGRect(x: 0, y: 0, width: 128, height: 96))
try tiff([cmyk.makeImage()!.copy(colorSpace: CGColorSpaceCreateDeviceCMYK())!])
    .write(to: URL(fileURLWithPath: arguments[6]))
