// Draws the screenshots/ fixtures (#29): real AppKit and SwiftUI windows, rendered offscreen at
// 1x and 2x. Nothing is captured from the screen: each window is built here, never shown, and
// drawn with cacheDisplay. The text and numbers are made up; there is no personal data.
// Run from this folder: swift make-app-screenshots.swift screenshots
//
// The windows are inactive (gray traffic lights), as in a screenshot of a window behind
// another. The rounded corners are filled with gray, so every image is opaque, like a region
// screenshot (⌘⇧4 and drag). Fonts and controls come from the macOS that runs this, so a rerun
// on another version can differ slightly.
import AppKit
import Charts
import SwiftUI

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1])
_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)

// MARK: - Rendering

func makeWindow(_ title: String, width: CGFloat, height: CGFloat, dark: Bool = false) -> NSWindow {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: width, height: height),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = title
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    return window
}

/// Draws the whole window, title bar included, on an opaque backdrop at `scale` and writes a PNG.
func render(_ window: NSWindow, name: String) {
    window.layoutIfNeeded()
    window.displayIfNeeded()
    let frameView = window.contentView!.superview!
    let bounds = frameView.bounds
    for scale in [1, 2] {
        let (w, h) = (Int(bounds.width) * scale, Int(bounds.height) * scale)
        func bitmap() -> NSBitmapImageRep {
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = bounds.size
            return rep
        }
        let windowRep = bitmap()
        frameView.cacheDisplay(in: bounds, to: windowRep)
        let rep = bitmap()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(white: 0.5, alpha: 1).setFill()
        bounds.fill()
        windowRep.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        let url = outputDir.appendingPathComponent("\(name)@\(scale)x.png")
        try! rep.representation(using: .png, properties: [:])!.write(to: url)
        print("\(url.path): \(w) × \(h)")
    }
}

func label(_ s: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let field = NSTextField(labelWithString: s)
    field.font = .systemFont(ofSize: size, weight: weight)
    field.textColor = color
    return field
}

func symbol(_ name: String, color: NSColor) -> NSImageView {
    let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil)!)
    view.contentTintColor = color
    view.symbolConfiguration = .init(pointSize: 14, weight: .regular)
    return view
}

/// A source-list sidebar: rows of symbol and title, one of them selected.
func sidebar(_ items: [(String, String)], selected: Int, width: CGFloat) -> NSView {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 2
    stack.edgeInsets = NSEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
    for (i, (icon, title)) in items.enumerated() {
        let row = NSStackView(views: [symbol(icon, color: i == selected ? .white : .controlAccentColor), label(title, color: i == selected ? .white : .labelColor)])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        row.wantsLayer = true
        if i == selected {
            row.layer!.backgroundColor = NSColor.systemBlue.cgColor
            row.layer!.cornerRadius = 6
        }
        row.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: width - 20).isActive = true
    }
    let effect = NSVisualEffectView()
    effect.material = .sidebar
    effect.blendingMode = .behindWindow
    effect.state = .active
    stack.translatesAutoresizingMaskIntoConstraints = false
    effect.addSubview(stack)
    NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: effect.topAnchor),
        stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
    ])
    return effect
}

/// Puts `side` (fixed width) and `main` side by side, filling the window.
func split(_ window: NSWindow, side: NSView, sideWidth: CGFloat, main: NSView) {
    let content = window.contentView!
    for view in [side, main] {
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
    }
    let divider = NSBox()
    divider.boxType = .separator
    divider.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(divider)
    NSLayoutConstraint.activate([
        // Keep the window its size: auto layout would shrink it to fit the content.
        content.widthAnchor.constraint(equalToConstant: content.bounds.width),
        content.heightAnchor.constraint(equalToConstant: content.bounds.height),
        side.leadingAnchor.constraint(equalTo: content.leadingAnchor),
        side.topAnchor.constraint(equalTo: content.topAnchor),
        side.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        side.widthAnchor.constraint(equalToConstant: sideWidth),
        divider.leadingAnchor.constraint(equalTo: side.trailingAnchor),
        divider.topAnchor.constraint(equalTo: content.topAnchor),
        divider.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        divider.widthAnchor.constraint(equalToConstant: 1),
        main.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
        main.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        main.topAnchor.constraint(equalTo: content.topAnchor),
        main.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
}

func textView(_ text: NSAttributedString, background: NSColor, inset: NSSize) -> NSScrollView {
    let scroll = NSTextView.scrollableTextView()
    let view = scroll.documentView as! NSTextView
    view.textStorage!.setAttributedString(text)
    view.backgroundColor = background
    view.textContainerInset = inset
    view.isEditable = false
    scroll.drawsBackground = true
    scroll.backgroundColor = background
    scroll.hasVerticalScroller = false
    return scroll
}

// MARK: - Settings form

func settingsWindow() -> NSWindow {
    let window = makeWindow("General", width: 820, height: 600)
    let side = sidebar([
        ("gearshape", "General"), ("paintbrush", "Appearance"), ("bell.badge", "Notifications"),
        ("lock", "Privacy"), ("keyboard", "Shortcuts"), ("arrow.triangle.2.circlepath", "Sync"),
        ("externaldrive", "Storage"), ("wrench.and.screwdriver", "Advanced"),
    ], selected: 0, width: 220)

    func popup(_ items: [String], _ selected: Int) -> NSPopUpButton {
        let button = NSPopUpButton()
        button.addItems(withTitles: items)
        button.selectItem(at: selected)
        return button
    }
    func toggle(_ on: Bool) -> NSSwitch {
        let s = NSSwitch()
        s.state = on ? .on : .off
        return s
    }
    let slider = NSSlider(value: 0.65, minValue: 0, maxValue: 1, target: nil, action: nil)
    slider.numberOfTickMarks = 11
    slider.widthAnchor.constraint(equalToConstant: 260).isActive = true
    let field = NSTextField(string: "~/Documents/Projects")
    field.widthAnchor.constraint(equalToConstant: 260).isActive = true
    let segmented = NSSegmentedControl(labels: ["Light", "Dark", "Auto"], trackingMode: .selectOne, target: nil, action: nil)
    segmented.selectedSegment = 2
    let check1 = NSButton(checkboxWithTitle: "Show status in the menu bar", target: nil, action: nil)
    check1.state = .on
    let check2 = NSButton(checkboxWithTitle: "Play a sound when a task finishes", target: nil, action: nil)
    let radio1 = NSButton(radioButtonWithTitle: "Every hour", target: nil, action: nil)
    let radio2 = NSButton(radioButtonWithTitle: "Every day", target: nil, action: nil)
    radio2.state = .on
    let radios = NSStackView(views: [radio1, radio2])
    radios.orientation = .vertical
    radios.alignment = .leading

    let rows: [(String, NSView)] = [
        ("Open at login:", toggle(true)),
        ("Appearance:", segmented),
        ("Default folder:", field),
        ("New documents:", popup(["Blank page", "From template", "Last used"], 0)),
        ("Text size:", slider),
        ("Check for changes:", radios),
        ("Language:", popup(["System default", "English", "Deutsch", "Français", "日本語"], 0)),
        ("Notifications:", check1),
        ("", check2),
        ("Background refresh:", toggle(false)),
    ]
    let grid = NSGridView(views: rows.map { [label($0.0), $0.1] })
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    grid.rowSpacing = 14
    grid.columnSpacing = 10

    let reset = NSButton(title: "Restore Defaults", target: nil, action: nil)
    let help = NSButton(title: "", target: nil, action: nil)
    help.bezelStyle = .helpButton
    let note = label("Changes apply to new windows. Open windows keep their current settings until you reopen them.", size: 11, color: .secondaryLabelColor)
    note.preferredMaxLayoutWidth = 480
    note.lineBreakMode = .byWordWrapping
    let buttons = NSStackView(views: [reset, help])

    let main = NSStackView(views: [label("General", size: 20, weight: .bold), grid, note, buttons])
    main.orientation = .vertical
    main.alignment = .leading
    main.spacing = 18
    main.edgeInsets = NSEdgeInsets(top: 24, left: 32, bottom: 24, right: 32)
    main.setHuggingPriority(.defaultLow, for: .vertical)
    let container = NSView()
    main.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(main)
    NSLayoutConstraint.activate([
        main.topAnchor.constraint(equalTo: container.topAnchor),
        main.leadingAnchor.constraint(equalTo: container.leadingAnchor),
    ])
    split(window, side: side, sideWidth: 220, main: container)
    return window
}

// MARK: - Code editor

let sampleCode = """
    //! A small LRU cache with a fixed capacity.

    use std::collections::HashMap;
    use std::hash::Hash;

    /// Keeps the most recently used entries, up to `capacity`.
    pub struct LruCache<K, V> {
        capacity: usize,
        map: HashMap<K, (V, u64)>,
        clock: u64,
    }

    impl<K: Hash + Eq + Clone, V> LruCache<K, V> {
        pub fn new(capacity: usize) -> Self {
            assert!(capacity > 0, "capacity must be positive");
            Self { capacity, map: HashMap::with_capacity(capacity), clock: 0 }
        }

        /// Returns the value and marks it as used.
        pub fn get(&mut self, key: &K) -> Option<&V> {
            self.clock += 1;
            let clock = self.clock;
            self.map.get_mut(key).map(|(value, used)| {
                *used = clock;
                &*value
            })
        }

        /// Inserts a value. When full, drops the least recently used entry first.
        pub fn insert(&mut self, key: K, value: V) {
            if self.map.len() == self.capacity && !self.map.contains_key(&key) {
                let oldest = self
                    .map
                    .iter()
                    .min_by_key(|(_, (_, used))| *used)
                    .map(|(k, _)| k.clone());
                if let Some(oldest) = oldest {
                    self.map.remove(&oldest);
                }
            }
            self.clock += 1;
            self.map.insert(key, (value, self.clock));
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn drops_the_least_recently_used_entry() {
            let mut cache = LruCache::new(2);
            cache.insert("a", 1);
            cache.insert("b", 2);
            assert_eq!(cache.get(&"a"), Some(&1));
            cache.insert("c", 3);
            assert_eq!(cache.get(&"b"), None);
        }
    }
    """

func highlighted(_ code: String, dark: Bool) -> NSAttributedString {
    let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    let plain: NSColor = dark ? NSColor(white: 0.88, alpha: 1) : NSColor(white: 0.12, alpha: 1)
    let keyword = NSColor(srgbRed: 0.61, green: 0.14, blue: 0.58, alpha: 1)
    let type = NSColor(srgbRed: 0.11, green: 0.43, blue: 0.53, alpha: 1)
    let string = NSColor(srgbRed: 0.77, green: 0.10, blue: 0.09, alpha: 1)
    let comment = NSColor(srgbRed: 0.36, green: 0.42, blue: 0.47, alpha: 1)
    let number = NSColor(srgbRed: 0.11, green: 0.0, blue: 0.81, alpha: 1)
    let result = NSMutableAttributedString(string: code, attributes: [.font: font, .foregroundColor: plain])
    let ns = code as NSString
    func color(_ pattern: String, _ c: NSColor) {
        let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        for m in regex.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
            result.addAttribute(.foregroundColor, value: c, range: m.range)
        }
    }
    color(#"\b(pub|struct|impl|fn|let|mut|use|mod|if|let|self|Self|return|for|in|match|Some|None)\b"#, keyword)
    color(#"\b[A-Z][A-Za-z]+\b"#, type)
    color(#"\b\d+\b"#, number)
    color(#""[^"]*""#, string)
    color(#"//.*$"#, comment)
    return result
}

func codeWindow() -> NSWindow {
    let window = makeWindow("lru.rs — cache", width: 900, height: 680)
    let side = sidebar([
        ("folder", "cache"), ("doc.text", "Cargo.toml"), ("folder", "src"), ("swift", "lib.rs"),
        ("doc.plaintext", "lru.rs"), ("doc.plaintext", "stats.rs"), ("folder", "tests"),
        ("doc.plaintext", "eviction.rs"), ("doc.text", "README.md"),
    ], selected: 4, width: 200)
    let lines = sampleCode.split(separator: "\n", omittingEmptySubsequences: false).count
    let numbers = (1...lines).map { String($0) }.joined(separator: "\n")
    let gutterText = NSMutableAttributedString(string: numbers, attributes: [
        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor,
        .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }(),
    ])
    let gutter = textView(gutterText, background: NSColor(white: 0.97, alpha: 1), inset: NSSize(width: 4, height: 10))
    let code = textView(highlighted(sampleCode, dark: false), background: .white, inset: NSSize(width: 10, height: 10))
    let status = label("Ln 31, Col 18    Spaces: 4    UTF-8    LF    Rust", size: 11, color: .secondaryLabelColor)
    let editor = NSView()
    for view in [gutter, code, status] {
        view.translatesAutoresizingMaskIntoConstraints = false
        editor.addSubview(view)
    }
    NSLayoutConstraint.activate([
        gutter.leadingAnchor.constraint(equalTo: editor.leadingAnchor),
        gutter.topAnchor.constraint(equalTo: editor.topAnchor),
        gutter.bottomAnchor.constraint(equalTo: editor.bottomAnchor, constant: -24),
        gutter.widthAnchor.constraint(equalToConstant: 44),
        code.leadingAnchor.constraint(equalTo: gutter.trailingAnchor),
        code.trailingAnchor.constraint(equalTo: editor.trailingAnchor),
        code.topAnchor.constraint(equalTo: editor.topAnchor),
        code.bottomAnchor.constraint(equalTo: gutter.bottomAnchor),
        status.trailingAnchor.constraint(equalTo: editor.trailingAnchor, constant: -12),
        status.bottomAnchor.constraint(equalTo: editor.bottomAnchor, constant: -5),
    ])
    split(window, side: side, sideWidth: 200, main: editor)
    return window
}

// MARK: - Chart

struct Sale: Identifiable {
    let month: Int, region: String, value: Double
    var id: String { "\(region)\(month)" }
}

/// Made-up numbers from a fixed formula, so every run draws the same chart.
let sales: [Sale] = ["North", "South", "West"].enumerated().flatMap { r, region in
    (1...12).map { m in
        Sale(month: m, region: region, value: 40 + Double(r) * 18 + Double(m) * (3 + Double(r)) + sin(Double(m + r * 4)) * 9)
    }
}

struct Dashboard: View {
    let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                tile("Revenue", "$1.28M", "+12.4%")
                tile("Orders", "18,412", "+6.1%")
                tile("Avg. order", "$69.50", "−1.8%")
                tile("Returns", "2.3%", "−0.4 pt")
            }
            Text("Monthly revenue by region (k$)").font(.headline)
            Chart(sales) {
                LineMark(x: .value("Month", $0.month), y: .value("Revenue", $0.value))
                    .foregroundStyle(by: .value("Region", $0.region))
                    .symbol(by: .value("Region", $0.region))
                    .interpolationMethod(.catmullRom)
            }
            .chartXAxis { AxisMarks(values: Array(1...12)) { v in
                AxisGridLine(); AxisValueLabel(months[(v.as(Int.self) ?? 1) - 1]) } }
            .frame(height: 230)
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading) {
                    Text("Orders per quarter").font(.headline)
                    Chart(sales.filter { $0.month % 3 == 0 }) {
                        BarMark(x: .value("Quarter", "Q\($0.month / 3)"), y: .value("Orders", $0.value * 40))
                            .foregroundStyle(by: .value("Region", $0.region))
                            .position(by: .value("Region", $0.region))
                    }
                    .frame(height: 170)
                }
                VStack(alignment: .leading) {
                    Text("Share of revenue").font(.headline)
                    Chart(["North", "South", "West"], id: \.self) { region in
                        SectorMark(angle: .value("Share", sales.filter { $0.region == region }.map(\.value).reduce(0, +)),
                                   innerRadius: .ratio(0.55), angularInset: 1.5)
                            .foregroundStyle(by: .value("Region", region))
                    }
                    .frame(height: 170)
                }
            }
        }
        .padding(24)
        .frame(width: 960, height: 660, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    func tile(_ title: String, _ value: String, _ change: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.title2.bold())
            Text(change).font(.caption).foregroundStyle(change.hasPrefix("+") ? .green : .red)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }
}

func chartWindow() -> NSWindow {
    let window = makeWindow("Sales Overview", width: 960, height: 660)
    let host = NSHostingView(rootView: Dashboard())
    host.frame = window.contentView!.bounds
    host.autoresizingMask = [.width, .height]
    window.contentView!.addSubview(host)
    return window
}

// MARK: - Article

/// A soft landscape drawn in code, standing in for a photo in the article.
func illustration(width: CGFloat, height: CGFloat) -> NSImage {
    NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
        NSGradient(starting: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.93, alpha: 1),
                   ending: NSColor(srgbRed: 0.98, green: 0.86, blue: 0.70, alpha: 1))!.draw(in: rect, angle: -90)
        NSColor(srgbRed: 1, green: 0.95, blue: 0.75, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: width * 0.7, y: height * 0.55, width: 60, height: 60)).fill()
        for (i, shade) in [0.42, 0.33, 0.24].enumerated() {
            let hills = NSBezierPath()
            hills.move(to: .zero)
            for x in stride(from: 0, through: width, by: 4) {
                let y = height * (0.45 - CGFloat(i) * 0.12) + sin(x / (60 + CGFloat(i) * 25) + CGFloat(i)) * 22
                hills.line(to: NSPoint(x: x, y: y))
            }
            hills.line(to: NSPoint(x: width, y: 0))
            hills.close()
            NSColor(srgbRed: 0.2, green: shade + 0.2, blue: 0.3, alpha: 1).setFill()
            hills.fill()
        }
        return true
    }
}

func articleWindow() -> NSWindow {
    let window = makeWindow("Reader", width: 880, height: 700)
    let toolbar = NSStackView(views: [
        symbol("chevron.left", color: .secondaryLabelColor), symbol("chevron.right", color: .tertiaryLabelColor),
        { let f = NSTextField(string: "example.com/journal/slow-mornings"); f.isBezeled = true; f.bezelStyle = .roundedBezel
          f.widthAnchor.constraint(equalToConstant: 520).isActive = true; return f }(),
        symbol("square.and.arrow.up", color: .secondaryLabelColor), symbol("plus", color: .secondaryLabelColor),
    ])
    toolbar.spacing = 14
    toolbar.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)

    let body = NSMutableAttributedString()
    func add(_ s: String, _ font: NSFont, _ color: NSColor = .labelColor, spacing: CGFloat = 14, indent: CGFloat = 0) {
        let p = NSMutableParagraphStyle()
        p.paragraphSpacing = spacing
        p.lineSpacing = 4
        p.firstLineHeadIndent = indent
        p.headIndent = indent
        body.append(NSAttributedString(string: s + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p]))
    }
    let serif = NSFont(name: "New York", size: 16) ?? NSFont(name: "Georgia", size: 16) ?? .systemFont(ofSize: 16)
    add("JOURNAL · 6 MIN READ", .systemFont(ofSize: 11, weight: .semibold), .systemOrange, spacing: 6)
    add("The case for slow mornings", .systemFont(ofSize: 30, weight: .bold), spacing: 8)
    add("Starting the day without a screen changes more than you would think.", .systemFont(ofSize: 17), .secondaryLabelColor, spacing: 18)
    let attachment = NSTextAttachment()
    attachment.image = illustration(width: 720, height: 220)
    body.append(NSAttributedString(attachment: attachment))
    add("", .systemFont(ofSize: 6), spacing: 2)
    add("Hills at first light. Illustration drawn for this page.", .systemFont(ofSize: 11), .secondaryLabelColor, spacing: 16)
    add("Most of us reach for a phone before our feet touch the floor. The first thing the brain takes in is a list of things other people want: messages, headlines, reminders. By the time the kettle boils, the day has been planned by someone else.", serif)
    add("A slow morning is not about waking up later. It is about keeping the first half hour for yourself: a walk, a page of a book, a cup of tea drunk while it is still hot. Small habits, repeated, make room for the larger ones.", serif)
    add("“The quiet hour before the inbox is the most productive one I have.”", NSFont(name: "New York Italic", size: 18) ?? .systemFont(ofSize: 18), .systemIndigo, indent: 24)
    add("Three things to try this week", .systemFont(ofSize: 20, weight: .semibold), spacing: 8)
    add("•  Leave the phone in another room overnight.\n•  Write three lines in a notebook before reading anything.\n•  Step outside for five minutes, whatever the weather.", serif)

    let reader = textView(body, background: .textBackgroundColor, inset: NSSize(width: 70, height: 24))
    let content = window.contentView!
    for view in [toolbar, reader] {
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
    }
    NSLayoutConstraint.activate([
        content.widthAnchor.constraint(equalToConstant: content.bounds.width),
        content.heightAnchor.constraint(equalToConstant: content.bounds.height),
        toolbar.topAnchor.constraint(equalTo: content.topAnchor),
        toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
        reader.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
        reader.leadingAnchor.constraint(equalTo: content.leadingAnchor),
        reader.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        reader.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
    return window
}

// MARK: - Dark mode file list

final class Files: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let rows: [(String, String, String, String)] = [
        ("folder.fill", "Design Assets", "--", "Folder"), ("doc.richtext", "Quarterly Plan.pages", "1.2 MB", "Pages Document"),
        ("tablecells", "Budget 2027.numbers", "348 KB", "Numbers Spreadsheet"), ("photo", "Mountain Lake.heic", "3.8 MB", "HEIF Image"),
        ("doc.text", "Meeting Notes.txt", "4 KB", "Plain Text"), ("film", "Product Demo.mov", "86.4 MB", "QuickTime Movie"),
        ("doc.zipper", "Archive.zip", "12.9 MB", "ZIP Archive"), ("music.note", "Theme Draft.m4a", "5.1 MB", "Apple MPEG-4 Audio"),
        ("photo", "Icon Sketch.png", "642 KB", "PNG Image"), ("doc.text", "Release Checklist.md", "9 KB", "Markdown"),
        ("folder.fill", "Invoices", "--", "Folder"), ("chevron.left.forwardslash.chevron.right", "index.html", "18 KB", "HTML Text"),
        ("doc.richtext", "Style Guide.pdf", "2.6 MB", "PDF Document"), ("photo", "Banner Wide.jpg", "1.1 MB", "JPEG Image"),
        ("folder.fill", "Old Drafts", "--", "Folder"), ("doc.text", "Changelog.txt", "21 KB", "Plain Text"),
    ]
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let cell = NSTableCellView()
        let text = label(column!.identifier.rawValue == "name" ? r.1 : column!.identifier.rawValue == "size" ? r.2 : column!.identifier.rawValue == "kind" ? r.3 : "28 Nov 2026 at \(9 + row % 9):\(10 + row * 3)", color: column!.identifier.rawValue == "name" ? .labelColor : .secondaryLabelColor)
        var views: [NSView] = [text]
        if column!.identifier.rawValue == "name" { views.insert(symbol(r.0, color: r.0.hasPrefix("folder") ? .systemCyan : .secondaryLabelColor), at: 0) }
        let stack = NSStackView(views: views)
        stack.spacing = 6
        stack.frame = NSRect(x: 4, y: 2, width: column!.width - 8, height: 20)
        cell.addSubview(stack)
        return cell
    }
}

let files = Files()

func darkWindow() -> NSWindow {
    let window = makeWindow("Documents", width: 900, height: 560, dark: true)
    let side = sidebar([
        ("clock", "Recents"), ("square.grid.2x2", "Applications"), ("menubar.dock.rectangle", "Desktop"),
        ("doc", "Documents"), ("arrow.down.circle", "Downloads"), ("icloud", "iCloud Drive"),
        ("externaldrive", "Backup Disk"), ("tag", "Red"), ("tag", "Green"),
    ], selected: 3, width: 200)
    let table = NSTableView()
    for (id, title, width) in [("name", "Name", 240.0), ("date", "Date Modified", 180.0), ("size", "Size", 70.0), ("kind", "Kind", 170.0)] {
        let column = NSTableColumn(identifier: .init(id))
        column.title = title
        column.width = width
        table.addTableColumn(column)
    }
    table.style = .inset
    table.usesAlternatingRowBackgroundColors = true
    table.rowHeight = 24
    table.dataSource = files
    table.delegate = files
    table.selectRowIndexes([4], byExtendingSelection: false)
    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.hasVerticalScroller = false
    table.reloadData()
    let footer = label("16 items, 412.6 GB available", size: 11, color: .secondaryLabelColor)
    let main = NSStackView(views: [scroll, footer])
    main.orientation = .vertical
    main.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6, right: 0)
    split(window, side: side, sideWidth: 200, main: main)
    window.layoutIfNeeded()
    table.layoutSubtreeIfNeeded()
    return window
}

// MARK: - Main

try! FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
render(settingsWindow(), name: "settings")
render(codeWindow(), name: "code")
render(chartWindow(), name: "chart")
render(articleWindow(), name: "article")
render(darkWindow(), name: "dark")
exit(0)
