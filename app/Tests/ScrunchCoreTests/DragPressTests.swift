import ScrunchCore
import Testing

/// #104: the drop zone finds a drag by polling the drag pasteboard during a mouse press. Each
/// press polls from its first drag event until a drag starts in it or the press ends.
@Suite struct DragPressTests {
    @Test func thePressFirstDragEventStartsAPoll() {
        var press = DragPress()
        press.buttonChanged()
        let poll = press.dragged()
        #expect(poll != nil)
    }

    @Test func laterDragEventsOfAPolledPressStartNoOtherPoll() {
        var press = DragPress()
        press.buttonChanged()
        _ = press.dragged()
        let another = press.dragged()
        #expect(another == nil)
    }

    @Test func aDragStartedInThePressStopsItsPolls() {
        var press = DragPress()
        press.buttonChanged()
        let poll = press.dragged()!
        let isCurrent = press.pollEnded(poll, dragStarted: true)
        #expect(isCurrent)
        let another = press.dragged()
        #expect(another == nil)
    }

    @Test func aPollThatSawNoDragLetsThePressPollAgain() {
        var press = DragPress()
        press.buttonChanged()
        let first = press.dragged()!
        let isCurrent = press.pollEnded(first, dragStarted: false)
        #expect(isCurrent)
        let second = press.dragged()
        #expect(second != nil)
    }

    /// Another app's drag session can swallow the button going up, so the end of a drag can go
    /// unseen. The next press must still poll.
    @Test func aNewPressPollsAfterADragWhoseEndWentUnseen() {
        var press = DragPress()
        press.buttonChanged()
        let first = press.dragged()!
        _ = press.pollEnded(first, dragStarted: true)
        press.buttonChanged()
        let next = press.dragged()
        #expect(next != nil)
    }

    @Test func aPollOfAnEarlierPressIsIgnored() {
        var press = DragPress()
        press.buttonChanged()
        let earlier = press.dragged()!
        press.buttonChanged()
        let current = press.dragged()!
        let earlierCounts = press.pollEnded(earlier, dragStarted: true)
        let currentCounts = press.pollEnded(current, dragStarted: true)
        #expect(!earlierCounts)
        #expect(currentCounts)
    }

    @Test func aPollThatEndedIsIgnoredWhenItReportsAgain() {
        var press = DragPress()
        press.buttonChanged()
        let poll = press.dragged()!
        _ = press.pollEnded(poll, dragStarted: false)
        let isCurrent = press.pollEnded(poll, dragStarted: true)
        #expect(!isCurrent)
    }
}
