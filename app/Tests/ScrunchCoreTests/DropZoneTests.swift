import ScrunchCore
import Testing

/// #104: while the user drags files, a drop zone shows near the pointer, and the menu bar icon
/// highlights while a file drag is over it.
@Suite struct DropZoneTests {
    @Test func aFileDragShowsTheDropZoneNearThePointer() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragStarted(carriesFiles: true)
        #expect(zone.placement == .nearPointer)
    }

    @Test func aDragWithNoFilesShowsNothing() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragStarted(carriesFiles: false)
        #expect(zone.placement == .hidden)
    }

    @Test func withTheSettingOffNothingShowsUntilOptionIsTapped() {
        var zone = DropZone(showsWhileDragging: false)
        zone.dragStarted(carriesFiles: true)
        #expect(zone.placement == .hidden)
        zone.optionTapped()
        #expect(zone.placement == .atPointer)
    }

    @Test func withTheSettingOnOptionMovesTheDropZoneToThePointer() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragStarted(carriesFiles: true)
        zone.optionTapped()
        #expect(zone.placement == .atPointer)
    }

    @Test func eachOptionTapBringsTheDropZoneToThePointer() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragStarted(carriesFiles: true)
        let firstTapMoves = zone.optionTapped()
        // At the pointer already: a second tap moves it to where the pointer is now.
        let secondTapMoves = zone.optionTapped()
        #expect(firstTapMoves)
        #expect(secondTapMoves)
        #expect(zone.placement == .atPointer)
    }

    @Test func optionDuringADragWithNoFilesDoesNotMoveTheDropZone() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragStarted(carriesFiles: false)
        let moves = zone.optionTapped()
        #expect(!moves)
    }

    @Test func optionDuringADragWithNoFilesShowsNothing() {
        var zone = DropZone(showsWhileDragging: false)
        zone.dragStarted(carriesFiles: false)
        zone.optionTapped()
        #expect(zone.placement == .hidden)
    }

    @Test func theDragEndingHidesTheDropZone() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragStarted(carriesFiles: true)
        zone.optionTapped()
        zone.dragEnded()
        #expect(zone.placement == .hidden)
    }

    // The menu bar icon's highlight while a file drag is over it.

    @Test func aFileDragOverTheIconHighlightsIt() {
        var zone = DropZone(showsWhileDragging: true)
        #expect(!zone.isIconHighlighted)
        zone.dragEnteredIcon(carriesFiles: true)
        #expect(zone.isIconHighlighted)
    }

    @Test func aDragWithNoFilesOverTheIconDoesNotHighlightIt() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragEnteredIcon(carriesFiles: false)
        #expect(!zone.isIconHighlighted)
    }

    @Test func theDragLeavingTheIconClearsTheHighlight() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragEnteredIcon(carriesFiles: true)
        zone.dragExitedIcon()
        #expect(!zone.isIconHighlighted)
    }

    @Test func theDragEndingOnTheIconClearsTheHighlight() {
        var zone = DropZone(showsWhileDragging: true)
        zone.dragStarted(carriesFiles: true)
        zone.dragEnteredIcon(carriesFiles: true)
        zone.dragEnded()
        #expect(!zone.isIconHighlighted)
    }
}
