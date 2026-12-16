import ScrunchCore
import Testing

/// Shrinking, then the result (#64): docs/design/README.md, "Result capsule".
@MainActor
@Suite struct ResultCapsuleModelTests {
    private let clock = TestClock()
    private let shrunk = ClipboardOutcome.replaced(before: 2_400_000, after: 380_000)

    @Test func aRunUnderTheDelayShowsOnlyItsResult() async {
        let (model, changes) = makeModel()

        model.runStarted()
        await clock.untilSomethingSleeps()
        clock.advance(by: .milliseconds(149))
        model.show(shrunk)
        model.runEnded()
        clock.advance(by: .seconds(1))
        await settle()

        #expect(changes.contents == [ResultCapsule(shrunk)])
        #expect(model.shown?.content == ResultCapsule(shrunk))
    }

    @Test func aRunOverTheDelayShowsShrinkingThenItsResultInTheSameCapsule() async throws {
        let (model, changes) = makeModel()

        model.runStarted()
        await clock.untilSomethingSleeps()
        clock.advance(by: ResultCapsuleModel.shrinkingDelay)
        await until { model.shown != nil }
        let shrinking = try #require(model.shown)
        #expect(shrinking.content == .shrinking)

        model.show(shrunk)
        model.runEnded()

        #expect(model.shown?.id == shrinking.id)
        #expect(model.shown?.content == ResultCapsule(shrunk))
        #expect(model.shown?.outcome == shrunk)
        #expect(changes.contents == [.shrinking, ResultCapsule(shrunk)])
        #expect(Set(changes.ids).count == 1, "the result drops no second capsule")
    }

    @Test func aCancelledRunTakesShrinkingAway() async {
        let (model, _) = makeModel()
        await showShrinking(model)

        model.runEnded()

        #expect(model.shown == nil)
    }

    @Test func aQuietSkipTakesShrinkingAway() async {
        let (model, _) = makeModel()
        await showShrinking(model)

        model.show(.skipped(.optimizedByScrunch))
        #expect(model.shown == nil)
        model.runEnded()
        #expect(model.shown == nil)
    }

    @Test func aCancelledFastRunShowsNothingLater() async {
        let (model, changes) = makeModel()

        model.runStarted()
        await clock.untilSomethingSleeps()
        model.runEnded()
        clock.advance(by: .seconds(1))
        await settle()

        #expect(changes.contents.isEmpty)
    }

    @Test func withTheSettingOffNoCapsuleShows() async {
        let (model, changes) = makeModel(isEnabled: false)

        model.runStarted()
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(1))
        await settle()
        model.show(shrunk)
        model.runEnded()

        #expect(model.shown == nil)
        #expect(changes.contents.isEmpty)
    }

    /// Each run is its own capsule: the next run's result drops again.
    @Test func eachRunDropsItsOwnCapsule() {
        let (model, changes) = makeModel()

        model.runStarted()
        model.show(shrunk)
        model.runEnded()
        model.runStarted()
        model.show(.unchanged(size: 512_000, reason: .alreadyOptimal))
        model.runEnded()

        #expect(Set(changes.ids).count == 2)
    }

    /// An earlier result's 2 s timer ends during the next run: Shrinking stays, and the result
    /// still takes its place with no second drop.
    @Test func dismissingLeavesShrinkingUntilTheRunEnds() async throws {
        let (model, changes) = makeModel()
        await showShrinking(model)
        let shrinking = try #require(model.shown)

        model.dismiss()
        #expect(model.shown == shrinking)

        model.show(shrunk)
        model.runEnded()
        #expect(model.shown?.id == shrinking.id)
        #expect(model.shown?.content == ResultCapsule(shrunk))
        #expect(Set(changes.ids).count == 1)
    }

    @Test func dismissingTakesTheCapsuleAway() {
        let (model, _) = makeModel()
        model.runStarted()
        model.show(shrunk)

        model.dismiss()

        #expect(model.shown == nil)
    }

    /// Restore Original (#79) shows its confirmation in a capsule of its own, with no run.
    @Test func aRestoreShowsItsCapsule() {
        let (model, changes) = makeModel()

        model.show(.restored)

        #expect(model.shown?.content == .restored)
        #expect(model.shown?.outcome == nil)
        #expect(changes.contents == [.restored])
    }

    /// A restore is the user's own action (#87): its capsule shows with "Show result capsule" off,
    /// which covers only shrink results.
    @Test(arguments: [ResultCapsule.restored, .originalMissing])
    func withTheCapsuleOffARestoreStillShows(_ content: ResultCapsule) {
        let (model, changes) = makeModel(isEnabled: false)

        model.show(content)

        #expect(model.shown?.content == content)
        #expect(changes.contents == [content])
    }

    /// The clipboard changed while a restore wrote (#79): no capsule, with the setting on or off.
    @Test(arguments: [true, false])
    func aRestoreThatFoundTheClipboardChangedShowsNothing(isEnabled: Bool) {
        let (model, changes) = makeModel(isEnabled: isEnabled)

        if let content = ResultCapsule(HistoryStore.RestoreResult.clipboardChanged) { model.show(content) }

        #expect(model.shown == nil)
        #expect(changes.contents.isEmpty)
    }

    /// A press of the minus button (#116) changes the result where it is: the same capsule, which
    /// does not drop again, and a change on which the presenter starts the capsule's time again.
    @Test func aDownscaleChangesTheResultInTheSameCapsule() throws {
        let (model, changes) = makeModel()
        model.show(shrunk)
        let shown = try #require(model.shown)
        let downscaled = ResultCapsule.shrunk(before: "2.4 MB", after: "120 KB", change: "−95%", dimensions: PixelSize(width: 1512, height: 982))

        model.replace(downscaled)

        #expect(model.shown?.id == shown.id)
        #expect(model.shown?.content == downscaled)
        #expect(model.shown?.outcome == shrunk)
        #expect(changes.contents == [ResultCapsule(shrunk), downscaled])
    }

    /// A downscale that ends after the capsule went away, or while Shrinking shows, shows nothing.
    @Test func aDownscaleWithNoResultShownShowsNothing() async {
        let (model, changes) = makeModel()
        let downscaled = ResultCapsule.shrunk(before: "2.4 MB", after: "120 KB", change: "−95%", dimensions: PixelSize(width: 1512, height: 982))

        model.replace(downscaled)
        #expect(model.shown == nil)
        await showShrinking(model)
        model.replace(downscaled)

        #expect(model.shown?.content == .shrinking)
        #expect(changes.contents == [.shrinking])
    }

    @Test func voiceOverReadsShrinking() {
        #expect(ResultCapsule.shrinking.accessibilityLabel == "Shrinking…")
    }

    /// Shrinking has a Cancel button (#172), so it is as tall as Shrunk, with its padding.
    @Test func shrinkingHasCancelAndShrunksForm() {
        #expect(ResultCapsule.shrinking.hasButtons)
        #expect(!ResultCapsule.shrinking.isCompact)
    }

    // MARK: - Fit under (#121)

    /// The sizes the control offers, in `FileSize`'s units: 1 MB is 1,000,000 bytes.
    @Test func fitUnderOffersOneEightTenAndTwentyFiveMegabytes() {
        #expect(ResultCapsule.fitUnderLimits == [1_000_000, 8_000_000, 10_000_000, 25_000_000])
        #expect(ResultCapsule.fitUnderLimits.map(FileSize.string) == ["1 MB", "8 MB", "10 MB", "25 MB"])
    }

    /// The fitted result takes Shrinking's place, as a run's result does.
    @Test func aFittedResultTakesShrinkingsPlaceWithItsSizesAndTheLimit() async throws {
        let (model, changes) = makeModel()
        await showShrinking(model)
        let shrinking = try #require(model.shown)

        model.show(FitResult.fitted(before: 2_400_000, after: 950_000, limit: 1_000_000, downscaled: false))
        model.runEnded()

        let content = ResultCapsule.fitted(before: "2.4 MB", after: "950 KB", change: "−60%", limit: "1 MB", downscaled: false)
        #expect(model.shown?.content == content)
        #expect(model.shown?.id == shrinking.id)
        #expect(Set(changes.ids).count == 1)
        #expect(content.hasButtons && !content.isCompact)
        #expect(content.fitNote == "under 1 MB")
        #expect(content.accessibilityLabel == "Fit under 1 MB: shrunk from 2.4 megabytes to 950 kilobytes, 60 percent smaller")
    }

    /// A video's press of the minus button runs as a run (#129): its new size and pixel size take
    /// Shrinking's place; nothing written takes Shrinking away.
    @Test func aVideoStepTakesShrinkingsPlace() async throws {
        let (model, _) = makeModel()
        await showShrinking(model)
        let shrinking = try #require(model.shown)

        model.show(ResultDownscaler.Pressed(originalSize: 10_000_000, size: 4_000_000, width: 1440, height: 810, canDownscale: true))
        model.runEnded()

        #expect(model.shown?.content == .shrunk(
            before: "10 MB", after: "4 MB", change: "−60%", formats: nil, dimensions: PixelSize(width: 1440, height: 810)
        ))
        #expect(model.shown?.id == shrinking.id)

        await showShrinking(model)
        model.show(ResultDownscaler.Pressed?.none)
        model.runEnded()

        #expect(model.shown == nil)
    }

    /// A video's press of the minus button or a number key that wrote nothing (#129), as one that
    /// failed or was cancelled before Shrinking showed, leaves the minus button as it was, as a
    /// crop does (#118). An image's press that wrote nothing had no step left: the button is off.
    @Test func aPressThatWroteNothingLeavesAVideosMinusButtonAsItWas() {
        let more = ResultDownscaler.Pressed(originalSize: 10_000, size: 4_000, width: 1440, height: 810, canDownscale: true)
        let last = ResultDownscaler.Pressed(originalSize: 10_000, size: 400, width: 192, height: 108, canDownscale: false)

        #expect(MinusButtonState.after(nil, from: .ready, keepsOnNothing: true) == .ready)
        #expect(MinusButtonState.after(nil, from: .ready, keepsOnNothing: false) == .done)
        #expect(MinusButtonState.after(more, from: .ready, keepsOnNothing: true) == .ready)
        #expect(MinusButtonState.after(last, from: .ready, keepsOnNothing: true) == .done)
        #expect(MinusButtonState.after(last, from: .ready, keepsOnNothing: false) == .done)
    }

    @Test func aDownscaledResultSaysSo() {
        let content = ResultCapsule(FitResult.fitted(before: 30_000_000, after: 900_000, limit: 1_000_000, downscaled: true))

        #expect(content?.fitNote == "under 1 MB, downscaled")
        #expect(content?.accessibilityLabel == "Fit under 1 MB: shrunk from 30 megabytes to 900 kilobytes, 97 percent smaller, downscaled")
    }

    @Test func aResultAlreadyUnderTheLimitSaysSo() {
        let (model, _) = makeModel()

        model.show(FitResult.alreadyUnder(limit: 8_000_000))

        #expect(model.shown?.content == .alreadyUnder(limit: "8 MB"))
        #expect(model.shown?.content.accessibilityLabel == "Already under 8 MB")
        #expect(model.shown?.content.isCompact == true)
        #expect(model.shown?.content.hasButtons == false)
    }

    /// The unreachable case: the capsule says it could not fit, and the result stays.
    @Test func aLimitNothingReachesSaysItCouldNotFit() {
        let (model, _) = makeModel()

        model.show(FitResult.doesNotFit(limit: 1_000_000))

        #expect(model.shown?.content == .doesNotFit(limit: "1 MB"))
        #expect(model.shown?.content.accessibilityLabel == "Could not fit under 1 MB")
        #expect(model.shown?.content.isCompact == true)
        #expect(model.shown?.content.hasButtons == false)
    }

    /// Nothing fitted and nothing changed (a new copy, a helper failure): Shrinking goes, and no
    /// capsule says anything.
    @Test func nothingFittedShowsNothing() async {
        let (model, _) = makeModel()
        await showShrinking(model)

        model.show(FitResult.notFitted)

        #expect(model.shown == nil)
    }

    /// After a fitted result the capsule offers Fit under again, for another size; after Already
    /// under or Could not fit it does not. Nothing fitted leaves the capsule's minus button and
    /// Fit under as they were: nil.
    @Test func fitUnderIsOfferedAgainOnlyAfterAFittedResult() {
        #expect(FitResult.fitted(before: 2_400_000, after: 950_000, limit: 1_000_000, downscaled: false).offersFitUnderAgain == true)
        #expect(FitResult.alreadyUnder(limit: 8_000_000).offersFitUnderAgain == false)
        #expect(FitResult.doesNotFit(limit: 1_000_000).offersFitUnderAgain == false)
        #expect(FitResult.notFitted.offersFitUnderAgain == nil)
    }

    // MARK: - Convert (#122)

    /// The menu lists WebP, AVIF, JPEG and PNG, in that order, never the result's own format.
    @Test func convertListsTheOtherFormatsNeverTheResultsOwn() {
        #expect(ResultCapsule.convertFormats(from: .png) == [.webp, .avif, .jpeg])
        #expect(ResultCapsule.convertFormats(from: .jpeg) == [.webp, .avif, .png])
        #expect(ResultCapsule.convertFormats(from: .webp) == [.avif, .jpeg, .png])
        #expect(ResultCapsule.convertFormats(from: .avif) == [.webp, .jpeg, .png])
        #expect(ResultCapsule.convertFormats(from: .heic) == [.webp, .avif, .jpeg, .png])
    }

    /// The converted result takes Shrinking's place, as Fit under's does, with the new size and
    /// both formats.
    @Test func aConvertedResultTakesShrinkingsPlaceWithItsSizesAndFormats() async throws {
        let (model, changes) = makeModel()
        await showShrinking(model)
        let shrinking = try #require(model.shown)

        model.show(ConvertResult.converted(before: 2_400_000, after: 600_000, from: .png, to: .webp, dimensions: nil))
        model.runEnded()

        let content = ResultCapsule.shrunk(before: "2.4 MB", after: "600 KB", change: "−75%", formats: FormatChange(from: .png, to: .webp))
        #expect(model.shown?.content == content)
        #expect(model.shown?.id == shrinking.id)
        #expect(Set(changes.ids).count == 1)
        #expect(content.accessibilityLabel == "Shrunk from 2.4 megabytes to 600 kilobytes, 75 percent smaller, PNG to WebP")
    }

    /// A PNG of a JPEG is often larger: the capsule says how much.
    @Test func aConvertedResultLargerThanItsOriginalSaysHowMuchLarger() {
        let content = ResultCapsule(ConvertResult.converted(before: 200_000, after: 300_000, from: .jpeg, to: .png, dimensions: nil))

        #expect(content == .shrunk(before: "200 KB", after: "300 KB", change: "+50%", formats: FormatChange(from: .jpeg, to: .png)))
        #expect(content?.accessibilityLabel == "Changed from 200 kilobytes to 300 kilobytes, 50 percent larger, JPEG to PNG")
    }

    /// Back in the original's format, no formats show; after a press, the pixel size does.
    @Test func aResultConvertedBackToItsOriginalsFormatShowsNoFormats() {
        let content = ResultCapsule(ConvertResult.converted(
            before: 2_400_000, after: 600_000, from: .png, to: .png, dimensions: PixelSize(width: 1512, height: 982)
        ))

        #expect(content == .shrunk(
            before: "2.4 MB", after: "600 KB", change: "−75%", dimensions: PixelSize(width: 1512, height: 982)
        ))
    }

    /// A conversion the format cannot take, or that failed, says it skipped, quietly; nothing
    /// converted takes Shrinking away and says nothing.
    @Test func aConversionThatDidNotHappenSaysItSkipped() async {
        #expect(ResultCapsule(ConvertResult.unchanged(.hdr)) == .skipped(reason: "HDR image"))
        #expect(ResultCapsule(ConvertResult.unchanged(.animated)) == .skipped(reason: "animated image"))
        #expect(ResultCapsule(ConvertResult.refused(.hasTransparency)) == .skipped(reason: "has transparency"))
        #expect(ResultCapsule(ConvertResult.refused(.lossyFormatAtLossless)) == .skipped(reason: "lossy format at Lossless"))
        #expect(ResultCapsule(ConvertResult.failed) == .skipped(reason: "could not convert"))
        #expect(ResultCapsule(ConvertResult.notConverted) == nil)

        let (model, _) = makeModel()
        await showShrinking(model)
        model.show(ConvertResult.notConverted)
        #expect(model.shown == nil)
    }

    /// After a conversion the capsule offers Convert to the other formats, and Fit under for the
    /// formats the engine fits: PNG and JPEG, and WebP and AVIF from a PNG or a JPEG (#246).
    /// Nothing converted: nil, so the capsule keeps its controls; any other result: no controls,
    /// as after Could not fit.
    @Test func afterAConversionConvertListsTheOtherFormatsAndFitUnderForTheFormatsTheEngineFits() {
        func converted(from original: ImageType = .png, to format: ImageType) -> ConvertResult {
            .converted(before: 2_400_000, after: 600_000, from: original, to: format, dimensions: nil)
        }

        #expect(converted(to: .webp).convertedFormat == .webp)
        #expect(converted(to: .webp).offersFitUnder == true)
        #expect(converted(to: .avif).offersFitUnder == true)
        #expect(converted(from: .jpeg, to: .avif).offersFitUnder == true)
        #expect(converted(to: .jpeg).offersFitUnder == true)
        #expect(converted(to: .png).offersFitUnder == true)
        // The engine takes no HEIC: it fits a HEIC's result only in PNG or JPEG, as before.
        #expect(converted(from: .heic, to: .webp).offersFitUnder == false)
        #expect(converted(from: .heic, to: .png).offersFitUnder == true)
        #expect(ConvertResult.failed.convertedFormat == nil)
        #expect(ConvertResult.failed.offersFitUnder == false)
        #expect(ConvertResult.notConverted.offersFitUnder == nil)
    }

    // MARK: - Helpers

    private final class Changes {
        var all: [ResultCapsuleModel.Shown?] = []
        var contents: [ResultCapsule] { all.compactMap { $0?.content } }
        var ids: [Int] { all.compactMap { $0?.id } }
    }

    private func makeModel(isEnabled: Bool = true) -> (ResultCapsuleModel, Changes) {
        let model = ResultCapsuleModel(clock: clock, isEnabled: { isEnabled })
        let changes = Changes()
        model.onChange = { changes.all.append($0) }
        return (model, changes)
    }

    private func showShrinking(_ model: ResultCapsuleModel) async {
        model.runStarted()
        await clock.untilSomethingSleeps()
        clock.advance(by: ResultCapsuleModel.shrinkingDelay)
        await until { model.shown?.content == .shrinking }
        #expect(model.shown?.content == .shrinking)
    }

    /// Waits until `condition` holds, or gives up after many turns of the main actor.
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
    }

    /// Lets every woken task run.
    private func settle() async {
        for _ in 0..<100 { await Task.yield() }
    }
}
