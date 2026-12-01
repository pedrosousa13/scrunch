import AppKit
import ScrunchCore
import SwiftUI

/// A menu bar menu row, drawn like a native macOS menu item (#16): no fill at rest, and one flat
/// rounded highlight on the menu's one selected row. The panel's own glass is the only glass.
struct MenuRowButtonStyle: ButtonStyle {
    /// The row's identity in `highlight`.
    let row: String
    /// The menu's one selection. The pointer moves it here; `MenuView` moves it with keyboard focus.
    @Binding var highlight: MenuHighlight<String>

    func makeBody(configuration: Configuration) -> some View {
        MenuRow(label: configuration.label, row: row, highlight: $highlight)
    }

    private struct MenuRow: View {
        let label: ButtonStyleConfiguration.Label
        let row: String
        @Binding var highlight: MenuHighlight<String>
        @Environment(\.isEnabled) private var isEnabled

        /// A row that becomes disabled while it has the selection, such as Optimize Clipboard while it
        /// runs, stops showing it.
        private var isHighlighted: Bool { isEnabled && highlight.row == row }

        private var textColor: Color {
            if !isEnabled { return Color(nsColor: .disabledControlTextColor) }
            return isHighlighted ? Color(nsColor: .selectedMenuItemTextColor) : .primary
        }

        var body: some View {
            label
                .environment(\.menuRowIsHighlighted, isHighlighted)
                .padding(.horizontal, 10)
                .padding(.vertical, 2)
                .frame(minHeight: 24)
                // The system menu selection colors: an opaque accent fill with matching text. They
                // follow the user's accent and Increase Contrast, and stay visible with Reduce
                // Transparency because the fill is not translucent.
                .foregroundStyle(textColor)
                .background {
                    if isHighlighted {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color(nsColor: .selectedContentBackgroundColor))
                    }
                }
                .contentShape(.rect)
                .onHover { isInside in
                    if isInside {
                        highlight.pointerEntered(row, isEnabled: isEnabled)
                    } else {
                        highlight.pointerExited(row)
                    }
                }
        }
    }
}

extension EnvironmentValues {
    /// Whether the enclosing menu row has the selection highlight.
    @Entry var menuRowIsHighlighted = false
}

/// A menu row's shortcut, such as "⌘Q". Secondary at rest; on the selection it uses the selected
/// menu item text color, as native menus do.
struct MenuShortcut: View {
    let text: String
    @Environment(\.menuRowIsHighlighted) private var isHighlighted

    var body: some View {
        Text(text)
            .foregroundStyle(isHighlighted ? Color(nsColor: .selectedMenuItemTextColor) : Color.secondary)
    }
}
