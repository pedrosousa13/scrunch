import Foundation

/// Whether a new file of a **Watched folder** is complete (#108, #124): its size and modification
/// date have stayed the same for `settleTime`, and it has bytes. A screen recording or a copy
/// still being written keeps changing, so it is not. No clock and no file system of its own: the
/// caller passes each look at the file, and looks again at `next`.
public struct SettlingFile<Instant: InstantProtocol>: Sendable where Instant.Duration == Duration {
    /// How long a file's size and modification date must stay the same.
    public static var settleTime: Duration { .seconds(1) }

    /// How long an empty file that stays empty is looked at: after that, `next` is nil, so a
    /// stray empty file cannot keep Scrunch busy.
    public static var emptyFileTime: Duration { .seconds(60) }

    private var size: Int64
    private var modified: Date
    /// Since when the file has looked the same; moves on while an empty file waits for bytes.
    private var since: Instant
    /// Since when the file has not changed.
    private var unchangedSince: Instant

    /// A new file, as it looks `now`.
    public init(size: Int64, modified: Date, at now: Instant) {
        self.size = size
        self.modified = modified
        since = now
        unchangedSince = now
    }

    /// Looks at the file again `now`: true once it is complete. A change starts the wait again.
    public mutating func isComplete(size: Int64, modified: Date, at now: Instant) -> Bool {
        guard size == self.size, modified == self.modified else {
            self = Self(size: size, modified: modified, at: now)
            return false
        }
        guard since.advanced(by: Self.settleTime) <= now else { return false }
        // Still being written: an empty file is complete only once it has bytes.
        guard size > 0 else {
            since = now
            return false
        }
        return true
    }

    /// When to look again; nil for an empty file that stayed empty for `emptyFileTime`.
    public var next: Instant? {
        let next = since.advanced(by: Self.settleTime)
        let givenUp = size == 0 && next > unchangedSince.advanced(by: Self.emptyFileTime)
        return givenUp ? nil : next
    }
}
