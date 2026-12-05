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
}
