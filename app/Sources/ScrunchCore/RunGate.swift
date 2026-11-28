import Observation

/// One clipboard run at a time, shared by the hotkey and automatic mode.
@MainActor
@Observable
public final class RunGate {
    public private(set) var isRunning = false

    public init() {}

    /// Starts `work` in a new task, or returns nil when a run is already in progress.
    /// The gate stays closed until `work` returns, even when its task is cancelled.
    @discardableResult
    public func start(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        isRunning = true
        return Task {
            await work()
            isRunning = false
        }
    }
}
