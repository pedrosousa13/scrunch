//! The time budget of one [`crate::optimize`] call.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// Ends a [`crate::optimize_cancellable`] search from another thread, as if its budget ran out
/// (#28). The search stops at its next check, after the step already running.
#[derive(Debug, Default, uniffi::Object)]
pub struct Cancellation {
    cancelled: AtomicBool,
}

#[uniffi::export]
impl Cancellation {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }
}

/// When the search must stop. Remembers whether it stopped anything, so the report can say
/// "out of time" rather than "already optimal".
pub(crate) struct Deadline {
    end: Option<Instant>,
    cut_short: AtomicBool,
    cancellation: Arc<Cancellation>,
}

impl Deadline {
    pub fn new(budget: Option<Duration>) -> Self {
        Self::cancellable(budget, Cancellation::new())
    }

    /// A deadline that also ends when `cancellation` is cancelled.
    pub fn cancellable(budget: Option<Duration>, cancellation: Arc<Cancellation>) -> Self {
        Self {
            end: budget.map(|b| Instant::now() + b),
            cut_short: AtomicBool::new(false),
            cancellation,
        }
    }

    /// Time left, or None when there is no budget. Zero once cancelled.
    pub fn remaining(&self) -> Option<Duration> {
        if self.cancelled() {
            return Some(Duration::ZERO);
        }
        self.end
            .map(|end| end.saturating_duration_since(Instant::now()))
    }

    pub fn cancelled(&self) -> bool {
        self.cancellation.cancelled.load(Ordering::Relaxed)
    }

    /// Whether a step expected to take `estimate` still fits. When it does not, records that
    /// the search was cut short.
    pub fn allows(&self, estimate: Duration) -> bool {
        let fits = self.remaining().is_none_or(|left| left > estimate);
        if !fits {
            self.cut_short.store(true, Ordering::Relaxed);
        }
        fits
    }

    /// Whether the first step of a kind, expected to take `estimate` ([`Step`]), may start:
    /// some budget is left, and the step is expected to end no more than [`LAST_STEP_SLACK`]
    /// past the budget. When it may not, records that the search was cut short.
    pub fn allows_first(&self, estimate: Duration) -> bool {
        self.allows(estimate.saturating_sub(LAST_STEP_SLACK))
    }

    pub fn cut_short(&self) -> bool {
        self.cut_short.load(Ordering::Relaxed)
    }
}

/// Lets the quality metric stop between its scales when the budget runs out.
impl enough::Stop for Deadline {
    fn check(&self) -> Result<(), enough::StopReason> {
        if self.allows(Duration::ZERO) {
            Ok(())
        } else {
            Err(enough::StopReason::TimedOut)
        }
    }
}

/// Runs `f` and says how long it took.
pub(crate) fn timed<T>(f: impl FnOnce() -> T) -> (T, Duration) {
    let start = Instant::now();
    (f(), start.elapsed())
}

/// How far past the budget the first step of a kind may be expected to end (#40): the
/// helper's `DecoderHelper.lastStepMargin` (4 s, the hard limit the app enforces past the
/// budget) less 1 s kept for a busy Mac and the XPC transfer. The app's tests check that the
/// margin stays longer ([`last_step_slack_ms`]).
pub(crate) const LAST_STEP_SLACK: Duration = Duration::from_secs(3);

/// [`LAST_STEP_SLACK`] in milliseconds, so the app can check that its margin past the budget
/// stays longer.
#[uniffi::export]
pub fn last_step_slack_ms() -> u64 {
    LAST_STEP_SLACK.as_millis() as u64
}

/// A step the search cannot interrupt once it starts (#40). Later steps of the same kind are
/// estimated from how long the last one took, and start only when they fit the budget left.
/// The first of each kind is estimated here, from the pixel count alone, and starts while any
/// budget is left unless it is expected to end more than [`LAST_STEP_SLACK`] past the budget
/// ([`Deadline::allows_first`]). Before #40 it always started while any budget was left, so up
/// to 6K, where every estimate is under the slack, the search runs as it did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Step {
    /// The first oxipng compression of a PNG (deflate level 5).
    Compression,
    /// The first oxipng compression of a palette image the lossy PNG search made.
    PaletteCompression,
    /// The lossy PNG search up to its first result: the metric's reference side, then one
    /// palette trial (quantize, then score).
    PaletteTrial,
    /// The metric's reference side, which the lossy JPEG, WebP and AVIF searches prepare first.
    MetricReference,
    /// One jpegli encode.
    JpegEncode,
    /// The lossless JPEG rewrite (#30).
    JpegRewrite,
    /// One WebP encode.
    WebpEncode,
    /// One AVIF encode.
    AvifEncode,
}

/// The pixels of a 6K display, 6016 × 3384: the largest screenshot a Mac makes.
const SIX_K_PIXELS: u64 = 6016 * 3384;

impl Step {
    /// Nanoseconds per pixel, for the worst case: opaque noise, which no step compresses
    /// well. Measured on an M3 Pro (release build, the machine otherwise busy, load average 30
    /// to 70) with temporary timing code around each step (not kept), on noise from 5 to
    /// 100 MP and on the realistic fixtures (screenshot.png, photo.png, photo-12mp.jpg and a
    /// 6016 × 3384 window screenshot). Two rates: the first for the pixels up to 6K, kept
    /// under what a 6K image allows (189 ns: 0.85 s left after decoding plus the slack) so that
    /// up to 6K no step is skipped that ran before; the second, the slowest measured, for each
    /// pixel beyond.
    const fn nanos_per_pixel(self) -> (u64, u64) {
        match self {
            // Noise 68 to 109 (6.8 s at 100 MP); the photos 60 to 82, screenshots 27 to 38.
            Step::Compression => (100, 110),
            // Noise 18 to 43, the photos 34 to 43.
            Step::PaletteCompression => (45, 45),
            // Noise: reference 13 to 50, quantizing 52 to 227, scoring 21 to 97, so up to 370
            // on a busy Mac. The first trial after the reference is estimated again, from how
            // long the reference took.
            Step::PaletteTrial => (150, 370),
            // Noise 10 to 45, the fixtures 11 to 12.
            Step::MetricReference => (45, 45),
            // Noise 21 to 36 at quality 63 and 95, the fixtures 7 to 16.
            Step::JpegEncode => (36, 36),
            // Noise 140 to 200 (15 s at 100 MP), the fixtures 22 to 45.
            Step::JpegRewrite => (150, 200),
            // Fast lossless: noise 27 to 41, the fixtures 10 to 32.
            Step::WebpEncode => (45, 45),
            // Quality 95: noise 144 to 153, the fixtures 23 to 43.
            Step::AvifEncode => (150, 155),
        }
    }
}

/// How long `step` is expected to take on an image of `pixels` pixels: the pixels up to 6K at
/// the step's first rate, the rest at its second ([`Step::nanos_per_pixel`]).
pub(crate) fn estimate(step: Step, pixels: u64) -> Duration {
    let (up_to_6k, beyond) = step.nanos_per_pixel();
    let first = pixels.min(SIX_K_PIXELS);
    let nanos = up_to_6k
        .saturating_mul(first)
        .saturating_add(beyond.saturating_mul(pixels - first));
    Duration::from_nanos(nanos)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::{Deadline, LAST_STEP_SLACK, Step, estimate};

    const STEPS: [Step; 8] = [
        Step::Compression,
        Step::PaletteCompression,
        Step::PaletteTrial,
        Step::MetricReference,
        Step::JpegEncode,
        Step::JpegRewrite,
        Step::WebpEncode,
        Step::AvifEncode,
    ];
    /// ADR-0002's budget to the final result.
    const BUDGET: Duration = Duration::from_secs(1);
    /// A 6K display, 6016 × 3384: the largest screenshot a Mac makes.
    const SIX_K: u64 = 6016 * 3384;

    #[test]
    fn a_step_on_more_pixels_is_expected_to_take_longer() {
        for step in STEPS {
            let mut last = Duration::ZERO;
            for pixels in [1_000_000, 5_000_000, 20_000_000, crate::MAX_PIXELS] {
                assert!(estimate(step, pixels) > last, "{step:?} at {pixels}");
                last = estimate(step, pixels);
            }
        }
    }

    /// Up to 6K, at one rate per step.
    #[test]
    fn twice_the_pixels_is_expected_to_take_twice_as_long() {
        for step in STEPS {
            let one = estimate(step, 10_000_000);
            let two = estimate(step, 20_000_000);
            assert_eq!(two, one * 2, "{step:?}");
        }
        assert_eq!(estimate(Step::Compression, 0), Duration::ZERO);
    }

    /// Up to 6K the engine runs every step it ran before #40: a decode leaves at least 0.85 s,
    /// and each step may end up to the slack past the budget.
    #[test]
    fn up_to_6k_every_step_ends_within_the_slack_past_the_budget() {
        for step in STEPS {
            let estimate = estimate(step, SIX_K);
            assert!(
                estimate < Duration::from_millis(850) + LAST_STEP_SLACK,
                "{step:?}: {estimate:?}"
            );
        }
    }

    /// Up to 6K the estimates are what they were before the worst case above 6K was added:
    /// 6016 × 3384 pixels at 100, 150 and 150 ns.
    #[test]
    fn at_6k_the_estimates_are_unchanged() {
        assert_eq!(
            estimate(Step::Compression, SIX_K),
            Duration::from_nanos(2_035_814_400)
        );
        assert_eq!(
            estimate(Step::PaletteTrial, SIX_K),
            Duration::from_nanos(3_053_721_600)
        );
        assert_eq!(
            estimate(Step::JpegRewrite, SIX_K),
            Duration::from_nanos(3_053_721_600)
        );
    }

    /// Above 6K each pixel counts at the worst case measured: a 24 MP image with 0.75 s left
    /// does not start a palette trial (estimated at about 4.4 s) or a rewrite (about 3.78 s, only
    /// 32 ms past what the slack allows), either of which would end past the slack.
    #[test]
    fn at_24_mp_the_steps_that_would_overrun_the_slack_are_skipped() {
        let deadline = Deadline::new(Some(Duration::from_millis(750)));
        for step in [Step::PaletteTrial, Step::JpegRewrite] {
            assert!(
                !deadline.allows_first(estimate(step, 24_000_000)),
                "{step:?}: {:?}",
                estimate(step, 24_000_000)
            );
        }
    }

    /// At the engine's maximum, the first step of each search would end past the slack.
    #[test]
    fn at_100_mp_the_first_step_of_each_search_is_past_the_slack() {
        for step in [
            Step::Compression,
            Step::PaletteTrial,
            Step::MetricReference,
            Step::JpegRewrite,
        ] {
            assert!(
                estimate(step, crate::MAX_PIXELS) > BUDGET + LAST_STEP_SLACK,
                "{step:?}"
            );
        }
    }

    #[test]
    fn a_first_step_starts_while_any_budget_is_left_unless_it_ends_past_the_slack() {
        let deadline = Deadline::new(Some(BUDGET));
        assert!(deadline.allows_first(Duration::ZERO));
        assert!(deadline.allows_first(LAST_STEP_SLACK));
        assert!(!deadline.cut_short());

        assert!(!deadline.allows_first(BUDGET + LAST_STEP_SLACK + Duration::from_secs(1)));
        assert!(deadline.cut_short());

        let spent = Deadline::new(Some(Duration::ZERO));
        assert!(!spent.allows_first(Duration::ZERO));
        assert!(Deadline::new(None).allows_first(Duration::from_secs(3600)));
    }
}
