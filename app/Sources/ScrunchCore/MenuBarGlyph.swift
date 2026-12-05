import AppKit

/// Scrunch's menu bar glyph: the pinched pane from docs/design/icon/menubar-glyph.svg.
public enum MenuBarGlyph {
    /// How the glyph looks (docs/design/README.md, "Menu bar menu").
    public struct Appearance: Equatable, Sendable {
        /// Automatic mode is paused.
        public var isDimmed: Bool
        /// How much of the pane is filled, from the bottom, while a run is in progress (#72): 0
        /// to 1, and 0 when no run is. The dimmed look covers the fill too.
        public var fill: CGFloat

        public static let normal = Appearance(isDimmed: false)
        public static let dimmed = Appearance(isDimmed: true)

        public init(isDimmed: Bool, fill: CGFloat = 0) {
            self.isDimmed = isDimmed
            self.fill = fill
        }

        /// Dimmed while automatic mode is paused; an unavailable hotkey does not dim it. Filled
        /// during every run, from automatic mode or the hotkey, paused or not.
        public init(automaticMode: Bool, fill: CGFloat = 0) {
            self.init(isDimmed: !automaticMode, fill: fill)
        }
    }

    /// The image's size, in points, both ways: the menu bar's 18 pt canvas.
    public static let canvas: CGFloat = 18
    /// The outline from menubar-glyph.svg, on its 36-unit grid.
    static let pathData = "M10 6 H26 Q30 6 30 10 C30 14 24.5 15 24.5 18 C24.5 21 30 22 30 26 Q30 30 26 30 H10 Q6 30 6 26 C6 22 11.5 21 11.5 18 C11.5 15 6 14 6 10 Q6 6 10 6 Z"
    /// Where menubar-glyph.svg draws the pane on its 36-unit grid: from 6 to 30, both ways.
    static let svgPaneOrigin: CGFloat = 6
    static let svgPaneSpan: CGFloat = 24
    /// The pane's outer size on the canvas, stroke included: the optical size of the system's menu
    /// bar symbols.
    static let paneSize: CGFloat = 14
    /// The SVG's 2.8-unit stroke at 18 pt, before snapping to whole pixels.
    static let strokeWidth: CGFloat = 1.4

    /// The dimmed glyph's opacity. Increase Contrast keeps more of it, so it stays easy to see.
    public static func dimmedAlpha(increaseContrast: Bool) -> CGFloat {
        increaseContrast ? 0.7 : 0.5
    }

    /// The stroke's width in pixels at a backing scale: an odd one sits on pixel centres, an even
    /// one on pixel edges.
    static func strokePixels(scale: CGFloat) -> CGFloat {
        max(1, (strokeWidth * scale).rounded())
    }

    /// The pixel rows inside the pane's stroke at a backing scale, which the fill fills from the
    /// bottom: 12 at 1x, 22 at 2x.
    public static func fillRows(scale: CGFloat) -> Int {
        Int(paneSize * scale - 2 * strokePixels(scale: scale))
    }

    /// The working glyph's fill at one moment of a run (#72).
    public struct Fill<Instant: InstantProtocol>: Equatable where Instant.Duration == Duration {
        /// How much of the pane is filled, from the bottom: a whole number of rows.
        public var fraction: CGFloat
        /// When the next row is due, so the glyph is drawn again then; nil when the fill stays as
        /// it is until the run ends.
        public var next: Instant?
    }

    /// How long the fill takes to reach one row short of full: 1 s, the time most runs take. It
    /// is not a time limit; a search may run longer (#172).
    public static let fillScale: Duration = .seconds(1)

    /// The fill of a run that started at `start`, at `now`: the time since the start over
    /// `scale`, in whole rows of `rows`. Past `scale` the run is still in progress, so the fill
    /// stops one row short of full until the run ends. With Reduce Motion it is half full for the
    /// whole run and does not change.
    public static func fill<Instant: InstantProtocol>(
        from start: Instant, to now: Instant, scale: Duration = fillScale, rows: Int,
        reduceMotion: Bool
    ) -> Fill<Instant> where Instant.Duration == Duration {
        if reduceMotion { return Fill(fraction: 0.5, next: nil) }
        let due = Int(start.duration(to: now) * rows / scale)
        let filled = min(max(due, 0), rows - 1)
        let next = filled < rows - 1 ? start.advanced(by: scale * (filled + 1) / rows) : nil
        return Fill(fraction: CGFloat(filled) / CGFloat(rows), next: next)
    }

    /// A template image on the 18 pt canvas: macOS colors it for light and dark menu bars. Drawn
    /// again for each backing scale, with the stroke and the straight edges on whole pixels, so it
    /// is crisp at 1x and 2x, the fill included. `increaseContrast` is the system's Increase
    /// Contrast setting.
    public static func image(_ appearance: Appearance, increaseContrast: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: canvas, height: canvas), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let ctm = context.ctm
            let scale = max(1, hypot(ctm.a, ctm.b).rounded())
            // In pixels.
            let stroke = strokePixels(scale: scale)
            let margin = (canvas - paneSize) / 2 * scale
            let span = paneSize * scale - stroke
            var transform = AffineTransform(scale: 1 / scale)
            transform.translate(x: margin + stroke / 2, y: margin + stroke / 2)
            transform.scale(span / svgPaneSpan)
            transform.translate(x: -svgPaneOrigin, y: -svgPaneOrigin)
            let path = bezier(pathData)
            path.transform(using: transform)
            path.lineWidth = stroke / scale
            path.lineJoinStyle = .round
            // One layer, dimmed as a whole, so the fill does not darken where it meets the stroke.
            if appearance.isDimmed {
                context.setAlpha(dimmedAlpha(increaseContrast: increaseContrast))
                context.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            NSColor.black.set()
            let rows = fillRows(scale: scale)
            let filled = min(rows, Int((appearance.fill * CGFloat(rows) + 1e-6).rounded(.down)))
            if filled > 0 {
                // Whole pixel rows up from the inner edge of the bottom stroke, inside the outline.
                let bottom = margin + paneSize * scale - stroke
                let height = CGFloat(filled)
                let rect = NSRect(x: 0, y: (bottom - height) / scale, width: canvas, height: height / scale)
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                rect.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            path.stroke()
            if appearance.isDimmed { context.endTransparencyLayer() }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Reads the absolute SVG path commands the glyph uses: M, L, H, V, C, Q and Z.
    static func bezier(_ data: String) -> NSBezierPath {
        // Commands and numbers: "M10 6 H26" reads as M, 10, 6, H, 26.
        let tokens = data.replacing(/([A-Z])/) { " \($0.1) " }.split(separator: " ")
        let path = NSBezierPath()
        var index = 0
        var current = CGPoint.zero
        func number() -> CGFloat {
            defer { index += 1 }
            return CGFloat(Double(tokens[index]) ?? 0)
        }
        func point() -> CGPoint { CGPoint(x: number(), y: number()) }
        while index < tokens.count {
            let command = tokens[index]
            index += 1
            switch command {
            case "M": current = point(); path.move(to: current)
            case "L": current = point(); path.line(to: current)
            case "H": current.x = number(); path.line(to: current)
            case "V": current.y = number(); path.line(to: current)
            case "C":
                let c1 = point(), c2 = point()
                current = point()
                path.curve(to: current, controlPoint1: c1, controlPoint2: c2)
            case "Q":
                // A quadratic curve as the equivalent cubic.
                let control = point(), end = point()
                let c1 = current + (control - current) * (2 / 3)
                let c2 = end + (control - end) * (2 / 3)
                current = end
                path.curve(to: end, controlPoint1: c1, controlPoint2: c2)
            case "Z": path.close()
            default: break
            }
        }
        return path
    }
}

private func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
private func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
private func * (a: CGPoint, k: CGFloat) -> CGPoint { CGPoint(x: a.x * k, y: a.y * k) }
