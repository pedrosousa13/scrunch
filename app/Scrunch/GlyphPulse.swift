import AppKit

/// Pulses the menu bar glyph while a run is in progress (#64). `MenuBarExtra` draws its label
/// as a still image, so SwiftUI symbol effects do not reach it: the status item's button fades
/// down and back with AppKit's default animation, again and again, until the run ends. No
/// duration or curve of our own (docs/design/README.md, "System motion only"). The glyph's
/// dimmed look is in the image, so it is the same when the pulse stops.
@MainActor
final class GlyphPulse {
    /// How far the button fades at the low point of a pulse.
    private static let lowAlpha: CGFloat = 0.35

    /// Pulse while true. Turned off, the pulse goes back up to full and stops there.
    var isActive = false {
        didSet { if isActive && !isAnimating { pulse(down: true) } }
    }
    private var isAnimating = false

    private func pulse(down: Bool) {
        // No status item: the menu bar icon is hidden (#23).
        guard let button = Self.statusButton() else {
            isAnimating = false
            return
        }
        isAnimating = true
        NSAnimationContext.runAnimationGroup { _ in
            button.animator().alphaValue = down ? Self.lowAlpha : 1
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if down || self.isActive {
                    self.pulse(down: !down)
                } else {
                    self.isAnimating = false
                }
            }
        }
    }

    /// The button of Scrunch's status item, in the status bar window `MenuBarExtra` makes.
    private static func statusButton() -> NSStatusBarButton? {
        let window = NSApp.windows.first { $0.className == "NSStatusBarWindow" }
        return window?.contentView.flatMap(find)
    }

    private static func find(_ view: NSView) -> NSStatusBarButton? {
        if let button = view as? NSStatusBarButton { return button }
        return view.subviews.lazy.compactMap(find).first
    }
}
