import ScrunchCore
import Testing

/// docs/design/README.md, "Menu bar menu", and #16: rows highlight like native menu items.
@Suite struct MenuRowHighlightTests {
    @Test func aRowAtRestDoesNotHighlight() {
        #expect(!MenuRowHighlight.isHighlighted(isEnabled: true, isHovered: false, isFocused: false))
    }

    @Test func aRowUnderThePointerHighlights() {
        #expect(MenuRowHighlight.isHighlighted(isEnabled: true, isHovered: true, isFocused: false))
    }

    @Test func aRowWithKeyboardFocusHighlights() {
        #expect(MenuRowHighlight.isHighlighted(isEnabled: true, isHovered: false, isFocused: true))
    }

    @Test(arguments: [(true, false), (false, true), (true, true), (false, false)])
    func aDisabledRowNeverHighlights(isHovered: Bool, isFocused: Bool) {
        #expect(!MenuRowHighlight.isHighlighted(isEnabled: false, isHovered: isHovered, isFocused: isFocused))
    }
}
