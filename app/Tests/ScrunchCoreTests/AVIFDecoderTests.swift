import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchDecoderService
import Testing

/// AVIF input (#163) in the decoder helper: decoded with ImageIO there, and only there, and
/// encoded again by the engine's AVIF encoder (ravif).
@Suite struct AVIFDecoderTests {
    let heic = HEICDecoderTests()

    func decode(_ image: Data) async -> (rgba: [UInt8], width: Int, height: Int, error: String?) {
        await heic.decode(image)
    }

    @Test func anAVIFDecodesToItsStoredSizeAndColors() async throws {
        let decoded = await decode(Fixture.photoAVIF)

        #expect(decoded.error == nil)
        // The stored pixels, not turned by the orientation, as for PNG and JPEG.
        #expect((decoded.width, decoded.height) == (256, 192))
        #expect(decoded.rgba.count == 256 * 192 * 4)
        // In the image's own color space, Display P3: the HEIC's squares, kept losslessly.
        #expect(HEICDecoderTests.near(HEICDecoderTests.pixel(decoded.rgba, width: 256, 8, 8), [191, 64, 64, 255]))
        #expect(HEICDecoderTests.near(HEICDecoderTests.pixel(decoded.rgba, width: 256, 247, 8), [64, 64, 191, 255]))
        let source = await decode(Fixture.photoHEIC)
        // At most 1: the HEIC's own decode rounds by 1 on some macOS versions (CI).
        #expect(HEICDecoderTests.largestDifference(source.rgba, decoded.rgba) <= 1)
    }
}
