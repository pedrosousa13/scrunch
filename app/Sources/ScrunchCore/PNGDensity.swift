import Foundation
import ScrunchDecoderProtocol

/// A PNG's density, from its `pHYs` chunk (#120). Read from the chunk headers only: the image
/// data is never decoded, so this is safe on a clipboard image in the app process.
public enum PNGDensity {
    /// What macOS writes into a Retina screenshot: 144 dpi, as pixels per metre, rounded either
    /// way.
    static let retinaPixelsPerMetre: Set<UInt32> = [5669, 5670]

    /// Whether `data` is a 2x screenshot: a PNG whose `pHYs` chunk, before the image data, says
    /// 144 dpi on both axes, in metres. Any other image, or bytes that are not a whole PNG
    /// header, is not.
    public static func isRetinaScreenshot(_ data: Data) -> Bool {
        guard let phys = chunk("pHYs", in: data), phys.count == 9 else { return false }
        let x = bigEndian(phys, at: 0), y = bigEndian(phys, at: 4)
        return phys[phys.startIndex + 8] == 1 && x == y && retinaPixelsPerMetre.contains(x)
    }

    /// The width and height in `data`'s header, its first chunk; nil when it is not a PNG.
    static func pixelSize(of data: Data) -> PixelSize? {
        guard let header = chunk("IHDR", in: data), header.startIndex == data.startIndex + 16, header.count == 13
        else { return nil }
        let width = Int(bigEndian(data, at: 16)), height = Int(bigEndian(data, at: 20))
        guard width > 0, height > 0 else { return nil }
        return PixelSize(width: width, height: height)
    }

    /// `png` with its `pHYs` chunk saying 72 dpi on both axes, its CRC made again: a halved Retina
    /// screenshot (#120) shows at the same size in points. As it is when it has no `pHYs` chunk.
    static func atStandardDensity(_ png: Data) -> Data {
        guard let body = chunk("pHYs", in: png), body.count == 9 else { return png }
        var standard = Data()
        for _ in 0..<2 { withUnsafeBytes(of: UInt32(2835).bigEndian) { standard.append(contentsOf: $0) } }
        standard.append(1)
        var result = png
        result.replaceSubrange(body.startIndex..<body.endIndex, with: standard)
        let crc = crc32(Data("pHYs".utf8) + standard)
        result.replaceSubrange(body.endIndex..<body.endIndex + 4, with: withUnsafeBytes(of: crc.bigEndian) { Data($0) })
        return result
    }

    private static let signature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    /// The body of the first chunk of `type` before the image data; nil when there is none, or
    /// the chunks before it do not fit in `data`.
    private static func chunk(_ type: String, in data: Data) -> Data? {
        guard data.starts(with: signature) else { return nil }
        let wanted = Data(type.utf8)
        var at = data.startIndex + signature.count
        while data.endIndex - at >= 12 {
            let length = Int(bigEndian(data, at: at - data.startIndex))
            let name = data[at + 4..<at + 8]
            guard length <= data.endIndex - at - 12 else { return nil }
            if name == wanted { return data[at + 8..<at + 8 + length] }
            if name == Data("IDAT".utf8) { return nil }
            at += 12 + length
        }
        return nil
    }

    /// The PNG chunk CRC (ISO 3309) of `data`, bit by bit: only short chunks are written here.
    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }

    /// The big-endian 32-bit number `offset` bytes into `data`.
    private static func bigEndian(_ data: Data, at offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return data[start..<start + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }
}
