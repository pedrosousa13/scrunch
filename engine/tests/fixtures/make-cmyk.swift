// Draws cmyk.jpg: a 96 × 64 CMYK JPEG (Adobe marker, as ImageIO writes it) with color
// gradients and a few shapes, for the CMYK tests.
// Usage: swift make-cmyk.swift cmyk.jpg
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let (width, height) = (96, 64)
let context = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceCMYK(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
for x in 0..<width {
    let t = CGFloat(x) / CGFloat(width - 1)
    context.setFillColor(CGColor(genericCMYKCyan: t, magenta: 1 - t, yellow: 0.3, black: 0.1, alpha: 1))
    context.fill(CGRect(x: x, y: 0, width: 1, height: height))
}
context.setFillColor(CGColor(genericCMYKCyan: 0, magenta: 0, yellow: 1, black: 0, alpha: 1))
context.fillEllipse(in: CGRect(x: 10, y: 10, width: 30, height: 30))
context.setFillColor(CGColor(genericCMYKCyan: 0, magenta: 0, yellow: 0, black: 1, alpha: 1))
context.fill(CGRect(x: 55, y: 20, width: 30, height: 8))
let image = context.makeImage()!

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = CGImageDestinationCreateWithURL(
    url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(
    destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
precondition(CGImageDestinationFinalize(destination))
