import Foundation

/// A JPEG's density, in its JFIF `APP0` segment (#120). Only the segment headers are touched:
/// the image data is never decoded.
enum JPEGDensity {
    /// `jpeg` with a JFIF segment saying 72 dpi on both axes: a halved Retina screenshot (#120)
    /// shows at the same size in points. A JFIF segment right after the start of the image has
    /// its density set; with none, one is put there, as the engine writes none. As it is when it
    /// is not a JPEG.
    static func atStandardDensity(_ jpeg: Data) -> Data {
        guard jpeg.starts(with: [0xFF, 0xD8]) else { return jpeg }
        var result = jpeg
        let start = jpeg.startIndex
        // FF E0, the length, "JFIF\0", the version: the units and the density come next.
        let identifier = Array("JFIF".utf8) + [0x00]
        let density: [UInt8] = [0x01, 0x00, 0x48, 0x00, 0x48]
        if jpeg.count >= 18, jpeg[start + 2..<start + 4].elementsEqual([0xFF, 0xE0]),
           jpeg[start + 6..<start + 11].elementsEqual(identifier) {
            result.replaceSubrange(start + 13..<start + 18, with: density)
        } else {
            // No thumbnail: 16 bytes long, version 1.1.
            let segment = [0xFF, 0xE0, 0x00, 0x10] + identifier + [0x01, 0x01] + density + [0x00, 0x00]
            result.insert(contentsOf: segment, at: start + 2)
        }
        return result
    }
}
