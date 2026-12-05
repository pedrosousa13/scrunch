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

    /// #72: a hotkey run while paused fills the glyph and keeps it dimmed.
    @Test func theGlyphFillsAndStaysDimmedDuringAHotkeyRunWhilePaused() {
        #expect(MenuBarGlyph.Appearance(automaticMode: false, fill: 0.5) == .init(isDimmed: true, fill: 0.5))
    }

    /// At the start of a run, and once it ends, nothing is filled: the glyph is the idle one.
    @Test(arguments: [1, 2], [false, true])
    func aFillOfZeroDrawsTheIdleGlyph(scale: Int, dimmed: Bool) throws {
        let idle = try #require(Self.bitmap(MenuBarGlyph.image(dimmed ? .dimmed : .normal), scale: scale))
        let empty = try #require(Self.bitmap(MenuBarGlyph.image(.init(isDimmed: dimmed, fill: 0)), scale: scale))

        #expect(idle.tiffRepresentation == empty.tiffRepresentation)
    }

    /// The fill is drawn inside the pane, from the bottom up, in whole pixel rows: half full
    /// fills the lower half of the rows inside the stroke and leaves the upper half clear.
    @Test(arguments: [(scale: 1, top: 3, bottom: 14), (scale: 2, top: 7, bottom: 28)])
    func theFillDrawsTheLowerPartOfThePane(scale: Int, top: Int, bottom: Int) throws {
        let half = try #require(Self.bitmap(MenuBarGlyph.image(.init(isDimmed: false, fill: 0.5)), scale: scale))
        let idle = try #require(Self.bitmap(MenuBarGlyph.image(.normal), scale: scale))
        let middle = 9 * scale

        #expect(Self.alpha(idle, x: middle, y: bottom) == 0)
        #expect(Self.alpha(half, x: middle, y: bottom) == 255)
        #expect(Self.alpha(half, x: middle, y: top) == 0)
    }

    /// Stopped one row short of full past the fill scale: the top row inside the stroke stays
    /// clear, so the glyph never looks done while the run is in progress.
    @Test func aFillOneRowShortOfFullLeavesTheTopRowClear() throws {
        let rows = MenuBarGlyph.fillRows(scale: 2)
        let capped = MenuBarGlyph.Appearance(isDimmed: false, fill: CGFloat(rows - 1) / CGFloat(rows))
        let image = try #require(Self.bitmap(MenuBarGlyph.image(capped), scale: 2))

        #expect(rows == 22)
        #expect(Self.alpha(image, x: 18, y: 7) == 0)
        #expect(Self.alpha(image, x: 18, y: 8) == 255)
    }

    /// The dimmed look covers the fill too, and the fill and the outline dim as one.
    @Test func aDimmedFillIsDimmedLikeTheOutline() throws {
        let filled = MenuBarGlyph.image(.init(isDimmed: true, fill: 0.5))
        let image = try #require(Self.bitmap(filled, scale: 2))
        let dimmed = try #require(Self.bitmap(MenuBarGlyph.image(.dimmed), scale: 2))

        #expect(Self.alpha(image, x: 18, y: 28) == Self.alpha(dimmed, x: 18, y: 30))
        #expect(Self.maxAlpha(filled, scale: 2) == Self.maxAlpha(MenuBarGlyph.image(.dimmed), scale: 2))
    }

    /// #72: the fill follows the run's time against the 1 s fill scale: empty at the start, half
    /// full at half the scale.
    @Test func theFillFollowsTheRunsTimeAgainstTheFillScale() {
        let clock = TestClock()
        let start = clock.now

        #expect(MenuBarGlyph.fill(from: start, to: clock.now, rows: 20, reduceMotion: false).fraction == 0)
        clock.advance(by: .milliseconds(500))
        #expect(MenuBarGlyph.fill(from: start, to: clock.now, rows: 20, reduceMotion: false).fraction == 0.5)
    }

    /// Past the scale the run is still in progress, so the fill stops one row short of full.
    @Test func theFillStopsOneRowShortOfFullPastTheFillScale() {
        let clock = TestClock()
        let start = clock.now
        clock.advance(by: .seconds(3))

        let fill = MenuBarGlyph.fill(from: start, to: clock.now, rows: 20, reduceMotion: false)

        #expect(fill.fraction == 0.95)
        #expect(fill.next == nil)
    }

    /// The fill is drawn in whole pixel rows, so it changes, and is drawn again, once per row:
    /// with 20 rows, every 50 ms of the 1 s scale.
    @Test func theFillIsDrawnAgainWhenTheNextRowIsDue() {
        let clock = TestClock()
        let start = clock.now
        clock.advance(by: .milliseconds(130))

        let fill = MenuBarGlyph.fill(from: start, to: clock.now, rows: 20, reduceMotion: false)

        #expect(fill.fraction == 0.1)
        #expect(fill.next == start.advanced(by: .milliseconds(150)))
    }

    /// Reduce Motion: a still, half-filled glyph for the whole run, never drawn again.
    @Test(arguments: [0, 500, 3_000])
    func reduceMotionHoldsTheFillAtHalf(milliseconds: Int) {
        let clock = TestClock()
        let start = clock.now
        clock.advance(by: .milliseconds(milliseconds))

        let fill = MenuBarGlyph.fill(from: start, to: clock.now, rows: 20, reduceMotion: true)

        #expect(fill.fraction == 0.5)
        #expect(fill.next == nil)
    }

    /// Increase Contrast dims less, so the paused glyph stays easy to see, but still dims.
    @Test func increaseContrastDimsTheGlyphLess() {
        let dim = MenuBarGlyph.dimmedAlpha(increaseContrast: false)
        let contrastDim = MenuBarGlyph.dimmedAlpha(increaseContrast: true)

        #expect(dim == 0.5)
        #expect(contrastDim > dim && contrastDim < 1)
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
        guard let rep = bitmap(image, scale: scale) else { return nil }
        var alpha = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                alpha = max(alpha, Self.alpha(rep, x: x, y: y))
            }
        }
        return alpha
    }

    /// The image drawn at a backing scale.
    private static func bitmap(_ image: NSImage, scale: Int) -> NSBitmapImageRep? {
        var rect = NSRect(origin: .zero, size: image.size)
        let hints: [NSImageRep.HintKey: Any] = [.ctm: AffineTransform(scale: CGFloat(scale))]
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: hints) else { return nil }
        #expect(cgImage.width == Int(MenuBarGlyph.canvas) * scale)
        return NSBitmapImageRep(cgImage: cgImage)
    }

    /// A pixel's opacity, 0 to 255; `y` counts rows from the top.
    private static func alpha(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Int {
        Int(((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255).rounded())
    }
}
