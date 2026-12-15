import Foundation

/// How many times a timing test runs each timed operation (#203).
let timedRuns = 5

/// The median of `durations`: what a timing test compares with its budget, so one slow run (the
/// first, cold one, or one that another process slowed) does not decide the result (#203).
func median(_ durations: [Duration]) -> Duration {
    durations.sorted()[durations.count / 2]
}
