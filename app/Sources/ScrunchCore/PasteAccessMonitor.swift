import AppKit

/// Keeps `PasteAccessState` current. The app refreshes it when the menu or Settings opens, when
/// it becomes active, before each hotkey run and when the clipboard changes. While access is
/// denied, automatic mode does not poll, so a slow timer reads the permission again until it
/// comes back. Reading `accessBehavior` never shows the macOS alert. It is read off the main
/// thread, on the pasteboard's queue, so a refresh never blocks the main thread on a write.
@MainActor
public final class PasteAccessMonitor {
    /// How often the permission is read again while denied. Rare, so it costs nothing.
    public static let recheckInterval: DispatchTimeInterval = .seconds(3)

    private let accessBehavior: @MainActor () async -> NSPasteboard.AccessBehavior
    private let recheckTimer: PollTimer
    private let onChange: @MainActor (PasteAccessState) -> Void

    public private(set) var state: PasteAccessState

    /// - Parameters:
    ///   - accessBehavior: the general pasteboard's `accessBehavior`.
    ///   - onChange: gets the new state each time it changes; not called for the first state,
    ///     which this initializer reads.
    public init(
        accessBehavior: @escaping @MainActor () async -> NSPasteboard.AccessBehavior,
        recheckTimer: PollTimer = DispatchPollTimer(interval: PasteAccessMonitor.recheckInterval, leeway: .seconds(1)),
        onChange: @escaping @MainActor (PasteAccessState) -> Void
    ) async {
        self.accessBehavior = accessBehavior
        self.recheckTimer = recheckTimer
        self.onChange = onChange
        state = PasteAccessState(await accessBehavior())
        updateRecheck()
    }

    /// Reads the permission again; calls `onChange` when it changed.
    public func refresh() async {
        let current = PasteAccessState(await accessBehavior())
        guard current != state else { return }
        state = current
        updateRecheck()
        onChange(current)
    }

    private func updateRecheck() {
        if state.canRead {
            recheckTimer.stop()
        } else {
            recheckTimer.startOnMainActor { [weak self] in
                Task { await self?.refresh() }
            }
        }
    }
}
