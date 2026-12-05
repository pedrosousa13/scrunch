import ScrunchCore
import SwiftUI

extension View {
    /// Scrunch's marigold tint in place of the system accent (#173). Set once at the root of each
    /// window's content; views below use `.tint`, never the system accent color.
    func scrunchTint() -> some View {
        tint(Color(nsColor: ScrunchTint.color))
    }
}

extension ShapeStyle where Self == Color {
    /// Text on a control filled with the tint, such as a prominent button: AA in both modes.
    static var labelOnTint: Color { Color(nsColor: ScrunchTint.labelOnTintColor) }
}
