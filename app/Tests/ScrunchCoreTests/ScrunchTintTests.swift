import AppKit
import ScrunchCore
import Testing

/// Scrunch's marigold tint (#173) replaces the system accent. Every variant must stay readable:
/// WCAG AA asks for 4.5:1 for text and 3:1 for strokes and other non-text UI. Tinted text is the
/// stricter case, so each variant must reach 4.5:1 against every surface it sits on.
@Suite struct ScrunchTintTests {
    /// The surfaces the tint sits on: the menu panel's glass, window backgrounds, grouped
    /// Settings rows and the onboarding glass. Glass is see-through, so each list spans the
    /// lightest and darkest such surface in that mode, not one exact color.
    static let lightSurfaces: [UInt32] = [0xFFFFFF, 0xF6F6F6, 0xECECEC, 0xE5E5E5]
    static let darkSurfaces: [UInt32] = [0x1E1E1E, 0x262626, 0x2C2C2C, 0x323232, 0x3A3A3A]

    /// A light wash of the tint itself, as under a selected preset card and the Beta badge.
    static let washOpacity = 0.15

    static let modes = [(false, false), (false, true), (true, false), (true, true)]

    @Test(arguments: modes)
    func tintedTextMeetsAAOnEverySurface(dark: Bool, increaseContrast: Bool) {
        let tint = ScrunchTint.variant(dark: dark, increaseContrast: increaseContrast).tint
        for surface in dark ? Self.darkSurfaces : Self.lightSurfaces {
            let plain = rgb(surface)
            let washed = blend(tint, over: plain, opacity: Self.washOpacity)
            #expect(contrast(tint, plain) >= 4.5, "on \(String(surface, radix: 16))")
            #expect(contrast(tint, washed) >= 4.5, "on a wash over \(String(surface, radix: 16))")
        }
    }

    /// A label on a filled tint control, such as the onboarding buttons.
    @Test(arguments: modes)
    func aLabelOnTheTintMeetsAA(dark: Bool, increaseContrast: Bool) {
        let variant = ScrunchTint.variant(dark: dark, increaseContrast: increaseContrast)
        #expect(contrast(variant.labelOnTint, variant.tint) >= 4.5)
    }

    /// Increase Contrast never makes the tint less readable than the normal variant.
    @Test(arguments: [false, true])
    func increaseContrastIsAtLeastAsReadable(dark: Bool) {
        let normal = ScrunchTint.variant(dark: dark, increaseContrast: false).tint
        let increased = ScrunchTint.variant(dark: dark, increaseContrast: true).tint
        for surface in dark ? Self.darkSurfaces : Self.lightSurfaces {
            #expect(contrast(increased, rgb(surface)) > contrast(normal, rgb(surface)))
        }
    }

    /// In dark mode the tint is the icon's marigold, #FFC531, as it is.
    @Test func darkModeUsesTheIconsMarigold() {
        #expect(ScrunchTint.variant(dark: true, increaseContrast: false).tint == ScrunchTint.RGB(hex: 0xFFC531))
    }

    /// With Increase Contrast on, the system's appearance matches a high contrast name.
    @Test(arguments: [
        (NSAppearance.Name.aqua, false, false),
        (.accessibilityHighContrastAqua, false, true),
        (.darkAqua, true, false),
        (.accessibilityHighContrastDarkAqua, true, true),
    ])
    func eachAppearanceGetsItsVariant(name: NSAppearance.Name, dark: Bool, increaseContrast: Bool) {
        #expect(ScrunchTint.variant(matching: name) == ScrunchTint.variant(dark: dark, increaseContrast: increaseContrast))
    }

    /// The dynamic colors the views use resolve to the variant for the drawing appearance.
    @Test(arguments: [(NSAppearance.Name.aqua, false), (.darkAqua, true)])
    func theDynamicColorsFollowTheAppearance(name: NSAppearance.Name, dark: Bool) throws {
        let appearance = try #require(NSAppearance(named: name))
        let variant = ScrunchTint.variant(dark: dark, increaseContrast: false)
        #expect(resolve(ScrunchTint.color, in: appearance) == variant.tint)
        #expect(resolve(ScrunchTint.labelOnTintColor, in: appearance) == variant.labelOnTint)
    }

    /// The app's accent color asset colors the native controls SwiftUI's tint does not reach,
    /// such as checkboxes and default buttons. It must hold the same four variants.
    @Test func theAccentColorAssetMatchesTheTable() throws {
        let file = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Scrunch/Assets.xcassets/AccentColor.colorset/Contents.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        let colors = try #require(json?["colors"] as? [[String: Any]])
        var found: [String: ScrunchTint.RGB] = [:]
        for color in colors {
            let appearances = color["appearances"] as? [[String: String]] ?? []
            let dark = appearances.contains { $0["appearance"] == "luminosity" && $0["value"] == "dark" }
            let high = appearances.contains { $0["appearance"] == "contrast" && $0["value"] == "high" }
            let components = try #require((color["color"] as? [String: Any])?["components"] as? [String: String])
            func byte(_ key: String) throws -> UInt8 {
                let text = try #require(components[key])
                return try #require(UInt8(text.dropFirst(2), radix: 16))
            }
            found["\(dark) \(high)"] = ScrunchTint.RGB(red: try byte("red"), green: try byte("green"), blue: try byte("blue"))
        }
        for (dark, high) in Self.modes {
            #expect(found["\(dark) \(high)"] == ScrunchTint.variant(dark: dark, increaseContrast: high).tint)
        }
    }

    // MARK: - WCAG 2.x relative luminance and contrast ratio

    private func rgb(_ hex: UInt32) -> ScrunchTint.RGB { ScrunchTint.RGB(hex: hex) }

    private func luminance(_ color: ScrunchTint.RGB) -> Double {
        func linear(_ byte: UInt8) -> Double {
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
    }

    private func contrast(_ a: ScrunchTint.RGB, _ b: ScrunchTint.RGB) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func blend(_ top: ScrunchTint.RGB, over bottom: ScrunchTint.RGB, opacity: Double) -> ScrunchTint.RGB {
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Double(a) * opacity + Double(b) * (1 - opacity)).rounded()) }
        return ScrunchTint.RGB(red: mix(top.red, bottom.red), green: mix(top.green, bottom.green), blue: mix(top.blue, bottom.blue))
    }

    private func resolve(_ color: NSColor, in appearance: NSAppearance) -> ScrunchTint.RGB? {
        var result: ScrunchTint.RGB?
        appearance.performAsCurrentDrawingAppearance {
            guard let srgb = color.usingColorSpace(.sRGB) else { return }
            func byte(_ value: CGFloat) -> UInt8 { UInt8((value * 255).rounded()) }
            result = ScrunchTint.RGB(red: byte(srgb.redComponent), green: byte(srgb.greenComponent), blue: byte(srgb.blueComponent))
        }
        return result
    }
}
