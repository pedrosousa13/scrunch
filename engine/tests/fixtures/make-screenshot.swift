// Draws screenshot.png: a 2880×1800 (Retina 1440×900) screenshot-like image with a wallpaper
// gradient, two app windows, a sidebar, toolbar buttons, icons and anti-aliased text.
// Deterministic, so the fixture can be redrawn. Run: swift make-screenshot.swift screenshot.png
import AppKit

let width = 2880, height = 1800
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: width / 2, height: height / 2)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Points, origin at the top left.
func flip(_ r: NSRect) -> NSRect { NSRect(x: r.minX, y: 900 - r.maxY, width: r.width, height: r.height) }
func fill(_ r: NSRect, _ c: NSColor, radius: CGFloat = 0) {
    c.setFill()
    NSBezierPath(roundedRect: flip(r), xRadius: radius, yRadius: radius).fill()
}
func text(_ s: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 13, weight: NSFont.Weight = .regular,
          color: NSColor = .black) {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
    ]
    let a = NSAttributedString(string: s, attributes: attrs)
    a.draw(at: NSPoint(x: x, y: 900 - y - a.size().height))
}

// Wallpaper.
NSGradient(colors: [
    NSColor(srgbRed: 0.16, green: 0.30, blue: 0.62, alpha: 1),
    NSColor(srgbRed: 0.55, green: 0.33, blue: 0.70, alpha: 1),
    NSColor(srgbRed: 0.95, green: 0.55, blue: 0.40, alpha: 1),
])!.draw(in: NSRect(x: 0, y: 0, width: 1440, height: 900), angle: -35)

// Menu bar.
fill(NSRect(x: 0, y: 0, width: 1440, height: 24), NSColor(white: 1, alpha: 0.75))
for (i, item) in ["Finder", "File", "Edit", "View", "Go", "Window", "Help"].enumerated() {
    text(item, 40 + CGFloat(i) * 62, 4, weight: i == 0 ? .bold : .regular)
}
text("Fri 28 Nov  14:32", 1300, 4)

let lorem = """
    The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs. \
    How vexingly quick daft zebras jump! Sphinx of black quartz, judge my vow. \
    Scrunch shrinks the images you copy, so they paste smaller everywhere.
    """
let words = lorem.split(separator: " ")
func paragraph(_ x: CGFloat, _ y: CGFloat, width: CGFloat, lines: Int, seed: Int) {
    var w = seed
    for line in 0..<lines {
        var s = ""
        while s.count < Int(width / 6.6) { s += words[w % words.count] + " "; w += 7 }
        text(s, x, y + CGFloat(line) * 19, color: NSColor(white: 0.15, alpha: 1))
    }
}

func window(_ frame: NSRect, title: String, sidebar: Bool, seed: Int) {
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowBlurRadius = 30
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.shadowColor = NSColor(white: 0, alpha: 0.45)
    shadow.set()
    fill(frame, .white, radius: 12)
    NSGraphicsContext.restoreGraphicsState()
    fill(NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: 52), NSColor(white: 0.96, alpha: 1), radius: 12)
    for (i, c) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
        fill(NSRect(x: frame.minX + 20 + CGFloat(i) * 20, y: frame.minY + 20, width: 12, height: 12), c, radius: 6)
    }
    text(title, frame.minX + (sidebar ? 240 : 100), frame.minY + 17, size: 15, weight: .bold)
    for i in 0..<4 {
        fill(NSRect(x: frame.maxX - 180 + CGFloat(i) * 40, y: frame.minY + 13, width: 28, height: 26),
             NSColor(white: 0.88, alpha: 1), radius: 6)
    }
    var contentX = frame.minX + 24
    if sidebar {
        fill(NSRect(x: frame.minX, y: frame.minY + 52, width: 210, height: frame.height - 52),
             NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1))
        let items = ["Recents", "Applications", "Desktop", "Documents", "Downloads", "Pictures", "Music", "iCloud Drive"]
        for (i, item) in items.enumerated() {
            let y = frame.minY + 72 + CGFloat(i) * 28
            if i == 2 { fill(NSRect(x: frame.minX + 10, y: y - 4, width: 190, height: 26), NSColor.controlAccentColor.withAlphaComponent(0.25), radius: 6) }
            fill(NSRect(x: frame.minX + 20, y: y, width: 16, height: 16), NSColor.systemBlue, radius: 4)
            text(item, frame.minX + 44, y, color: NSColor(white: 0.2, alpha: 1))
        }
        contentX = frame.minX + 234
        // Icon grid.
        let colors: [NSColor] = [.systemBlue, .systemTeal, .systemOrange, .systemPink, .systemIndigo, .systemGreen]
        for i in 0..<12 {
            let x = contentX + CGFloat(i % 6) * 110, y = frame.minY + 80 + CGFloat(i / 6) * 120
            fill(NSRect(x: x + 15, y: y, width: 64, height: 64), colors[i % colors.count], radius: 14)
            text("File \(i + 1).png", x + 12, y + 72, size: 11)
        }
        paragraph(contentX, frame.minY + 340, width: frame.maxX - contentX - 24, lines: 9, seed: seed)
    } else {
        paragraph(contentX, frame.minY + 80, width: frame.width - 48, lines: 22, seed: seed)
    }
}

window(NSRect(x: 120, y: 90, width: 900, height: 600), title: "Documents", sidebar: true, seed: 3)
window(NSRect(x: 760, y: 260, width: 600, height: 560), title: "Notes.txt", sidebar: false, seed: 11)

// Dock.
fill(NSRect(x: 420, y: 820, width: 600, height: 68), NSColor(white: 1, alpha: 0.35), radius: 20)
for i in 0..<9 {
    let hue = CGFloat(i) / 9
    fill(NSRect(x: 436 + CGFloat(i) * 64, y: 828, width: 52, height: 52),
         NSColor(hue: hue, saturation: 0.7, brightness: 0.9, alpha: 1), radius: 12)
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
exit(0)
