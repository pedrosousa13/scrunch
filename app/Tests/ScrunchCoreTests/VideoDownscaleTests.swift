import Foundation
@testable import ScrunchCore
import Testing

/// The size a video result comes out at after the minus button and Crop (#129): the steps and
/// ratios of an image's (`DownscaleSteps`, `CropRatio`), with even sides, as the encoder needs.
@Suite struct VideoSizeTests {
    private let hd = PixelSize(width: 1920, height: 1080)

    @Test func oneStepOf1920By1080Is1440By810() {
        #expect(hd.videoSize(croppedTo: nil, percent: 75) == PixelSize(width: 1440, height: 810))
    }

    @Test func twoStepsOf1920By1080Are960By540() throws {
        var steps = DownscaleSteps()
        steps.press()
        let next = steps.press()
        let percent = try #require(next)

        #expect(hd.videoSize(croppedTo: nil, percent: percent) == PixelSize(width: 960, height: 540))
    }

    @Test func aSquareCropOf1920By1080Is1080By1080() {
        #expect(hd.videoSize(croppedTo: CropRatio.square.rect(in: hd), percent: 100) == PixelSize(width: 1080, height: 1080))
    }

    /// A crop after a step keeps the step's share: 75% of 1080.
    @Test func aSquareCropAtOneStepIs810By810() {
        #expect(hd.videoSize(croppedTo: CropRatio.square.rect(in: hd), percent: 75) == PixelSize(width: 810, height: 810))
    }

    /// 1000 × 500 at 75% is 750 × 375: 375 goes down to 374.
    @Test func anOddSideRoundsDownToEven() {
        #expect(PixelSize(width: 1000, height: 500).videoSize(croppedTo: nil, percent: 75) == PixelSize(width: 750, height: 374))
    }

    /// A 9:16 crop of 1920 × 1080 is 608 × 1080; at 10%, 60.8 × 108 is 60 × 108.
    @Test func aCropAtTheLastStepIsEven() {
        let size = hd.videoSize(croppedTo: CropRatio.tall.rect(in: hd), percent: 10)

        #expect(size == PixelSize(width: 60, height: 108))
    }

    @Test func aTinyVideoKeepsTwoPixelsASide() {
        #expect(PixelSize(width: 10, height: 6).videoSize(croppedTo: nil, percent: 10) == PixelSize(width: 2, height: 2))
    }
}
