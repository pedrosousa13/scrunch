import Foundation
@testable import ScrunchCore
import Testing

/// The capsule's Crop menu (#118): each ratio keeps the largest centred part of the image with
/// that ratio.
@Suite struct CropTests {
    @Test func theMenuOffersFourRatios() {
        #expect(CropRatio.allCases.map(\.label) == ["16:9", "4:3", "1:1", "9:16"])
    }

    /// 60 pixels go from the top and from the bottom.
    @Test func a1920By1200ImageCroppedTo16By9Is1920By1080Centred() {
        let rect = CropRatio.wide.rect(in: PixelSize(width: 1920, height: 1200))

        #expect(rect == PixelRect(x: 0, y: 60, width: 1920, height: 1080))
    }

    /// 420 pixels go from the left and from the right.
    @Test func a1920By1080ImageCroppedTo1By1Is1080By1080Centred() {
        let rect = CropRatio.square.rect(in: PixelSize(width: 1920, height: 1080))

        #expect(rect == PixelRect(x: 420, y: 0, width: 1080, height: 1080))
    }

    @Test func anImageThatHasTheRatioAlreadyIsNotCropped() {
        #expect(CropRatio.wide.rect(in: PixelSize(width: 1920, height: 1080)) == nil)
    }

    @Test func a9By16CropOfALandscapeImageKeepsItsFullHeight() {
        let rect = CropRatio.tall.rect(in: PixelSize(width: 1920, height: 1080))

        // 1080 × 9 / 16 = 607.5, rounded to 608.
        #expect(rect == PixelRect(x: 656, y: 0, width: 608, height: 1080))
    }
}
