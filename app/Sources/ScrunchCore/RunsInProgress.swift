import CoreGraphics
import Observation

/// The runs in progress (#72, #172): the hotkey's, automatic mode's, and each drop queued or
/// running. The menu bar glyph fills while any is, and the menu shows Cancel Shrinking. Once the
/// last one ends, whatever its end, a Cancel included (#133), the fill is 0.
@MainActor
@Observable
public final class RunsInProgress {
    private var count = 0
    /// How much of the glyph is filled: 0 when no run is in progress.
    public private(set) var fill: CGFloat = 0

    public init() {}

    public var isRunning: Bool { count > 0 }

    /// A run started. True when no other was in progress: the fill starts.
    @discardableResult
    public func start() -> Bool {
        count += 1
        return count == 1
    }

    /// The run's fill moved on (`MenuBarGlyph.fill`). Ignored when no run is in progress.
    public func setFill(_ fraction: CGFloat) {
        if isRunning { fill = fraction }
    }

    /// A run ended. True when it was the last: the fill is back to 0.
    @discardableResult
    public func end() -> Bool {
        count -= 1
        guard count == 0 else { return false }
        fill = 0
        return true
    }
}
