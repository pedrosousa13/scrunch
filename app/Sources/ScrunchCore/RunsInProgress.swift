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
    /// Called when the first run starts, and when the last one ends: the glyph's fill and the
    /// Shrinking capsule start and stop with them.
    @ObservationIgnored private let onStart: @MainActor () -> Void
    @ObservationIgnored private let onEnd: @MainActor () -> Void

    public init(onStart: @escaping @MainActor () -> Void = {}, onEnd: @escaping @MainActor () -> Void = {}) {
        self.onStart = onStart
        self.onEnd = onEnd
    }

    public var isRunning: Bool { count > 0 }

    /// A run started. True when no other was in progress: the fill starts.
    @discardableResult
    public func start() -> Bool {
        count += 1
        guard count == 1 else { return false }
        onStart()
        return true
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
        onEnd()
        return true
    }

    /// The run `run` does: it starts now, and ends once `run` ends and `finish` has its result,
    /// whatever its end, a Cancel included (#133).
    @discardableResult
    public func track<Result: Sendable>(
        _ run: Task<Result, Never>, finish: @escaping @MainActor (Result) -> Void
    ) -> Task<Void, Never> {
        start()
        return Task {
            defer { end() }
            finish(await run.value)
        }
    }
}
