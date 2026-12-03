//! The lossy quality search shared by the JPEG, WebP and AVIF encoders: the lowest encoder
//! quality setting whose output meets the SSIMULACRA2 target.

use std::ops::RangeInclusive;
use std::time::Duration;

use crate::budget::{Deadline, Step, estimate, timed};
use crate::{Candidate, Search};

/// Targets from this score up are tried at the top of the range first, since on photos the
/// encoders need a quality near the top to reach a SSIMULACRA2 of 90. Lower targets start
/// mid-range, which usually passes and saves a trial.
const TOP_FIRST_FROM: f64 = 80.0;
/// The search stops when the bracket around the lowest passing quality is this narrow.
const QUALITY_PRECISION: u8 = 3;

/// Images above this many pixels encode one quality at a time: two encodes at once beside the
/// metric's reference side take several GB near the 100 MP cap.
const PARALLEL_MAX_PIXELS: u64 = 25_000_000;

/// What the first trial's decode and score are expected to take at least, in nanoseconds per
/// pixel; later trials use how long the last score took. Neither the decode nor the start of
/// the metric can be interrupted, so a first trial that cannot fit must not start (#57): with 3
/// to 50 ms left at 6K, an AVIF decode of about 130 ms ran past the budget. Measured for #57 on
/// an M3 Pro (test profile, load average 10 to 25): every first score that finished took 22 to
/// 93 ns per pixel on the fixtures (AVIF and WebP, 2.8 to 12 MP). Kept well under the fastest,
/// so that a first trial that finished in time before still starts.
const SCORE_NANOS_PER_PIXEL: u64 = 10;

/// What the search covers.
pub(crate) struct Qualities {
    /// The encoder qualities bisected; lower quality means a smaller file.
    pub range: RangeInclusive<u8>,
    /// A quality above the range, tried once when nothing in the range meets the target.
    pub last_resort: Option<u8>,
    /// The image's pixel count, which decides whether encodes run in parallel and sets the
    /// estimate of the metric's reference side.
    pub pixels: u64,
    /// How long one encode is expected to take at this size ([`estimate`]).
    pub encode: Duration,
}

/// Bisects the range for the lowest quality whose output meets `target`. When the top of the
/// range fails, nothing in it passes, and the last resort, if any, is tried.
///
/// `encode` makes the output at a quality (None when the encoder fails). `reference` prepares
/// the metric's reference side; below [`PARALLEL_MAX_PIXELS`] it runs alongside the first two
/// encodes. `score` decodes an output and scores it against the reference (None when the
/// output does not decode or the budget stopped the metric). A failing output of `size_limit`
/// bytes or more ends the search: lower quality fails the target, and higher quality is no
/// smaller. An encode that fails stops the search and is reported.
///
/// The search starts only when its first step (the reference side, with the first encodes
/// alongside it up to [`PARALLEL_MAX_PIXELS`]) may ([`Deadline::allows_first`]). Each trial
/// starts only when its expected encode, decode and score fit the budget left; the first
/// score is expected to take at least [`SCORE_NANOS_PER_PIXEL`].
///
/// When nothing passes, also returns the output at the highest quality the search made, scored
/// or not: a fallback for when nothing passes, or the budget runs out before anything is scored.
pub(crate) fn search<R>(
    qualities: Qualities,
    target: f64,
    size_limit: usize,
    deadline: &Deadline,
    encode: impl Fn(u8) -> Option<Vec<u8>> + Sync,
    reference: impl FnOnce() -> Option<R>,
    score: impl Fn(&R, &[u8]) -> Option<f64>,
) -> (Search, Option<Vec<u8>>) {
    let (min, max) = (*qualities.range.start(), *qualities.range.end());
    let parallel = qualities.pixels <= PARALLEL_MAX_PIXELS;
    let reference_time = estimate(Step::MetricReference, qualities.pixels);
    let first_step = if parallel {
        reference_time.max(qualities.encode)
    } else {
        reference_time
    };
    if !deadline.allows_first(first_step) {
        return (Search::default(), None);
    }
    // Each encode starts only while the search is not cancelled (#11): an encode cannot be
    // stopped once it starts.
    let encode_unless_cancelled = |quality: u8| {
        if deadline.stop_if_cancelled() {
            return None;
        }
        encode(quality)
    };
    let first_mid = min + (max - min).div_ceil(2);
    let (reference, mut encode_time, mut prepared) = if parallel {
        // The first two trials' encodes run alongside the metric's reference side, which takes
        // about as long.
        std::thread::scope(|scope| {
            let mid = scope.spawn(|| encode_unless_cancelled(first_mid));
            let top = scope.spawn(|| timed(|| encode_unless_cancelled(max)));
            let reference = reference();
            let (top, encode_time) = top.join().unwrap_or_else(|p| std::panic::resume_unwind(p));
            let mid = mid.join().unwrap_or_else(|p| std::panic::resume_unwind(p));
            (reference, encode_time, vec![(max, top), (first_mid, mid)])
        })
    } else {
        (reference(), Duration::ZERO, Vec::new())
    };
    // The output at the highest quality made so far, when it did not pass.
    let mut highest: Option<(u8, Vec<u8>)> = None;
    let mut keep = |quality: u8, bytes: Vec<u8>| {
        if highest.as_ref().is_none_or(|(q, _)| quality > *q) {
            highest = Some((quality, bytes));
        }
    };
    let Some(reference) = reference else {
        for (quality, bytes) in prepared {
            if let Some(bytes) = bytes {
                keep(quality, bytes);
            }
        }
        return (Search::default(), highest.map(|(_, bytes)| bytes));
    };

    // A trial is an encode, unless it was prepared above, then a decode and a score.
    let mut score_time =
        Duration::from_nanos(SCORE_NANOS_PER_PIXEL.saturating_mul(qualities.pixels));
    let mut trial = |quality: u8, prepared: &mut Vec<(u8, Option<Vec<u8>>)>| -> Trial {
        let ready = prepared.iter().position(|(q, _)| *q == quality);
        let estimate = score_time
            + if ready.is_some() {
                Duration::ZERO
            } else {
                encode_time
            };
        if !deadline.allows(estimate) {
            return Trial::OutOfTime(None);
        }
        let encoded = match ready {
            Some(i) => prepared.swap_remove(i).1,
            None => {
                let (encoded, elapsed) = timed(|| encode_unless_cancelled(quality));
                encode_time = elapsed;
                encoded
            }
        };
        // Cancelled during the encode, or before it: the trial ends before the metric (#11).
        if deadline.stop_if_cancelled() {
            return Trial::OutOfTime(None);
        }
        let Some(bytes) = encoded else {
            return Trial::EncodeFailed;
        };
        let (scored, elapsed) = timed(|| score(&reference, &bytes));
        score_time = elapsed;
        match scored {
            Some(score) => Trial::Scored(Candidate { bytes, score }),
            None if deadline.cut_short() => Trial::OutOfTime(Some(bytes)),
            None => Trial::EncodeFailed,
        }
    };

    // Invariant: once something passed, hi is the lowest quality known to pass; lo is the
    // highest known to fail, or the bottom of the range.
    let (mut lo, mut hi) = (min, max);
    let mut search = Search::default();
    let mut best: Option<Candidate> = None;
    let mut quality = if target < TOP_FIRST_FROM {
        first_mid
    } else {
        max
    };
    loop {
        let candidate = match trial(quality, &mut prepared) {
            Trial::Scored(candidate) => candidate,
            Trial::OutOfTime(bytes) => {
                if let Some(bytes) = bytes {
                    keep(quality, bytes);
                }
                break;
            }
            Trial::EncodeFailed => {
                search.encode_failed = true;
                break;
            }
        };
        if candidate.score >= target {
            hi = quality;
            if best
                .as_ref()
                .is_none_or(|b| candidate.bytes.len() < b.bytes.len())
            {
                best = Some(candidate);
            }
        } else {
            lo = quality;
            // Higher quality only makes the file bigger, and lower quality fails the target:
            // when this failing output is already no smaller than the limit, nothing can be.
            let too_big = candidate.bytes.len() >= size_limit;
            keep(quality, candidate.bytes);
            if too_big {
                break;
            }
        }
        quality = match best {
            // Nothing passed yet: the top of the range is the last hope, then the last resort.
            None if quality < max => max,
            None => match qualities.last_resort {
                Some(last) if quality < last => last,
                _ => break,
            },
            Some(_) if hi - lo <= QUALITY_PRECISION => break,
            Some(_) => lo + (hi - lo).div_ceil(2),
        };
    }
    if best.is_some() {
        search.candidates.extend(best);
        return (search, None);
    }
    for (quality, bytes) in prepared {
        if let Some(bytes) = bytes {
            keep(quality, bytes);
        }
    }
    (search, highest.map(|(_, bytes)| bytes))
}

/// How one trial ended.
enum Trial {
    Scored(Candidate),
    /// The budget ran out, before the encode or, with its output, during the score.
    OutOfTime(Option<Vec<u8>>),
    EncodeFailed,
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::time::Duration;

    use super::{Qualities, SCORE_NANOS_PER_PIXEL, search};
    use crate::budget::Deadline;

    /// The 6K screenshot of the timing test (5760 × 3600), below the parallel limit, so the
    /// first two encodes are made beside the reference side.
    const PIXELS: u64 = 5760 * 3600;
    /// What the first score is expected to take at least on it: about 207 ms.
    const FIRST_SCORE: Duration = Duration::from_nanos(SCORE_NANOS_PER_PIXEL * PIXELS);

    /// Runs the search over 0..=100 for a target of 90 that qualities from 70 up meet, with
    /// fake encodes (the quality as one byte) and scores, counting the scores started.
    fn run(deadline: &Deadline) -> (Vec<Vec<u8>>, Option<Vec<u8>>, usize) {
        let scores = Cell::new(0);
        let (found, highest) = search(
            Qualities {
                range: 0..=100,
                last_resort: None,
                pixels: PIXELS,
                encode: Duration::ZERO,
            },
            90.0,
            usize::MAX,
            deadline,
            |quality| Some(vec![quality]),
            || Some(()),
            |(), bytes| {
                scores.set(scores.get() + 1);
                Some(if bytes[0] >= 70 { 95.0 } else { 50.0 })
            },
        );
        let found = found.candidates.into_iter().map(|c| c.bytes).collect();
        (found, highest, scores.get())
    }

    /// With less left than the first decode and score need (as at 6K, #57), the first trial
    /// does not start, and the output is the top encode the first step made, as when its
    /// score was cut short.
    #[test]
    fn a_first_trial_whose_decode_and_score_cannot_fit_does_not_start() {
        let deadline = Deadline::standing_still(FIRST_SCORE - Duration::from_millis(1));

        let (found, highest, scores) = run(&deadline);

        assert_eq!(scores, 0);
        assert!(found.is_empty());
        assert_eq!(highest, Some(vec![100]));
        assert!(deadline.cut_short());
    }

    /// With room for the first decode and score, the search runs as with no budget.
    #[test]
    fn a_trial_that_fits_still_runs_and_finds_what_an_unlimited_search_finds() {
        let deadline = Deadline::standing_still(FIRST_SCORE + Duration::from_millis(1));

        let (found, highest, scores) = run(&deadline);

        assert!(scores > 0);
        assert_eq!((found, highest), {
            let (found, highest, _) = run(&Deadline::new(None));
            (found, highest)
        });
        assert!(!deadline.cut_short());
    }
}
