import Foundation

enum Fixture {
    /// 64x64 RGBA PNG stored with no deflate compression.
    static let compressible = load("compressible")
    /// 67-byte 1x1 grayscale PNG that cannot get smaller.
    static let minimal = load("minimal")
    /// 256x192 JPEG saved at quality 100, with EXIF: shrinks at every lossy preset.
    static let photoJPEG = load("photo", "jpg")

    private static func load(_ name: String, _ ext: String = "png") -> Data {
        let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")!
        return try! Data(contentsOf: url)
    }
}
