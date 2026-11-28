import AppKit
import ScrunchCore
import Testing

@Suite struct PasteAccessStateTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let behavior: NSPasteboard.AccessBehavior
        let state: PasteAccessState
        let canRead: Bool
        let notice: PasteAccessNotice?

        var testDescription: String { "\(behavior.rawValue) → \(state)" }
    }

    static let asksNotice = PasteAccessNotice(
        title: "macOS asks before Scrunch reads the clipboard",
        detail: "Choose Always Allow. Otherwise macOS asks each time you copy."
    )
    static let deniedNotice = PasteAccessNotice(
        title: "Scrunch can't read the clipboard",
        detail: "Choose Always Allow to shrink the images you copy."
    )

    static let cases: [Case] = [
        // Never asked yet: the first read shows the macOS alert.
        Case(behavior: .default, state: .asks, canRead: true, notice: asksNotice),
        Case(behavior: .ask, state: .asks, canRead: true, notice: asksNotice),
        Case(behavior: .alwaysAllow, state: .allowed, canRead: true, notice: nil),
        Case(behavior: .alwaysDeny, state: .denied, canRead: false, notice: deniedNotice),
        // A value a later macOS may add: assume it asks.
        Case(behavior: NSPasteboard.AccessBehavior(rawValue: 99)!, state: .asks, canRead: true, notice: asksNotice),
    ]

    @Test(arguments: cases)
    func mapsAccessBehaviorToWhatTheMenuShows(_ c: Case) {
        let state = PasteAccessState(c.behavior)
        #expect(state == c.state)
        #expect(state.canRead == c.canRead)
        #expect(state.notice == c.notice)
    }

    @Test func hotkeyExplainsDeniedAccessLikeTheMenu() {
        #expect(ClipboardOutcome.accessDenied.summary == "Scrunch can't read the clipboard")
    }

    @Test(arguments: [PasteAccessState.asks, .allowed])
    func deniedMessageGoesOnceAccessIsBack(_ state: PasteAccessState) {
        #expect(state.outcomeToShow(.accessDenied) == nil)
        #expect(state.outcomeToShow(.noImage) == .noImage)
        #expect(state.outcomeToShow(nil) == nil)
    }

    @Test func deniedMessageStaysWhileDenied() {
        #expect(PasteAccessState.denied.outcomeToShow(.accessDenied) == .accessDenied)
        #expect(PasteAccessState.denied.outcomeToShow(.noImage) == .noImage)
    }
}
