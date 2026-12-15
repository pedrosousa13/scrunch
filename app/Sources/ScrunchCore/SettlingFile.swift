import Foundation

/// Whether a new file of a **Watched folder** is complete (#108, #124): its size and modification
/// date have stayed the same for its settle time, and it has bytes. A screen recording or a copy
/// still being written keeps changing, so it is not. No clock and no file system of its own: the
/// caller passes each look at the file, and looks again at `next`.
public struct SettlingFile<Instant: InstantProtocol>: Sendable where Instant.Duration == Duration {
    /// How long a file's size and modification date must stay the same, unless the caller gives
    /// another time.
    public static var settleTime: Duration { .seconds(1) }

    /// How long an empty file, or one `notReady`, that stays the same is looked at every
    /// settle time: after that, it is given up, and looked at only every `givenUpRecheckTime`,
    /// so a stray file cannot keep Scrunch busy.
    public static var emptyFileTime: Duration { .seconds(60) }

    /// How often a given-up file is looked at again (#124): a recorder writes in place, which
    /// does not change the folder's entries, so nothing else would look at it.
    public static var givenUpRecheckTime: Duration { .seconds(60) }

    private let interval: Duration
    private var size: Int64
    private var modified: Date
    /// Since when the file has looked the same; moves on while an empty file waits for bytes.
    private var since: Instant
    /// Since when the file has not changed.
    private var unchangedSince: Instant
    /// The caller found the complete file not ready (`notReady`); a change makes it ready again.
    private var isReady = true

    /// A new file, as it looks `now`, complete once it stays the same for `settleTime`.
    public init(size: Int64, modified: Date, at now: Instant, settleTime: Duration = Self.settleTime) {
        interval = settleTime
        self.size = size
        self.modified = modified
        since = now
        unchangedSince = now
    }

    /// Looks at the file again `now`: true once it is complete. A change starts the wait again.
    public mutating func isComplete(size: Int64, modified: Date, at now: Instant) -> Bool {
        guard size == self.size, modified == self.modified else {
            self = Self(size: size, modified: modified, at: now, settleTime: interval)
            return false
        }
        guard since.advanced(by: interval) <= now else { return false }
        // Still being written: an empty file is complete only once it has bytes.
        guard size > 0 else {
            since = now
            return false
        }
        return true
    }

    /// The caller found the complete file not ready yet, such as a recording whose first bytes
    /// do not say what it is yet: it is complete again after another `settleTime`, so the caller
    /// looks again, and like an empty file it is given up after `emptyFileTime` unchanged.
    public mutating func notReady(at now: Instant) {
        since = now
        isReady = false
    }

    /// When to look again: after `givenUpRecheckTime`, not the settle time, for an empty or
    /// `notReady` file that stayed the same for `emptyFileTime`. A change starts the wait again.
    public var next: Instant {
        let next = since.advanced(by: interval)
        let givenUp = (size == 0 || !isReady) && next > unchangedSince.advanced(by: Self.emptyFileTime)
        return givenUp ? since.advanced(by: Self.givenUpRecheckTime) : next
    }
}
