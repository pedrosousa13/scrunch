import Foundation
import ScrunchCore
import Testing

/// #104: while the user drags files Scrunch can shrink, shaking the pointer shows a drop zone near
/// it and Option shows it at the pointer; the menu bar icon highlights while such a drag is over
/// it.
@Suite struct DropZoneTests {
    @Test func anEligibleDragAloneShowsNothing() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        #expect(zone.placement == .hidden)
    }

    @Test func shakingAnEligibleDragShowsTheDropZoneNearThePointer() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.shaken()
        #expect(zone.placement == .nearPointer)
    }

    @Test func shakingAnIneligibleDragShowsNothing() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: false)
        zone.shaken()
        #expect(zone.placement == .hidden)
    }

    @Test func withTheSettingOffShakingShowsNothing() {
        var zone = DropZone(shakeToShow: false)
        zone.dragStarted(isEligible: true)
        zone.shaken()
        #expect(zone.placement == .hidden)
    }

    @Test func onlyAnEligibleDragWithTheSettingOnWatchesForAShake() {
        var on = DropZone(shakeToShow: true)
        #expect(!on.watchesForShake)
        on.dragStarted(isEligible: true)
        #expect(on.watchesForShake)
        on.dragStarted(isEligible: false)
        #expect(!on.watchesForShake)
        var off = DropZone(shakeToShow: false)
        off.dragStarted(isEligible: true)
        #expect(!off.watchesForShake)
    }

    @Test func onceShownTheDropZoneWatchesForNoMoreShakes() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.shaken()
        #expect(!zone.watchesForShake)
    }

    @Test func optionShowsTheDropZoneAtThePointer() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.optionTapped()
        #expect(zone.placement == .atPointer)
    }

    @Test func withTheSettingOffOptionStillShowsTheDropZone() {
        var zone = DropZone(shakeToShow: false)
        zone.dragStarted(isEligible: true)
        zone.optionTapped()
        #expect(zone.placement == .atPointer)
    }

    @Test func optionMovesAShakenDropZoneToThePointer() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.shaken()
        zone.optionTapped()
        #expect(zone.placement == .atPointer)
    }

    @Test func eachOptionTapBringsTheDropZoneToThePointer() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        let firstTapMoves = zone.optionTapped()
        // At the pointer already: a second tap moves it to where the pointer is now.
        let secondTapMoves = zone.optionTapped()
        #expect(firstTapMoves)
        #expect(secondTapMoves)
        #expect(zone.placement == .atPointer)
    }

    @Test func optionDuringAnIneligibleDragShowsNothing() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: false)
        let moves = zone.optionTapped()
        #expect(!moves)
        #expect(zone.placement == .hidden)
    }

    @Test func withOptionOffOptionShowsNothing() {
        var zone = DropZone(shakeToShow: true, optionShows: false)
        zone.dragStarted(isEligible: true)
        let moves = zone.optionTapped()
        #expect(!moves)
        #expect(zone.placement == .hidden)
    }

    @Test func withOptionOffOptionLeavesAShakenDropZoneWhereItIs() {
        var zone = DropZone(shakeToShow: true, optionShows: false)
        zone.dragStarted(isEligible: true)
        zone.shaken()
        let moves = zone.optionTapped()
        #expect(!moves)
        #expect(zone.placement == .nearPointer)
    }

    @Test func theDragEndingHidesTheDropZone() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.shaken()
        zone.dragEnded()
        #expect(zone.placement == .hidden)
        #expect(!zone.watchesForShake)
    }

    // The menu bar icon's highlight while an eligible drag is over it.

    @Test func anEligibleDragOverTheIconHighlightsIt() {
        var zone = DropZone(shakeToShow: true)
        #expect(!zone.isIconHighlighted)
        zone.dragEnteredIcon { true }
        #expect(zone.isIconHighlighted)
    }

    @Test func anIneligibleDragOverTheIconDoesNotHighlightIt() {
        var zone = DropZone(shakeToShow: true)
        zone.dragEnteredIcon { false }
        #expect(!zone.isIconHighlighted)
    }

    // The URLs are read on the main thread only when no off-main poll decided for the drag.

    @Test func aDragTheAppSawStartDoesNotReadItsURLsOverTheIcon() {
        for isEligible in [true, false] {
            var zone = DropZone(shakeToShow: true)
            zone.dragStarted(isEligible: isEligible)
            var didRead = false
            zone.dragEnteredIcon {
                didRead = true
                return !isEligible
            }
            #expect(!didRead)
            #expect(zone.isIconHighlighted == isEligible)
        }
    }

    @Test func aDragTheAppDidNotSeeStartReadsItsURLsOverTheIcon() {
        var zone = DropZone(shakeToShow: false, optionShows: false)
        var didRead = false
        zone.dragEnteredIcon {
            didRead = true
            return true
        }
        #expect(didRead)
        #expect(zone.isIconHighlighted)
    }

    @Test func aDragThatEndedLeavesNoEligibilityForTheNextOne() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: false)
        zone.dragEnded()
        zone.dragEnteredIcon { true }
        #expect(zone.isIconHighlighted)
    }

    // Watching presses for a drag at all.

    @Test func withNeitherTriggerOnNoDragIsWatched() {
        #expect(!DropZone(shakeToShow: false, optionShows: false).watchesDrags)
        #expect(DropZone(shakeToShow: true, optionShows: false).watchesDrags)
        #expect(DropZone(shakeToShow: false, optionShows: true).watchesDrags)
    }

    @Test func theDragLeavingTheIconClearsTheHighlight() {
        var zone = DropZone(shakeToShow: true)
        zone.dragEnteredIcon { true }
        zone.dragExitedIcon()
        #expect(!zone.isIconHighlighted)
    }

    @Test func theDragEndingOnTheIconClearsTheHighlight() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.dragEnteredIcon { true }
        zone.dragEnded()
        #expect(!zone.isIconHighlighted)
    }

    // The zone's hover state while a drag is over the shown zone.

    @Test func aDragOverTheShownZoneHoversIt() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.shaken()
        #expect(!zone.isHovered)
        zone.dragEnteredZone()
        #expect(zone.isHovered)
    }

    @Test func theDragLeavingTheZoneClearsTheHover() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.shaken()
        zone.dragEnteredZone()
        zone.dragExitedZone()
        #expect(!zone.isHovered)
    }

    @Test func aHiddenZoneIsNeverHovered() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.dragEnteredZone()
        #expect(!zone.isHovered)
    }

    @Test func theDragEndingClearsTheHover() {
        var zone = DropZone(shakeToShow: true)
        zone.dragStarted(isEligible: true)
        zone.optionTapped()
        zone.dragEnteredZone()
        zone.dragEnded()
        #expect(!zone.isHovered)
    }

    // MARK: ⌘ while dropping (#209)

    private static let folder = Data([1, 2, 3])

    @Test(arguments: [
        // Setting, ⌘ held, output folder, the caption.
        (ShrunkFileDestination.inPlace, false, folder, "Drop to shrink"),
        (.folder(bookmark: folder), false, folder, "Drop to shrink"),
        (.inPlace, true, folder, "Save to output folder"),
        (.folder(bookmark: folder), true, folder, "Shrink in place"),
        // No output folder: ⌘ changes nothing, and the caption does not change.
        (.inPlace, true, nil, "Drop to shrink"),
    ] as [(ShrunkFileDestination, Bool, Data?, String)])
    func withCommandTheCaptionShowsTheOtherDestination(
        setting: ShrunkFileDestination, commandHeld: Bool, outputFolder: Data?, caption: String
    ) {
        #expect(DropZone.caption(setting: setting, commandHeld: commandHeld, outputFolder: outputFolder) == caption)
    }
}
