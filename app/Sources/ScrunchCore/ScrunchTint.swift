import AppKit

/// Scrunch's marigold tint (#173), from the app icon's gradient. It replaces the system accent in
/// all of Scrunch's UI: each window's root view sets it once with `.scrunchTint()`, and the app's
/// accent color asset holds the same values for the native controls `.tint` does not reach.
///
/// #FFC531 is too light for text or thin strokes on a light surface, so light mode uses darker
/// shades that meet WCAG AA (4.5:1 for text). Increase Contrast gets a stronger shade in each mode.
/// docs/design/README.md, "Color", has the values and the rule.
public enum ScrunchTint {
    public struct RGB: Equatable, Sendable, CustomStringConvertible {
        public let red, green, blue: UInt8

        public init(red: UInt8, green: UInt8, blue: UInt8) {
            (self.red, self.green, self.blue) = (red, green, blue)
        }

        public init(hex: UInt32) {
            self.init(red: UInt8(hex >> 16 & 0xFF), green: UInt8(hex >> 8 & 0xFF), blue: UInt8(hex & 0xFF))
        }

        public var description: String { String(format: "#%02X%02X%02X", red, green, blue) }

        var nsColor: NSColor {
            NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
        }
    }

    /// The tint for one appearance, and the label color for text on a control filled with it.
    public struct Variant: Equatable, Sendable {
        public let tint: RGB
        public let labelOnTint: RGB
    }

    public static func variant(dark: Bool, increaseContrast: Bool) -> Variant {
        switch (dark, increaseContrast) {
        case (false, false): Variant(tint: RGB(hex: 0x754C00), labelOnTint: RGB(hex: 0xFFFFFF))
        case (false, true): Variant(tint: RGB(hex: 0x5A3B00), labelOnTint: RGB(hex: 0xFFFFFF))
        case (true, false): Variant(tint: RGB(hex: 0xFFC531), labelOnTint: RGB(hex: 0x000000))
        case (true, true): Variant(tint: RGB(hex: 0xFFD466), labelOnTint: RGB(hex: 0x000000))
        }
    }

    /// The tint, resolved for the current appearance, Increase Contrast included.
    public static let color = dynamic(\.tint, name: "ScrunchTint")

    /// Text on a control filled with the tint: white in light mode, black in dark mode.
    public static let labelOnTintColor = dynamic(\.labelOnTint, name: "ScrunchLabelOnTint")

    /// The variant for an appearance: with Increase Contrast on, the system's appearance matches
    /// one of the high contrast names.
    public static func variant(for appearance: NSAppearance) -> Variant {
        variant(matching: appearance.bestMatch(from: [
            .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
        ]))
    }

    public static func variant(matching name: NSAppearance.Name?) -> Variant {
        let dark: Set<NSAppearance.Name> = [.darkAqua, .accessibilityHighContrastDarkAqua]
        let high: Set<NSAppearance.Name> = [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
        return variant(dark: name.map(dark.contains) ?? false, increaseContrast: name.map(high.contains) ?? false)
    }

    private static func dynamic(_ part: KeyPath<Variant, RGB> & Sendable, name: String) -> NSColor {
        NSColor(name: name) { variant(for: $0)[keyPath: part].nsColor }
    }
}
