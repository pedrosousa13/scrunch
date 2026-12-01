import AppKit
import ScrunchCore
import SwiftUI

/// A menu bar menu row, drawn like a native macOS menu item (#16): no fill at rest, and one flat
/// rounded highlight under the pointer or keyboard focus. The panel's own glass is the only glass.
struct MenuRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MenuRow(label: configuration.label)
    }

    private struct MenuRow: View {
        let label: ButtonStyleConfiguration.Label
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @State private var isHovered = false

        private var isHighlighted: Bool {
            MenuRowHighlight.isHighlighted(isEnabled: isEnabled, isHovered: isHovered, isFocused: isFocused)
        }

        private var textColor: Color {
            if !isEnabled { return Color(nsColor: .disabledControlTextColor) }
            return isHighlighted ? Color(nsColor: .selectedMenuItemTextColor) : .primary
        }

        var body: some View {
            label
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
                .onHover { isHovered = $0 }
        }
    }
}
