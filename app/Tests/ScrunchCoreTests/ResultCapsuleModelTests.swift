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
