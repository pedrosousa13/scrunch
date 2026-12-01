import Testing

extension Tag {
    /// Asserts on wall-clock time, so fails on a loaded machine. Such tests live in
    /// `DecoderHelperTimingTests`: scripts/test.sh skips that suite in the main integration run
    /// (`-skip-testing`) and runs it alone in its Timing step (`-only-testing`).
    @Tag static var timing: Self
}
