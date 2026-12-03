import AppKit
import ScrunchCore

/// Fills the menu bar glyph from the bottom up while a run is in progress (#72). `MenuBarExtra`
/// draws its label as a still image, so the fill is a state the image is drawn in: each time the
/// next pixel row is due (`MenuBarGlyph.fill`), `update` gets the new fill and the label draws its
/// image again. No animation, duration or curve of our own (docs/design/README.md, "System motion
/// only"). With Reduce Motion the glyph is half filled for the whole run.
@MainActor
final class GlyphFill {
    private var task: Task<Void, Never>?

    /// Starts a run's fill: `update` gets it at once, then each time it changes, until `stop`.
    func start(_ update: @escaping @MainActor (CGFloat) -> Void) {
        task?.cancel()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // The finest scale the glyph may be drawn at, so no row is missed on any display.
        let rows = MenuBarGlyph.fillRows(scale: NSScreen.screens.map(\.backingScaleFactor).max() ?? 2)
        task = Task {
            let clock = ContinuousClock()
            let start = clock.now
            while !Task.isCancelled {
                let fill = MenuBarGlyph.fill(from: start, to: clock.now, rows: rows, reduceMotion: reduceMotion)
                update(fill.fraction)
                guard let next = fill.next, (try? await clock.sleep(until: next)) != nil else { return }
            }
        }
    }

    /// The run ended: no more updates.
    func stop() {
        task?.cancel()
        task = nil
    }
}
