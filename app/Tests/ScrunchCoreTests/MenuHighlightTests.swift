import ScrunchCore
import Testing

/// docs/design/README.md, "Menu bar menu", and #16: the menu holds one selection, like a native menu.
@Suite struct MenuHighlightTests {
    /// A menu that just opened, with no row focused yet.
    private func opened() -> MenuHighlight<String> {
        var highlight = MenuHighlight<String>()
        highlight.menuOpened(focusedRow: nil)
        return highlight
    }

    @Test func nothingIsHighlightedWhenTheMenuOpens() {
        #expect(opened().row == nil)
    }

    @Test func theFocusThePanelGivesOnOpeningDoesNotHighlight() {
        var highlight = opened()
        highlight.focusMoved(to: "Optimize Clipboard")
        #expect(highlight.row == nil)
    }

    @Test func movingKeyboardFocusHighlightsTheFocusedRow() {
        var highlight = opened()
        highlight.focusMoved(to: "Optimize Clipboard")
        highlight.focusMoved(to: "Restore Original")
        #expect(highlight.row == "Restore Original")
    }

    @Test func whenThePanelGaveFocusBeforeOpeningTheNextFocusMoveHighlights() {
        var highlight = MenuHighlight<String>()
        highlight.menuOpened(focusedRow: "Optimize Clipboard")
        #expect(highlight.row == nil)
        highlight.focusMoved(to: "Restore Original")
        #expect(highlight.row == "Restore Original")
    }

    @Test func hoveringARowHighlightsIt() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        #expect(highlight.row == "History…")
    }

    @Test func hoveringAnotherRowMovesTheOneHighlight() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        highlight.pointerEntered("Settings…", isEnabled: true)
        highlight.pointerExited("History…")
        #expect(highlight.row == "Settings…")
    }

    @Test func thePointerLeavingClearsTheHighlight() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        highlight.pointerExited("History…")
        #expect(highlight.row == nil)
    }

    @Test func hoveringTakesTheHighlightFromTheFocusedRow() {
        var highlight = opened()
        highlight.focusMoved(to: "Optimize Clipboard")
        highlight.focusMoved(to: "Restore Original")
        highlight.pointerEntered("Quit Scrunch", isEnabled: true)
        #expect(highlight.row == "Quit Scrunch")
    }

    @Test func movingFocusTakesTheHighlightFromTheHoveredRow() {
        var highlight = opened()
        highlight.focusMoved(to: "Optimize Clipboard")
        highlight.pointerEntered("Quit Scrunch", isEnabled: true)
        highlight.focusMoved(to: "Settings…")
        #expect(highlight.row == "Settings…")
    }

    @Test func focusLeavingEveryRowClearsTheHighlight() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        highlight.focusMoved(to: nil)
        #expect(highlight.row == nil)
    }

    @Test func aDisabledRowNeverHighlightsAndClearsThePreviousOne() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        highlight.pointerEntered("Restore Original", isEnabled: false)
        highlight.pointerExited("History…")
        #expect(highlight.row == nil)
    }

    @Test func reopeningTheMenuClearsTheHighlight() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        highlight.menuOpened(focusedRow: "History…")
        #expect(highlight.row == nil)
    }

    // Keyboard focus follows the highlight, so Return and Space act only on a row the user sees
    // selected, as in a native menu.

    @Test func theFocusThePanelGivesOnOpeningIsTakenBack() {
        var highlight = opened()
        highlight.focusMoved(to: "Optimize Clipboard")
        #expect(highlight.focusedRow == nil)
    }

    @Test func noRowKeepsFocusWhenTheMenuOpensWithARowFocused() {
        var highlight = MenuHighlight<String>()
        highlight.menuOpened(focusedRow: "Optimize Clipboard")
        #expect(highlight.focusedRow == nil)
    }

    @Test func theHoveredRowTakesKeyboardFocus() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        #expect(highlight.focusedRow == "History…")
    }

    @Test func thePointerLeavingTakesKeyboardFocusOffTheRow() {
        var highlight = opened()
        highlight.focusMoved(to: "Optimize Clipboard")
        highlight.focusMoved(to: "Restore Original")
        highlight.pointerEntered("History…", isEnabled: true)
        highlight.pointerExited("History…")
        #expect(highlight.focusedRow == nil)
    }

    @Test func hoveringADisabledRowTakesKeyboardFocusOffEveryRow() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        highlight.pointerEntered("Restore Original", isEnabled: false)
        #expect(highlight.focusedRow == nil)
    }

    @Test func movingKeyboardFocusKeepsItOnTheNewRow() {
        var highlight = opened()
        highlight.focusMoved(to: "Optimize Clipboard")
        highlight.focusMoved(to: "Settings…")
        #expect(highlight.focusedRow == "Settings…")
    }

    /// The view applies `focusedRow` after every event, and that focus change comes back as a focus
    /// move. Whatever mix of pointer and keyboard input arrives, the focused row and the highlighted
    /// row are the same row, or both nil.
    @Test func focusAndHighlightAlwaysAgree() {
        var menu = Menu()
        let events: [Menu.Event] = [
            .open, .focus("Optimize Clipboard"), .focus("Restore Original"),
            .enter("History…", true), .focus("Settings…"), .exit("History…"),
            .enter("Quit Scrunch", true), .exit("Quit Scrunch"),
            .focus("History…"), .enter("Restore Original", false), .exit("Restore Original"),
            .enter("Settings…", true), .enter("History…", true), .exit("Settings…"),
            .focus(nil), .enter("Settings…", true), .open, .focus("Quit Scrunch"),
        ]
        for event in events {
            menu.send(event)
            #expect(menu.focus == menu.highlight.row, "after \(event)")
        }
    }
}

/// A stand-in for `MenuView`: it feeds events to the highlight and applies `focusedRow`, which, like a
/// `@FocusState` change, comes back as a focus move.
private struct Menu {
    enum Event {
        case open
        case focus(String?)
        case enter(String, Bool)
        case exit(String)
    }

    var highlight = MenuHighlight<String>()
    var focus: String?

    mutating func send(_ event: Event) {
        switch event {
        case .open:
            highlight.menuOpened(focusedRow: focus)
        case let .focus(row):
            focus = row
            highlight.focusMoved(to: row)
        case let .enter(row, isEnabled):
            highlight.pointerEntered(row, isEnabled: isEnabled)
        case let .exit(row):
            highlight.pointerExited(row)
        }
        if focus != highlight.focusedRow {
            focus = highlight.focusedRow
            highlight.focusMoved(to: focus)
        }
    }
}
