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

    @Test func focusLeavingEveryRowKeepsTheHighlight() {
        var highlight = opened()
        highlight.pointerEntered("History…", isEnabled: true)
        highlight.focusMoved(to: nil)
        #expect(highlight.row == "History…")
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
}
