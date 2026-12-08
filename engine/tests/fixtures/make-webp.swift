// Makes the WebP test fixtures (#162) from photo.heic (see make-heic.swift): ImageIO reads WebP
// but cannot write it, so libwebp's command-line tools (cwebp, webpmux, img2webp, from Homebrew's
// webp) write them.
// - photo.webp: photo.heic's pixels as a lossless WebP at libwebp's fastest level (-z 0), so the
//   engine's own lossless encode is smaller, with photo.heic's Display P3 profile and its EXIF:
//   orientation 6, a GPS location and a lens model.
// - animated.webp: two 16 × 12 frames of it, as a lossless animated WebP.
// Usage, in app/Tests/ScrunchCoreTests/Fixtures (the fixtures are documented in Fixtures.swift):
// swift ../../../../engine/tests/fixtures/make-webp.swift photo.heic photo.webp animated.webp
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: arguments[1]) as CFURL, nil)!
let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
let work = FileManager.default.temporaryDirectory.appending(path: "make-webp-\(getpid())")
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
try exif([
    kCGImagePropertyOrientation: properties[kCGImagePropertyOrientation]!,
    kCGImagePropertyGPSDictionary: properties[kCGImagePropertyGPSDictionary]!,
    kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Test lens"],
]).write(to: exifFile)
let lossless = work.appending(path: "lossless.webp")
let withICC = work.appending(path: "icc.webp")
run("cwebp", ["-quiet", "-lossless", "-z", "0", png.path, "-o", lossless.path])
run("webpmux", ["-set", "icc", icc.path, lossless.path, "-o", withICC.path])
run("webpmux", ["-set", "exif", exifFile.path, withICC.path, "-o", arguments[2]])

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
run("img2webp", ["-lossless"] + frames + ["-o", arguments[3]])
