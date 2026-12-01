import Testing

extension Tag {
    /// Asserts on wall-clock time, so fails on a loaded machine. Such tests live in suites named
    /// `…TimingTests`, because SwiftPM filters by name, not by tag: `swift test --skip
    /// TimingTests` leaves them out of the main run, and the Timing step of scripts/test.sh runs
    /// them alone with `--filter TimingTests`. A test that checks behaviour too is split: the
    /// behaviour half stays in the main run.
    @Tag static var timing: Self
}
