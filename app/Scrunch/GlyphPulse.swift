import AppKit
import ScrunchCore

/// Pulses the menu bar glyph while a run is in progress (#64). `MenuBarExtra` draws its label
/// as a still image, so SwiftUI symbol effects do not reach it: the status item's button fades
/// down and back with AppKit's default animation, again and again, until the run ends. No
/// duration or curve of our own (docs/design/README.md, "System motion only"). With Reduce
/// Motion the button holds the low point instead of pulsing. Increase Contrast fades it less
/// (`MenuBarGlyph.workingAlpha`). The glyph's dimmed look is in the image, so it is the same when
/// the pulse stops, and the button always goes back to full opacity then.
@MainActor
final class GlyphPulse {
    /// Pulse while true.
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            if isActive { start() } else { stop() }
        }
    }
    /// The button the pulse fades, found when it starts.
    private var button: NSStatusBarButton?
    /// Changes at each start and stop, so a half-pulse from an earlier pulse ends its loop.
    private var generation = 0

    private func start() {
        generation += 1
        // No status item: the menu bar icon is hidden (#23).
        guard let button = Self.statusButton() else { return }
        self.button = button
        let workspace = NSWorkspace.shared
        let low = MenuBarGlyph.workingAlpha(increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast)
        if workspace.accessibilityDisplayShouldReduceMotion {
            button.alphaValue = low
        } else {
            fade(button, down: true, low: low, generation: generation)
        }
    }

    private func stop() {
        generation += 1
        // Through the animator, so a half-pulse still running eases back instead of jumping.
        button?.animator().alphaValue = 1
        button = nil
    }

    /// One half of a pulse; the next half starts when it ends, while the pulse is the same one
    /// and its button is still in the menu bar.
    private func fade(_ button: NSStatusBarButton, down: Bool, low: CGFloat, generation: Int) {
        NSAnimationContext.runAnimationGroup { _ in
            button.animator().alphaValue = down ? low : 1
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation else { return }
                guard button.window != nil else {
                    self.stop()
                    return
                }
                self.fade(button, down: !down, low: low, generation: generation)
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
