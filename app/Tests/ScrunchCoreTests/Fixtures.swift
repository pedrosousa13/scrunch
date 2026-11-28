import Foundation

enum Fixture {
    /// 64x64 RGBA PNG stored with no deflate compression.
    static let compressible = load("compressible")
    /// 67-byte 1x1 grayscale PNG that cannot get smaller.
    static let minimal = load("minimal")

    private static func load(_ name: String) -> Data {
        let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Fixtures")!
        return try! Data(contentsOf: url)
    }
}
