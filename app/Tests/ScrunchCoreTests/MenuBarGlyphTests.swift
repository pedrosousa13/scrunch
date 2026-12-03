import AppKit
import ScrunchCore
import Testing

@Suite struct MenuBarGlyphTests {
    /// docs/design/README.md, "Menu bar menu": Paused dims the glyph.
    @Test func theGlyphIsDimmedWhileAutomaticModeIsPaused() {
        #expect(MenuBarGlyph.Appearance(automaticMode: false) == .dimmed)
    }

    @Test func theGlyphIsNormalWhileAutomaticModeIsOn() {
        #expect(MenuBarGlyph.Appearance(automaticMode: true) == .normal)
    }

    /// #64: the glyph pulses during every run, from automatic mode or the hotkey.
    @Test func theGlyphWorksDuringARunInAutomaticMode() {
        #expect(MenuBarGlyph.Appearance(automaticMode: true, isRunning: true) == .init(isDimmed: false, isWorking: true))
    }

    /// A hotkey run while paused: the glyph pulses and stays dimmed, so it is dimmed when the
    /// pulse stops.
    @Test func theGlyphWorksAndStaysDimmedDuringAHotkeyRunWhilePaused() {
        #expect(MenuBarGlyph.Appearance(automaticMode: false, isRunning: true) == .init(isDimmed: true, isWorking: true))
    }

    @Test(arguments: [true, false])
    func theGlyphStopsWorkingWhenTheRunEnds(automaticMode: Bool) {
        #expect(!MenuBarGlyph.Appearance(automaticMode: automaticMode, isRunning: false).isWorking)
    }

    /// The pulse is not drawn into the image: a working glyph is the same image.
    @Test(arguments: [true, false])
    func aWorkingGlyphDrawsLikeAnIdleOne(dimmed: Bool) throws {
        let idle = try #require(Self.maxAlpha(MenuBarGlyph.image(.init(isDimmed: dimmed, isWorking: false)), scale: 2))
        let working = try #require(Self.maxAlpha(MenuBarGlyph.image(.init(isDimmed: dimmed, isWorking: true)), scale: 2))

        #expect(idle == working)
    }

    /// Increase Contrast dims less, so the paused glyph stays easy to see, but still dims.
    @Test func increaseContrastDimsTheGlyphLess() {
        let dim = MenuBarGlyph.dimmedAlpha(increaseContrast: false)
        let contrastDim = MenuBarGlyph.dimmedAlpha(increaseContrast: true)

        #expect(dim == 0.5)
        #expect(contrastDim > dim && contrastDim < 1)
    }

    /// The pulse's low point follows Increase Contrast, like the dimmed glyph: it fades less.
    @Test func increaseContrastFadesThePulseLess() {
        let low = MenuBarGlyph.workingAlpha(increaseContrast: false)
        let contrastLow = MenuBarGlyph.workingAlpha(increaseContrast: true)

        #expect(low > 0 && low < contrastLow && contrastLow < 1)
    }

    /// A template image on the 18 pt menu bar grid, so macOS tints it for light and dark menu bars.
    @Test(arguments: [MenuBarGlyph.Appearance.normal, .dimmed])
    func theGlyphIsAnEighteenPointTemplateImage(_ appearance: MenuBarGlyph.Appearance) {
        let image = MenuBarGlyph.image(appearance)

        #expect(image.isTemplate)
        #expect(image.size == NSSize(width: MenuBarGlyph.canvas, height: MenuBarGlyph.canvas))
    }

    @Test(arguments: [1, 2])
    func theNormalGlyphIsOpaqueAndTheDimmedOnePartlyOpaque(scale: Int) throws {
        let normal = try #require(Self.maxAlpha(MenuBarGlyph.image(.normal), scale: scale))
        let dimmed = try #require(Self.maxAlpha(MenuBarGlyph.image(.dimmed), scale: scale))
        let contrastDimmed = try #require(Self.maxAlpha(MenuBarGlyph.image(.dimmed, increaseContrast: true), scale: scale))

        #expect(normal == 255, "normal alpha \(normal)")
        #expect((100...155).contains(dimmed), "dimmed alpha \(dimmed)")
        #expect(dimmed < contrastDimmed && contrastDimmed < 255, "Increase Contrast dimmed alpha \(contrastDimmed)")
    }

    /// The most opaque pixel of the image drawn at a backing scale.
    private static func maxAlpha(_ image: NSImage, scale: Int) -> Int? {
        var rect = NSRect(origin: .zero, size: image.size)
        let hints: [NSImageRep.HintKey: Any] = [.ctm: AffineTransform(scale: CGFloat(scale))]
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: hints) else { return nil }
        #expect(cgImage.width == Int(MenuBarGlyph.canvas) * scale)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        var alpha = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                alpha = max(alpha, Int(((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255).rounded()))
            }
        }
        return alpha
    }
}
