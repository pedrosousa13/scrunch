/// Which menu bar menu row shows the selection highlight (docs/design/README.md, "Menu bar menu"; #16).
///
/// A native menu has one selection. The pointer and keyboard focus both move it, so two rows never
/// highlight at once. Nothing is highlighted when the menu opens.
///
/// Keyboard focus follows the highlight: the view gives focus to `focusedRow` after every event. The
/// focused row and the highlighted row are then always the same row, or both nil, so Return and Space
/// act only on a row the user sees selected.
public struct MenuHighlight<Row: Hashable>: Equatable {
    /// The highlighted row, or `nil` when no row is highlighted.
    public private(set) var row: Row?

    /// The row that should have keyboard focus, or `nil` for no row. Always the highlighted row.
    public var focusedRow: Row? { row }

    /// When the menu opens, the panel can give keyboard focus to a row by itself. The user did not
    /// move the selection, so that focus does not highlight, and the view takes it back.
    private var awaitsInitialFocus = true

    public init() {}

    /// The menu opened. `focusedRow` is the row that already has keyboard focus, if any: when the panel
    /// gave focus before this call, the next focus move comes from the user.
    public mutating func menuOpened(focusedRow: Row?) {
        row = nil
        awaitsInitialFocus = focusedRow == nil
    }

    /// The pointer moved onto a row. An enabled row takes the highlight. A disabled row never
    /// highlights, and the previous row loses its highlight, as in a native menu.
    public mutating func pointerEntered(_ row: Row, isEnabled: Bool) {
        self.row = isEnabled ? row : nil
    }

    /// The pointer left a row. The highlight goes only if that row has it: the pointer can enter the
    /// next row before it leaves this one.
    public mutating func pointerExited(_ row: Row) {
        if self.row == row { self.row = nil }
    }

    /// Keyboard focus moved to a row, or off every row (`nil`, which clears the highlight).
    public mutating func focusMoved(to row: Row?) {
        guard let row else {
            self.row = nil
            return
        }
        if awaitsInitialFocus {
            awaitsInitialFocus = false
            return
        }
        self.row = row
    }
}
