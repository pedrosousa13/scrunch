// Draws photo.heic: a 256 × 192 HEIC in Display P3, saved by ImageIO at its top quality, for the
// HEIC tests (#161). It is the app's photo fixture (app/Tests/ScrunchCoreTests/Fixtures/photo.jpg)
// with a red square (0.75, 0.25, 0.25) in the top left corner and a blue one (0.25, 0.25, 0.75)
// in the top right, each 16 × 16. Not pure red and blue: squares of such saturated colors keep
// ImageIO's HEVC encoder from meeting Balanced below its top quality. It has an EXIF orientation of
// 6 (turned 90° clockwise), a GPS location and a lens model, so the metadata policy has something
// to keep and to remove.
// Usage, in app/Tests/ScrunchCoreTests/Fixtures (the fixture is documented in Fixtures.swift):
// swift ../../../../engine/tests/fixtures/make-heic.swift photo.jpg photo.heic
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
let photo = CGImageSourceCreateWithURL(URL(fileURLWithPath: arguments[1]) as CFURL, nil)!
let (width, height) = (256, 192)
let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
let context = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
    space: p3, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
context.draw(CGImageSourceCreateImageAtIndex(photo, 0, nil)!, in: CGRect(x: 0, y: 0, width: width, height: height))
// Core Graphics puts y = 0 at the bottom: these are the image's first 16 rows.
context.setFillColor(CGColor(colorSpace: p3, components: [0.75, 0.25, 0.25, 1])!)
context.fill(CGRect(x: 0, y: height - 16, width: 16, height: 16))
context.setFillColor(CGColor(colorSpace: p3, components: [0.25, 0.25, 0.75, 1])!)
context.fill(CGRect(x: width - 16, y: height - 16, width: 16, height: 16))
let image = context.makeImage()!

let destination = CGImageDestinationCreateWithURL(
    URL(fileURLWithPath: arguments[2]) as CFURL, UTType.heic.identifier as CFString, 1, nil)!
let gps: [CFString: Any] = [
    kCGImagePropertyGPSLatitude: 38.7, kCGImagePropertyGPSLatitudeRef: "N",
    kCGImagePropertyGPSLongitude: 9.1, kCGImagePropertyGPSLongitudeRef: "W",
]
let properties: [CFString: Any] = [
    kCGImageDestinationLossyCompressionQuality: 1.0,
    kCGImagePropertyOrientation: 6,
    kCGImagePropertyGPSDictionary: gps,
    kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Test lens"],
]
CGImageDestinationAddImage(destination, image, properties as CFDictionary)
precondition(CGImageDestinationFinalize(destination))
