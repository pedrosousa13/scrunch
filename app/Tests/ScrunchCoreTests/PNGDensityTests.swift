import CoreGraphics
import Foundation
import ImageIO
import ScrunchCore
import Testing
import UniformTypeIdentifiers

/// A PNG's density, read from its `pHYs` chunk without decoding (#120).
@Suite struct PNGDensityTests {
    @Test(arguments: [5669, 5670])
    func aPNGAt144DPIOnBothAxesIsARetinaScreenshot(_ pixelsPerMetre: UInt32) throws {
        let png = try RetinaFixture.png(width: 8, height: 6, density: (pixelsPerMetre, pixelsPerMetre))

        #expect(PNGDensity.isRetinaScreenshot(png))
    }

    @Test func aPNGAt72DPIIsNot() throws {
        #expect(!PNGDensity.isRetinaScreenshot(try RetinaFixture.png(width: 8, height: 6, density: (2835, 2835))))
    }

    @Test func aPNGWithNoDensityIsNot() throws {
        #expect(!PNGDensity.isRetinaScreenshot(try RetinaFixture.png(width: 8, height: 6, density: nil)))
    }

    @Test func aPNGWith144DPIOnOneAxisOnlyIsNot() throws {
        #expect(!PNGDensity.isRetinaScreenshot(try RetinaFixture.png(width: 8, height: 6, density: (5669, 2835))))
    }

    @Test func aDensityWithNoUnitIsNot() throws {
        let png = try RetinaFixture.png(width: 8, height: 6, density: (5669, 5669), unit: 0)

        #expect(!PNGDensity.isRetinaScreenshot(png))
    }

    @Test func aJPEGIsNot() {
        #expect(!PNGDensity.isRetinaScreenshot(Fixture.photoJPEG))
    }

    @Test func bytesCutShortAreNot() throws {
        let png = try RetinaFixture.png(width: 8, height: 6, density: (5669, 5669))

        for length in [0, 8, 20, 40] {
            #expect(!PNGDensity.isRetinaScreenshot(png.prefix(length)))
        }
    }

    /// A density chunk after the image data does not count: the PNG standard puts it before.
    @Test func aDensityAfterTheImageDataIsNot() throws {
        let png = try RetinaFixture.png(width: 8, height: 6, density: (5669, 5669), afterImageData: true)

        #expect(!PNGDensity.isRetinaScreenshot(png))
    }
}

/// Synthetic PNGs with a chosen `pHYs` chunk, as macOS writes into a screenshot (#120). No screen
/// is captured.
enum RetinaFixture {
    /// An opaque `width` × `height` PNG drawn and saved by ImageIO, its `pHYs` chunk replaced by
    /// one of `density` pixels per metre (x, y) in `unit` (1, the metre), or with none. A `noisy`
    /// one has gradients, tiles and seeded noise, so it takes real work to encode, as a screenshot
    /// does (#337).
    static func png(
        width: Int, height: Int, density: (UInt32, UInt32)?, unit: UInt8 = 1, afterImageData: Bool = false,
        noisy: Bool = false
    ) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        if noisy {
            let pixels = try #require(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
            var seed: UInt32 = 0x1234_5678
            for y in 0..<height {
                for x in 0..<width {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let at = (y * width + x) * 4
                    pixels[at] = UInt8(x * 255 / width) &+ UInt8(truncatingIfNeeded: seed >> 28)
                    pixels[at + 1] = UInt8(y * 255 / height)
                    pixels[at + 2] = UInt8(truncatingIfNeeded: (x / 64 + y / 64) * 37)
                }
            }
        } else {
            for x in 0..<width {
                context.setFillColor(CGColor(red: CGFloat(x % 256) / 255, green: 0.4, blue: CGFloat(x % 7) / 7, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 1, height: height))
            }
        }
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        let chunks = try Self.chunks(of: data as Data).filter { $0.type != "pHYs" }
        guard let density else { return Self.png(chunks) }
        var body = Data()
        for value in [density.0, density.1] { withUnsafeBytes(of: value.bigEndian) { body.append(contentsOf: $0) } }
        body.append(unit)
        let phys = (type: "pHYs", body: body)
        let index = afterImageData ? chunks.count - 1 : 1  // Before IEND, or right after IHDR.
        return Self.png(Array(chunks[..<index]) + [phys] + Array(chunks[index...]))
    }

    /// The density ImageIO reads from `png`, in dots per inch (x, y); nil when it reads none.
    static func dpi(of png: Data) -> (Double, Double)? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let x = properties[kCGImagePropertyDPIWidth] as? Double, let y = properties[kCGImagePropertyDPIHeight] as? Double
        else { return nil }
        return (x, y)
    }

    /// The pixel size ImageIO reads from `image`.
    static func size(of image: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    private static func chunks(of png: Data) throws -> [(type: String, body: Data)] {
        let bytes = [UInt8](png)
        var chunks: [(String, Data)] = []
        var at = 8
        while at + 12 <= bytes.count {
            let length = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            let type = String(decoding: bytes[at + 4..<at + 8], as: UTF8.self)
            try #require(at + 12 + length <= bytes.count)
            chunks.append((type, Data(bytes[at + 8..<at + 8 + length])))
            at += 12 + length
        }
        return chunks
    }

    private static func png(_ chunks: [(type: String, body: Data)]) -> Data {
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        for chunk in chunks {
            withUnsafeBytes(of: UInt32(chunk.body.count).bigEndian) { png.append(contentsOf: $0) }
            let typed = Data(chunk.type.utf8) + chunk.body
            png.append(typed)
            withUnsafeBytes(of: crc32(typed).bigEndian) { png.append(contentsOf: $0) }
        }
        return png
    }

    /// The PNG chunk CRC (ISO 3309), bit by bit.
    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }
}
