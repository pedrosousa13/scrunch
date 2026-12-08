//! The time budget of one [`crate::optimize`] call.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// Ends a [`crate::optimize_cancellable`] search from another thread, as if its budget ran out
/// (#28). The search stops at its next check: between the stages of the step it is in where
/// the library allows it (#11), or else after that step.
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

    /// Whether it was cancelled: also for a step outside the engine, such as the decoder
    /// helper's TIFF compressions (#164).
    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Relaxed)
    }
}

/// When the search must stop. Remembers whether it stopped anything, so the report can say
/// "out of time" rather than "already optimal".
pub(crate) struct Deadline {
    end: Option<Instant>,
    cut_short: AtomicBool,
    cancellation: Arc<Cancellation>,
    /// The time it always is, for a test whose clock stands still; None reads the real clock.
    frozen_at: Option<Instant>,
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
            frozen_at: None,
        }
    }

    /// A deadline whose clock stands still with `remaining` left, so a test of what the search
    /// starts does not depend on the machine's speed.
    #[cfg(test)]
    pub fn standing_still(remaining: Duration) -> Self {
        let now = Instant::now();
        Self {
            end: Some(now + remaining),
            cut_short: AtomicBool::new(false),
            cancellation: Cancellation::new(),
            frozen_at: Some(now),
        }
    }

    fn now(&self) -> Instant {
        self.frozen_at.unwrap_or_else(Instant::now)
    }

    /// Time left, or None when there is no budget. Zero once cancelled.
    pub fn remaining(&self) -> Option<Duration> {
        if self.cancelled() {
            return Some(Duration::ZERO);
        }
        self.end
            .map(|end| end.saturating_duration_since(self.now()))
    }

    pub fn cancelled(&self) -> bool {
        self.cancellation.is_cancelled()
    }

    /// Whether the search was cancelled, for a check between the stages of a step (#11). When
    /// it was, records that the search was cut short. Unlike [`Deadline::allows`], a budget that
    /// ran out does not stop the step here, so an uncancelled search runs as it did.
    pub fn stop_if_cancelled(&self) -> bool {
        let cancelled = self.cancelled();
        if cancelled {
            self.cut_short.store(true, Ordering::Relaxed);
        }
        cancelled
    }

    /// The cancellation, for a library's progress callback that outlives the borrow of `self`.
    pub fn cancellation(&self) -> Arc<Cancellation> {
        Arc::clone(&self.cancellation)
    }

    /// What stops a running zenflate compression (#183): a cancel, or, under a budget, the
    /// budget's end plus [`LAST_STEP_SLACK`]. Not the budget's end itself: a compression may end
    /// up to the slack past it ([`Deadline::allows_first`]), and one stopped at the end would
    /// leave the search with no result. With no budget, only a cancel.
    pub fn compression_stop(&self) -> CompressionStop {
        CompressionStop {
            cancellation: self.cancellation(),
            end: self.end.map(|end| end + LAST_STEP_SLACK),
        }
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
    /// past the budget ([`Deadline::would_end_within_slack`]). When it may not, records that the
    /// search was cut short.
    pub fn allows_first(&self, estimate: Duration) -> bool {
        if !self.allows(Duration::ZERO) {
            return false;
        }
        let fits = self.would_end_within_slack(estimate);
        if !fits {
            self.cut_short.store(true, Ordering::Relaxed);
        }
        fits
    }

    /// Whether a step expected to take `estimate`, started now, would end no more than
    /// [`LAST_STEP_SLACK`] past the budget, counting any time already spent past it. Always with
    /// no budget, even when cancelled; otherwise never once cancelled, as a cancelled caller
    /// wants no more work. It records
    /// nothing: a step that must run anyway (`convert`'s fallback encode, #10) uses it to choose
    /// how, and a conversion has no report to say it was cut short.
    pub fn would_end_within_slack(&self, estimate: Duration) -> bool {
        match self.end {
            None => true,
            Some(_) if self.cancelled() => false,
            Some(end) => self.now() + estimate <= end + LAST_STEP_SLACK,
        }
    }

    /// A deadline whose budget ran out `ago`, as after a search that ran past it.
    #[cfg(test)]
    pub fn overrun_by(ago: Duration) -> Self {
        Self {
            end: Some(Instant::now() - ago),
            cut_short: AtomicBool::new(false),
            cancellation: Cancellation::new(),
            frozen_at: None,
        }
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

/// A stop token for zenflate, which outlives the borrow of the [`Deadline`] that made it
/// ([`Deadline::compression_stop`]).
pub(crate) struct CompressionStop {
    cancellation: Arc<Cancellation>,
    /// None with no budget.
    end: Option<Instant>,
}

impl enough::Stop for CompressionStop {
    fn check(&self) -> Result<(), enough::StopReason> {
        if self.cancellation.is_cancelled() {
            Err(enough::StopReason::Cancelled)
        } else if self.end.is_some_and(|end| Instant::now() >= end) {
            Err(enough::StopReason::TimedOut)
        } else {
            Ok(())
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
///
/// One uninterruptible step is not here: the first quality trial's decode and score, which
/// starts only when its lower-bound estimate fits the budget left, with no slack
/// (`FIRST_DECODE_AND_SCORE_NANOS_PER_PIXEL` in `quality_search`, #57).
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
    /// `convert`'s JPEG when the search found none (out of time, or at Lossless): one jpegli
    /// encode at the top quality the search uses, which must run whether or not budget is
    /// left ([`Deadline::would_end_within_slack`]).
    JpegFallback,
    /// One WebP encode.
    WebpEncode,
    /// One AVIF encode.
    AvifEncode,
    /// One HEIC encode by ImageIO's HEVC encoder, in the decoder helper (#161).
    HeicEncode,
}

/// The pixels of a 6K display, 6016 × 3384: the largest screenshot a Mac makes.
pub(crate) const SIX_K_PIXELS: u64 = 6016 * 3384;

impl Step {
    /// Nanoseconds per pixel, for the worst case: opaque noise, which no step compresses
    /// well. Measured on an M3 Pro (release build, the machine otherwise busy, load average 30
    /// to 70) with temporary timing code around each step (not kept), on noise from 5 to
    /// 100 MP and on the realistic fixtures (screenshot.png, photo.png, photo-12mp.jpg and a
    /// 6016 × 3384 window screenshot). Two rates: the first for an image up to 6K, kept under
    /// what a 6K image allows (189 ns: 0.85 s left after decoding plus the slack) so that up to
    /// 6K no step is skipped that ran before; the second, the slowest measured, for every pixel
    /// of a larger image ([`estimate`]).
    ///
    /// Remeasured for #10 on noise just above 6K, the same way (M3 Pro, release build, load
    /// average 5 to 8): a palette trial (reference, then the first trial) 1.5 to 1.7 s at 20.4
    /// to 22.5 MP (68 to 83 ns), the lossless rewrite 2.6 to 2.9 s at 20.4 to 21 MP (128 to 136
    /// ns). Both under the worst-case rates, which were measured on a busier Mac; but with the
    /// first rate for the first 20.4 MP, an image just above 6K was estimated at no more than
    /// a 6K one, and started steps that could end past the slack.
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
            // Quality 95 on noise (#10, M3 Pro, release build, load average 5 to 8): 19 to 23
            // at 49 and 100 MP. A whole 100 MP conversion took 3.6 to 4.3 s on a busier Mac;
            // the slowest of those, 43 ns, counted all as the encode, so that at 100 MP the full
            // encode is never chosen, even with the whole budget left after decoding (4.3 s
            // against 1 s plus the slack). The fast encode `convert` makes instead (sequential
            // scans, standard Huffman tables) took 0.66 to 0.71 s at 100 MP (7 ns) and 0.32 to
            // 0.35 s at 49 MP on the same noise and load: a file 26% larger. Up to 6K the
            // search's own encode rate; `convert` makes the full encode there regardless.
            Step::JpegFallback => (36, 43),
            // Fast lossless: noise 27 to 41, the fixtures 10 to 32.
            Step::WebpEncode => (45, 45),
            // Quality 95: noise 144 to 153, the fixtures 23 to 43.
            Step::AvifEncode => (150, 155),
            // ImageIO on an M3 Pro (#161, load average 3 to 4), 12 MP: the photo fixture 5 to
            // 9, noise 5 to 14 at qualities 30 to 100.
            Step::HeicEncode => (15, 15),
        }
    }
}

/// How long `step` is expected to take on an image of `pixels` pixels: up to 6K at the step's
/// first rate, above 6K every pixel at its second, the worst case ([`Step::nanos_per_pixel`]).
/// The first rate is below the worst case only so that images up to 6K run every step they ran
/// before #40. An image above 6K gets no such allowance (#10): counting only its pixels beyond
/// 6K at the worst case, a noisy PNG of up to 22.5 MP still started a palette trial, and a noisy
/// JPEG just above 6K the lossless rewrite, that could end past the slack.
pub(crate) fn estimate(step: Step, pixels: u64) -> Duration {
    let (up_to_6k, beyond) = step.nanos_per_pixel();
    let rate = if pixels <= SIX_K_PIXELS {
        up_to_6k
    } else {
        beyond
    };
    Duration::from_nanos(rate.saturating_mul(pixels))
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::{Deadline, LAST_STEP_SLACK, Step, estimate};

    const STEPS: [Step; 10] = [
        Step::Compression,
        Step::PaletteCompression,
        Step::PaletteTrial,
        Step::MetricReference,
        Step::JpegEncode,
        Step::JpegRewrite,
        Step::JpegFallback,
        Step::WebpEncode,
        Step::AvifEncode,
        Step::HeicEncode,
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
    /// does not start a palette trial (estimated at about 8.9 s) or a rewrite (4.8 s), either of
    /// which would end past the slack.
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

    /// What a decode leaves of the 1 s budget, measured on noise (#10, M3 Pro, release build,
    /// load average 5 to 8): a 22.5 MP PNG leaves about 0.92 s (the decode takes 80 ms), a 20.4
    /// to 24 MP JPEG 0.46 to 0.59 s. Rounded up, for a faster Mac.
    const LEFT_AFTER_PNG_DECODE: Duration = Duration::from_millis(950);
    const LEFT_AFTER_JPEG_DECODE: Duration = Duration::from_millis(800);
    /// The fewest pixels above 6K: one more row of a 6K display, 6016 × 3385.
    const JUST_ABOVE_6K: u64 = 6016 * 3385;

    /// A noisy PNG just above 6K (up to 22.5 MP) does not start a palette trial: on noise one
    /// can take several seconds on a busy Mac, past the slack (#10).
    #[test]
    fn above_6k_a_png_does_not_start_a_palette_trial() {
        for pixels in [JUST_ABOVE_6K, 22_500_000] {
            let deadline = Deadline::new(Some(LEFT_AFTER_PNG_DECODE));
            assert!(
                !deadline.allows_first(estimate(Step::PaletteTrial, pixels)),
                "{pixels}: {:?}",
                estimate(Step::PaletteTrial, pixels)
            );
            assert!(deadline.cut_short());
        }
    }

    /// A noisy JPEG just above 6K (about 20 MP) to 24 MP does not start the lossless rewrite:
    /// on noise it takes 2.6 to 2.9 s at 20 to 21 MP on a lightly loaded Mac, and longer on a
    /// busy one (#10).
    #[test]
    fn above_6k_a_jpeg_does_not_start_the_lossless_rewrite() {
        for pixels in [JUST_ABOVE_6K, 24_000_000] {
            let deadline = Deadline::new(Some(LEFT_AFTER_JPEG_DECODE));
            assert!(
                !deadline.allows_first(estimate(Step::JpegRewrite, pixels)),
                "{pixels}: {:?}",
                estimate(Step::JpegRewrite, pixels)
            );
            assert!(deadline.cut_short());
        }
    }

    /// At 6016 × 3384 every step still starts with what a decode leaves.
    #[test]
    fn at_6k_every_step_still_starts() {
        for step in STEPS {
            let deadline = Deadline::new(Some(Duration::from_millis(850)));
            assert!(deadline.allows_first(estimate(step, SIX_K)), "{step:?}");
        }
    }

    /// What a decode leaves of the 1 s budget before `convert`'s fallback encode, measured on
    /// 100 MP noise (#10, M3 Pro, release build, load average 5 to 8): 0.54 to 0.65 s. Rounded
    /// up, for a faster Mac.
    const LEFT_AFTER_100_MP_DECODE: Duration = Duration::from_millis(800);

    /// At 100 MP the full fallback encode, 2 s on noise on a lightly loaded Mac and up to 4.3 s
    /// on a busy one, could end past the slack (#10), even with the whole budget left.
    #[test]
    fn at_100_mp_the_full_fallback_encode_would_end_past_the_slack() {
        for left in [LEFT_AFTER_100_MP_DECODE, BUDGET] {
            let deadline = Deadline::new(Some(left));
            let estimate = estimate(Step::JpegFallback, crate::MAX_PIXELS);
            assert!(!deadline.would_end_within_slack(estimate), "{left:?}");
        }
    }

    /// The fallback encode runs after the search, when the budget may be spent.
    #[test]
    fn at_6k_the_full_fallback_encode_ends_within_the_slack_with_no_budget_left() {
        let spent = Deadline::new(Some(Duration::ZERO));
        assert!(spent.would_end_within_slack(estimate(Step::JpegFallback, SIX_K)));
    }

    /// Counting the time the search already ran past the budget; recording nothing.
    #[test]
    fn a_step_ends_within_the_slack_counting_any_overrun() {
        let deadline = Deadline::new(Some(BUDGET));
        assert!(
            deadline.would_end_within_slack(BUDGET + LAST_STEP_SLACK - Duration::from_millis(100))
        );
        assert!(
            !deadline.would_end_within_slack(BUDGET + LAST_STEP_SLACK + Duration::from_millis(100))
        );
        assert!(!deadline.cut_short());
        assert!(Deadline::new(None).would_end_within_slack(Duration::from_secs(3600)));

        let overrun = Deadline::overrun_by(Duration::from_millis(200));
        assert!(!overrun.would_end_within_slack(LAST_STEP_SLACK - Duration::from_millis(100)));
        assert!(overrun.would_end_within_slack(LAST_STEP_SLACK - Duration::from_millis(300)));
    }

    /// With no budget, only a cancel stops a zenflate compression (#183); under a budget, also
    /// the budget's end plus the slack.
    #[test]
    fn a_compression_stops_on_a_cancel_or_past_the_budget_and_the_slack() {
        use enough::Stop;

        let cancellation = super::Cancellation::new();
        let no_budget = Deadline::cancellable(None, cancellation.clone());
        assert!(!no_budget.compression_stop().should_stop());
        cancellation.cancel();
        assert!(no_budget.compression_stop().should_stop());

        let within_the_slack = Deadline::overrun_by(LAST_STEP_SLACK - Duration::from_secs(1));
        assert!(!within_the_slack.compression_stop().should_stop());
        let past_the_slack = Deadline::overrun_by(LAST_STEP_SLACK + Duration::from_millis(1));
        assert!(past_the_slack.compression_stop().should_stop());
    }

    #[test]
    fn a_cancelled_deadline_has_no_room_for_any_step() {
        let cancellation = super::Cancellation::new();
        let deadline = Deadline::cancellable(None, cancellation.clone());
        cancellation.cancel();
        assert!(deadline.would_end_within_slack(Duration::ZERO));
        let deadline = Deadline::cancellable(Some(BUDGET), cancellation);
        assert!(!deadline.would_end_within_slack(Duration::ZERO));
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
