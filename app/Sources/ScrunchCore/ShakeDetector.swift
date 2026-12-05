import Foundation

/// Finds a shake of the pointer during a drag (#104): quick left-right reversals. No AppKit: the
/// app feeds it the pointer's position while a drag is in progress.
///
/// A reversal counts when the pointer goes back at least `minimumDistance` from the farthest
/// point it reached in one direction; smaller moves are jitter. A shake is `reversals`
/// reversals within `window`. A normal drag goes mostly one way, overshoots once at most, and
/// does not reverse three times in half a second.
public struct ShakeDetector: Equatable, Sendable {
    /// Reversals that make a shake.
    public static let reversals = 3
    /// How far, in points, the pointer must go back for a reversal to count.
    public static let minimumDistance: CGFloat = 30
    /// The time, in seconds, in which the reversals must happen.
    public static let window: TimeInterval = 0.5

    /// The farthest x the pointer reached in the direction it moves, or its first x.
    private var extreme: CGFloat?
    /// +1 right, -1 left, 0 not yet known.
    private var direction: CGFloat = 0
    /// When each recent reversal happened, oldest first.
    private var reversalTimes: [TimeInterval] = []

    public init() {}

    /// The pointer is at `point` at `time`, in seconds. Returns true when this move completes a
    /// shake; the detector then starts over, so a longer shake reports once per shake.
    public mutating func pointerMoved(to point: CGPoint, at time: TimeInterval) -> Bool {
        let x = point.x
        guard let extreme else {
            self.extreme = x
            return false
        }
        let delta = x - extreme
        if direction == 0 {
            if abs(delta) >= Self.minimumDistance {
                direction = delta > 0 ? 1 : -1
                self.extreme = x
            }
            return false
        }
        if delta * direction > 0 {
            // Farther the same way.
            self.extreme = x
            return false
        }
        guard abs(delta) >= Self.minimumDistance else { return false }
        direction = -direction
        self.extreme = x
        reversalTimes.append(time)
        reversalTimes.removeAll { time - $0 > Self.window }
        guard reversalTimes.count >= Self.reversals else { return false }
        self = ShakeDetector()
        self.extreme = x
        return true
    }
}
