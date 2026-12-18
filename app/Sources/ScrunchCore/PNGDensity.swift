import Foundation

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

    /// The big-endian 32-bit number `offset` bytes into `data`.
    private static func bigEndian(_ data: Data, at offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return data[start..<start + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }
}
