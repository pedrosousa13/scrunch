import Foundation

/// History and Recent thumbnails: small RGBA images made from pixels the decoder helper
/// returned, so the app never parses clipboard bytes itself.
enum Thumbnail {
    /// Recent and History rows show a 34 × 25 pt thumbnail; this is its size at 2x.
    static let width = 68
    static let height = 50

    /// Scales `image` down to fit within `width` × `height`, keeping its aspect ratio, by
    /// averaging each block of source pixels, the color weighted by alpha so transparent pixels
    /// add no dark fringe. A smaller image stays as it is. Nil for invalid pixels.
    static func make(from image: DecodedImage) -> DecodedImage? {
        guard image.isValid else { return nil }
        let scale = min(1, min(Double(width) / Double(image.width), Double(height) / Double(image.height)))
        let target = (width: max(1, Int((Double(image.width) * scale).rounded())),
                      height: max(1, Int((Double(image.height) * scale).rounded())))
        if target == (image.width, image.height) { return image }
        var out = [UInt8](repeating: 0, count: target.width * target.height * 4)
        image.rgba.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            for ty in 0..<target.height {
                let y0 = ty * image.height / target.height
                let y1 = max(y0 + 1, (ty + 1) * image.height / target.height)
                for tx in 0..<target.width {
                    let x0 = tx * image.width / target.width
                    let x1 = max(x0 + 1, (tx + 1) * image.width / target.width)
                    var sum = (0, 0, 0, 0)
                    for y in y0..<y1 {
                        var index = (y * image.width + x0) * 4
                        for _ in x0..<x1 {
                            let alpha = Int(source[index + 3])
                            sum.0 += Int(source[index]) * alpha
                            sum.1 += Int(source[index + 1]) * alpha
                            sum.2 += Int(source[index + 2]) * alpha
                            sum.3 += alpha
                            index += 4
                        }
                    }
                    let count = (y1 - y0) * (x1 - x0)
                    let at = (ty * target.width + tx) * 4
                    if sum.3 > 0 {
                        out[at] = UInt8(sum.0 / sum.3)
                        out[at + 1] = UInt8(sum.1 / sum.3)
                        out[at + 2] = UInt8(sum.2 / sum.3)
                    }
                    out[at + 3] = UInt8(sum.3 / count)
                }
            }
        }
        return DecodedImage(width: target.width, height: target.height, rgba: Data(out))
    }

    /// The file form: width and height as little-endian UInt32, then the pixels.
    static func encode(_ image: DecodedImage) -> Data {
        var data = Data()
        withUnsafeBytes(of: UInt32(image.width).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(image.height).littleEndian) { data.append(contentsOf: $0) }
        return data + image.rgba
    }

    /// Reads a file `encode` wrote; nil when it does not hold whole pixels.
    static func decode(_ data: Data) -> DecodedImage? {
        guard data.count >= 8 else { return nil }
        let bytes = [UInt8](data.prefix(8))
        let width = Int(UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
        let height = Int(UInt32(bytes[4]) | UInt32(bytes[5]) << 8 | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 24)
        let image = DecodedImage(width: width, height: height, rgba: Data(data.dropFirst(8)))
        return image.isValid ? image : nil
    }
}
