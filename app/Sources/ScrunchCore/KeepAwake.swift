import Foundation

/// A system activity that keeps the Mac from idle sleep while it runs. Begun and ended in
/// turn: `end` ends the activity the last `begin` began.
public protocol SystemActivity: Sendable {
    func begin(reason: String)
    func end()
}

/// Keeps the Mac from idle sleep while at least one video job runs (#132): a shrink, a resize or
/// crop, a conversion or an audio removal. One system activity for every job at once, begun when
/// the first job starts and ended when the last one returns, throws or is cancelled. The display
/// may still sleep.
public final class KeepAwake: @unchecked Sendable {
    /// One for the whole app, so every engine's video jobs share one activity.
    public static let forVideos = KeepAwake(activity: ProcessActivity())

    private let activity: any SystemActivity
    private let reason: String
    private let lock = NSLock()
    private var jobs = 0

    public init(activity: any SystemActivity, reason: String = "Shrinking a video") {
        self.activity = activity
        self.reason = reason
    }

    /// Runs `work` with the activity held.
    public func run<T, E: Error>(_ work: () async throws(E) -> T) async throws(E) -> T {
        // Begun and ended under the lock, so a job that starts as the last one ends never sees
        // the activity ended after its own begin.
        lock.withLock {
            jobs += 1
            if jobs == 1 { activity.begin(reason: reason) }
        }
        defer {
            lock.withLock {
                jobs -= 1
                if jobs == 0 { activity.end() }
            }
        }
        return try await work()
    }
}

/// The system activity of this process: `ProcessInfo`'s, with idle system sleep disabled. It
/// shows in `pmset -g assertions` as a PreventUserIdleSystemSleep assertion with its reason.
public final class ProcessActivity: SystemActivity, @unchecked Sendable {
    private let lock = NSLock()
    private var token: (any NSObjectProtocol)?

    public init() {}

    public func begin(reason: String) {
        let token = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: reason)
        lock.withLock { self.token = token }
    }

    public func end() {
        let token = lock.withLock {
            defer { self.token = nil }
            return self.token
        }
        if let token { ProcessInfo.processInfo.endActivity(token) }
    }
}
