import Foundation

/// How long the result capsule stays (docs/design/README.md, "Result capsule"): `shownFor` from
/// each `restart`, held while the pointer, VoiceOver focus or a step of the minus button (#116) is
/// on it, or its Fit under menu (#121) is open. A hold does not start the time again when it
/// ends: the presenter calls `restart`, so a let-go capsule stays its full time.
@MainActor
public final class CapsuleTimeout {
    /// How long the capsule stays: the one duration the design note sets.
    public static let shownFor: Duration = .seconds(2)

    /// What keeps the capsule on screen.
    public enum Hold: Hashable, Sendable {
        case pointer
        case focus
        /// A step of the minus button is running (#116): its new size must still find the
        /// capsule, and the user can press again.
        case downscale
        /// The Fit under menu (#121) is open: the capsule must still be there when the user picks
        /// a size.
        case menu
    }

    /// Called when the time is over and nothing holds the capsule.
    public var onTimeout: (() -> Void)?
    public private(set) var holds: Set<Hold> = []

    private let sleep: @Sendable (Duration) async throws -> Void
    private var task: Task<Void, Never>?

    public init(clock: some Clock<Duration> = ContinuousClock()) {
        sleep = { try await clock.sleep(for: $0) }
    }

    /// Something holds the capsule, so it stays.
    public var isHeld: Bool { !holds.isEmpty }

    /// Turns `hold` on or off. Off does not start the time again: `restart` does.
    public func hold(_ hold: Hold, _ isOn: Bool) {
        if isOn { holds.insert(hold) } else { holds.remove(hold) }
        if isHeld { cancel() }
    }

    /// The time starts again; while held, it waits for the next `restart`.
    public func restart() {
        cancel()
        guard !isHeld else { return }
        task = Task { [weak self, sleep] in
            guard (try? await sleep(Self.shownFor)) != nil, !Task.isCancelled, let self, !isHeld else { return }
            task = nil
            onTimeout?()
        }
    }

    /// Stops the time: the capsule went, or Shrinking shows, which stays until its run ends.
    public func cancel() {
        task?.cancel()
        task = nil
    }
}
