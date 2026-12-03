import Observation

/// One clipboard run at a time, shared by the hotkey and automatic mode.
@MainActor
@Observable
public final class RunGate {
    public private(set) var isRunning = false
    /// Called when a run starts, and when it ends: once each per run, also when its task is
    /// cancelled. The glyph's working state and the Shrinking capsule follow them (#64).
    @ObservationIgnored private let onStart: @MainActor () -> Void
    @ObservationIgnored private let onEnd: @MainActor () -> Void

    public init(onStart: @escaping @MainActor () -> Void = {}, onEnd: @escaping @MainActor () -> Void = {}) {
        self.onStart = onStart
        self.onEnd = onEnd
    }

    /// Starts `work` in a new task, or returns nil when a run is already in progress.
    /// The gate stays closed until `work` returns, even when its task is cancelled.
    @discardableResult
    public func start(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        isRunning = true
        onStart()
        return Task {
            await work()
            isRunning = false
            onEnd()
        }
    }
}
