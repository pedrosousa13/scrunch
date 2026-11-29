// Draws the mixed/ fixtures (#6): screenshots and photos combined, for the content
// classification tests. Each image is built from fixtures already in this folder; nothing is
// captured from the screen, and the text is made up.
// Run from this folder: swift make-mixed.swift mixed
//
// - article-with-photo.png: the article screenshot with a photo in place of its illustration,
//   about a quarter of the window. Mostly UI and text.
// - card-over-photo.png: a text-heavy white card over a photo, like a web page's hero section.
// - photo-viewer.png: a photo viewer window, the photo filling most of it.
// - photo-caption.jpg: a photo with a one-line caption drawn over it, saved as JPEG.
import AppKit

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1])
_ = NSApplication.shared
try! FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

func image(_ path: String) -> NSImage { NSImage(contentsOfFile: path)! }
let article = image("screenshots/article@1x.png")
let photo = image("photo.png")

/// Draws into an RGBA bitmap of `width` × `height` pixels, opaque everywhere, and writes it as
/// PNG, or as JPEG (quality 0.9) when the name ends in .jpg.
func draw(_ name: String, width: Int, height: Int, _ body: (NSRect) -> Void) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    let bounds = NSRect(x: 0, y: 0, width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    body(bounds)
    NSGraphicsContext.restoreGraphicsState()
    let url = outputDir.appendingPathComponent(name)
    let data = name.hasSuffix(".jpg")
        ? rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])!
        : rep.representation(using: .png, properties: [:])!
    try! data.write(to: url)
    print("\(url.path): \(width) × \(height)")
}

func text(_ s: String, in rect: NSRect, size: CGFloat, weight: NSFont.Weight = .regular,
          color: NSColor = .black, shadow: Bool = false) {
    var attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
    ]
    if shadow {
        let s = NSShadow()
        s.shadowColor = NSColor(white: 0, alpha: 0.8)
        s.shadowBlurRadius = 4
        s.shadowOffset = NSSize(width: 0, height: -2)
        attributes[.shadow] = s
    }
    (s as NSString).draw(with: rect, options: [.usesLineFragmentOrigin], attributes: attributes)
}

let lorem = """
    The harbour office opens at seven. Boats that arrive after dark tie up at the outer pier \
    and report in the morning. Fuel is sold from the north quay until noon, and fresh water is \
    free at every berth. Please keep the walkways clear: the crane runs along the east side \
    on weekdays, and carts need the full width to pass.
    """

draw("article-with-photo.png", width: 880, height: 732) { bounds in
    article.draw(in: bounds)
    // The middle band of the photo, cropped to the illustration's shape.
    photo.draw(in: NSRect(x: 73, y: 322, width: 719, height: 222),
               from: NSRect(x: 0, y: 424, width: 1920, height: 593), operation: .copy, fraction: 1)
}

draw("card-over-photo.png", width: 1200, height: 800) { bounds in
    photo.draw(in: bounds)
    let card = NSRect(x: 120, y: 100, width: 960, height: 600)
    NSColor.white.setFill()
    NSBezierPath(roundedRect: card, xRadius: 16, yRadius: 16).fill()
    text("Visiting the harbour", in: NSRect(x: 170, y: 600, width: 860, height: 60), size: 40,
         weight: .bold)
    for y in [400, 220] {
        text(lorem, in: NSRect(x: 170, y: CGFloat(y), width: 860, height: 170), size: 22,
             color: NSColor(white: 0.2, alpha: 1))
    }
}

draw("photo-viewer.png", width: 960, height: 760) { bounds in
    NSColor(white: 0.93, alpha: 1).setFill()
    NSBezierPath(rect: bounds).fill()
    NSColor(white: 0.85, alpha: 1).setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 712, width: 960, height: 48)).fill()
    NSColor(white: 0.7, alpha: 1).setFill()
    for x in [16, 38, 60] {
        NSBezierPath(ovalIn: NSRect(x: CGFloat(x), y: 728, width: 14, height: 14)).fill()
    }
    text("harbour.jpg", in: NSRect(x: 420, y: 724, width: 300, height: 24), size: 15, weight: .semibold)
    photo.draw(in: NSRect(x: 16, y: 16, width: 928, height: 680))
}

draw("photo-caption.jpg", width: 1200, height: 900) { bounds in
    photo.draw(in: bounds)
    text("Cyclists crossing towards Poeldijk", in: NSRect(x: 40, y: 40, width: 1120, height: 60),
         size: 44, weight: .heavy, color: .white, shadow: true)
}
