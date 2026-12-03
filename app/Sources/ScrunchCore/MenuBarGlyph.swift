import AppKit

/// Scrunch's menu bar glyph: the pinched pane from docs/design/icon/menubar-glyph.svg.
public enum MenuBarGlyph {
    /// How the glyph looks (docs/design/README.md, "Menu bar menu").
    public struct Appearance: Equatable, Sendable {
        /// Automatic mode is paused.
        public var isDimmed: Bool
        /// A run is in progress: the glyph pulses (#64). The pulse is a system animation on the
        /// status item, not part of the image, so it does not change the dimmed look.
        public var isWorking: Bool

        public static let normal = Appearance(isDimmed: false, isWorking: false)
        public static let dimmed = Appearance(isDimmed: true, isWorking: false)

        public init(isDimmed: Bool, isWorking: Bool) {
            self.isDimmed = isDimmed
            self.isWorking = isWorking
        }

        /// Dimmed while automatic mode is paused; an unavailable hotkey does not dim it. Working
        /// during every run, from automatic mode or the hotkey, paused or not.
        public init(automaticMode: Bool, isRunning: Bool = false) {
            self.init(isDimmed: !automaticMode, isWorking: isRunning)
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

    /// The status item's opacity at the low point of the working pulse (#64), or held steady
    /// with Reduce Motion. Increase Contrast keeps more of it, as for the dimmed glyph.
    public static func workingAlpha(increaseContrast: Bool) -> CGFloat {
        increaseContrast ? 0.6 : 0.35
    }

    /// A template image on the 18 pt canvas: macOS colors it for light and dark menu bars. Drawn
    /// again for each backing scale, with the stroke and the straight edges on whole pixels, so it
    /// is crisp at 1x and 2x. `increaseContrast` is the system's Increase Contrast setting.
    public static func image(_ appearance: Appearance, increaseContrast: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: canvas, height: canvas), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let ctm = context.ctm
            let scale = max(1, hypot(ctm.a, ctm.b).rounded())
            // In pixels: an odd stroke sits on pixel centres, an even one on pixel edges.
            let stroke = max(1, (strokeWidth * scale).rounded())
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
            if appearance.isDimmed { context.setAlpha(dimmedAlpha(increaseContrast: increaseContrast)) }
            NSColor.black.setStroke()
            path.stroke()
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
