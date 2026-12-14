//! PNG: lossless recompression with oxipng, and lossy palette quantization with libimagequant
//! (the pngquant engine) searched for the smallest palette that meets the quality target.
//! Palettes carry alpha, so transparent images get the lossy search too. On opaque images,
//! quantette searches as well while the budget has room, and the smaller output is kept. With
//! [`crate::OptimizeOptions::own_png_quantizer`] on, the engine's own quantizer (#184) runs
//! instead of libimagequant.

use std::sync::LazyLock;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use imagequant::RGBA;
use quantette::deps::palette::Srgb;
use quantette::dither::FloydSteinberg;
use quantette::{ImageRef, PaletteSize, Pipeline, QuantizeMethod};

use crate::budget::{Cancellation, Deadline, Step, estimate, timed};
use crate::score::Scorer;
use crate::{
    Candidate, DecodedImage, EngineError, PngFacts, Search, content, decode_png, has_transparency,
};

/// oxipng preset for every output. Level 2 is oxipng's default balance of size and speed.
const OXIPNG_LEVEL: u8 = 2;

/// libdeflate levels oxipng compresses with under a time budget, fastest first, each with how
/// much longer it takes than the one before. oxipng checks its timeout only between trials, and
/// its last compression is one long call: level 11 (the default at oxipng level 2) on a 2880 × 1800
/// screenshot takes about 3 s on an M3 Pro, level 5 under 0.2 s. So under a budget, compress at
/// level 5 first, then at the next level only while the estimate fits. Ratios measured on the
/// fixture set, rounded up.
const DEFLATE_LADDER: [(u8, u32); 3] = [(5, 1), (8, 3), (11, 6)];

/// oxipng's deflate back end at `level`: zenflate with Pure-Rust PNG compression on (#183),
/// else C libdeflate. zenflate writes the same bytes as libdeflate at the same level.
fn deflater(pure_rust_png: bool, level: u8) -> oxipng::Deflater {
    if pure_rust_png {
        oxipng::Deflater::Zenflate { compression: level }
    } else {
        oxipng::Deflater::Libdeflater { compression: level }
    }
}

/// The fast tier (#28): oxipng's fastest preset at libdeflate level 3. On a 2880 × 1800
/// screenshot on an M3 Pro this takes about 100 ms after the 30 ms decode, inside the 150 ms
/// budget for the first result. Higher levels gain a few percent and cost the margin.
const FAST_OXIPNG_LEVEL: u8 = 0;
const FAST_DEFLATE_LEVEL: u8 = 3;

/// How much longer quantette's search is taken to last than libimagequant's on the same image,
/// to decide whether it still fits in the budget. On the opaque fixtures of
/// docs/benchmarks/2026-11-29-libimagequant.md, the longest quantette took against
/// libimagequant is 1.18 times (`article@1x` at Smallest, 206 ms against 174 ms); 1.5 leaves
/// margin.
const QUANTETTE_TIME_FACTOR: f64 = 1.5;

/// Palette sizes the search tries, smallest first. Bigger palettes score higher; the search
/// looks for the smallest one that still meets the target.
const PALETTE_SIZES: [u16; 12] = [2, 4, 8, 16, 24, 32, 48, 64, 96, 128, 192, 256];

/// Returns every candidate found within the budget; the caller keeps the smallest.
/// `own_png_quantizer` runs the engine's own quantizer instead of libimagequant.
///
/// The pure-Rust decoder reads the whole input once. Only then does oxipng see the bytes, on
/// its own thread, while this thread searches palettes on the decoded pixels; the slower of
/// the two sets the time.
pub(crate) fn optimize(
    input: &[u8],
    target: Option<f64>,
    pure_rust_png: bool,
    own_png_quantizer: bool,
    deadline: &Deadline,
) -> Result<Search, EngineError> {
    let (decoded, facts) = decode_png(input)?;
    let content = content::classify(&decoded.rgba, 4, decoded.width, decoded.height);
    let transparent = has_transparency(&decoded.rgba);
    let pixels = u64::from(decoded.width) * u64::from(decoded.height);
    let (lossless, lossy) = std::thread::scope(|scope| {
        let lossless = scope.spawn(|| lossless(input, pixels, pure_rust_png, deadline));
        let first = if own_png_quantizer {
            Quantizer::Own
        } else {
            Quantizer::Libimagequant
        };
        let lossy = target.map(|target| {
            lossy(
                input,
                decoded,
                &facts,
                target,
                first,
                pure_rust_png,
                deadline,
            )
        });
        let lossless = lossless
            .join()
            .unwrap_or_else(|panic| std::panic::resume_unwind(panic));
        (lossless, lossy)
    });
    let mut search = Search {
        content: Some(content),
        transparent,
        ..Search::default()
    };
    for result in [lossless, lossy.unwrap_or(Ok(None))] {
        match result {
            Ok(candidate) => search.candidates.extend(candidate),
            Err(EncodeFailed) => search.encode_failed = true,
        }
    }
    Ok(search)
}

/// The fast tier: one fast oxipng compression, lossless, with no quality search. Like
/// [`optimize`], oxipng only sees bytes the pure-Rust decoder accepted.
pub(crate) fn fast(input: &[u8], pure_rust_png: bool) -> Result<Search, EngineError> {
    // The pixels are freed before oxipng runs.
    let transparent = has_transparency(&decode_png(input)?.0.rgba);
    let mut opts = oxipng::Options::from_preset(FAST_OXIPNG_LEVEL);
    opts.deflater = deflater(pure_rust_png, FAST_DEFLATE_LEVEL);
    let mut search = Search {
        transparent,
        ..Search::default()
    };
    match FAST_POOL.install(|| oxipng::optimize_from_memory(input, &opts)) {
        Ok(bytes) => search.candidates.push(Candidate {
            bytes,
            score: 100.0,
        }),
        Err(_) => search.encode_failed = true,
    }
    Ok(search)
}

/// The fast tier's own threads, for all of its oxipng work. Everything else in the engine uses
/// rayon's global pool, where a cancelled search's work can run on for a second after the next
/// copy's fast tier starts (#42). With a pool of its own, the fast tier never queues behind that
/// work, and at the user-interactive quality of service its threads get the cores first.
static FAST_POOL: LazyLock<rayon::ThreadPool> = LazyLock::new(|| {
    rayon::ThreadPoolBuilder::new()
        .thread_name(|i| format!("scrunch-fast-{i}"))
        .start_handler(|_| user_interactive())
        .build()
        .expect("the fast tier's thread pool starts")
});

/// Gives the calling thread the user-interactive quality of service, the first to get a core.
fn user_interactive() {
    #[cfg(target_vendor = "apple")]
    // SAFETY: sets the calling thread's own quality of service; there are no pointers.
    unsafe {
        libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE, 0);
    }
}

/// oxipng or libimagequant failed on input the decoder accepted.
struct EncodeFailed;

/// oxipng on the input of `pixels` pixels, pixel-identical. Ok(None) when the budget allowed
/// no compression.
fn lossless(
    input: &[u8],
    pixels: u64,
    pure_rust_png: bool,
    deadline: &Deadline,
) -> Result<Option<Candidate>, EncodeFailed> {
    let first = estimate(Step::Compression, pixels);
    let bytes = compress(pure_rust_png, deadline, first, |opts| {
        oxipng::optimize_from_memory(input, opts).ok()
    })?;
    Ok(bytes.map(|bytes| Candidate {
        bytes,
        score: 100.0,
    }))
}

/// Runs oxipng through `run` at its level 2. With no budget, once. Under a budget, up the
/// deflate ladder while the next level is expected to fit, keeping the smallest output: the
/// first level by `first` ([`Deadline::allows_first`]), each later one from the time the last
/// took. With Pure-Rust PNG compression on, a cancel, or under a budget the budget's end plus
/// the slack ([`Deadline::compression_stop`]), also stops the compression that runs: a run it
/// stopped is out of time, not failed, though oxipng may then return no output.
/// Ok(None) when the budget allowed no run; Err when a run failed and none succeeded.
fn compress(
    pure_rust_png: bool,
    deadline: &Deadline,
    first: Duration,
    run: impl Fn(&oxipng::Options) -> Option<Vec<u8>>,
) -> Result<Option<Vec<u8>>, EncodeFailed> {
    let run = |opts: &oxipng::Options| {
        let _running = Running::start();
        run(opts)
    };
    let mut opts = oxipng::Options::from_preset(OXIPNG_LEVEL);
    // Only zenflate gets the stop token: oxipng gives it to no other deflater, as C libdeflate
    // has no check to stop at and always runs a compression to its end.
    if pure_rust_png {
        if let oxipng::Deflater::Libdeflater { compression } = opts.deflater {
            opts.deflater = deflater(true, compression);
        }
        opts.stop = Some(oxipng::StopToken::new(deadline.compression_stop()));
    }
    let stopped = |opts: &oxipng::Options| {
        opts.stop
            .as_ref()
            .is_some_and(oxipng::StopToken::should_stop)
    };
    if deadline.remaining().is_none() {
        // With no budget, only a cancel stops the run, and a cancelled search is out of time.
        return match run(&opts) {
            Some(output) => Ok(Some(output)),
            None if stopped(&opts) => Ok(None),
            None => Err(EncodeFailed),
        };
    }
    let mut best: Option<Vec<u8>> = None;
    let mut failed = false;
    let mut last: Option<Duration> = None;
    for (level, ratio) in DEFLATE_LADDER {
        let fits = match last {
            None => deadline.allows_first(first),
            Some(last) => deadline.allows(last * ratio),
        };
        if !fits {
            break;
        }
        opts.deflater = deflater(pure_rust_png, level);
        opts.timeout = deadline.remaining();
        let (output, elapsed) = timed(|| run(&opts));
        last = Some(elapsed);
        // A compression the stop token ended is out of time, even on the ladder's last level.
        let stopped = stopped(&opts);
        if stopped {
            deadline.allows(Duration::ZERO);
        }
        match output {
            Some(output) if best.as_ref().is_none_or(|b| output.len() < b.len()) => {
                best = Some(output)
            }
            Some(_) => {}
            None if stopped => {}
            None => failed = true,
        }
    }
    if best.is_none() && failed {
        return Err(EncodeFailed);
    }
    Ok(best)
}

/// How many oxipng compressions of the final tier ([`compress`]) run now, in this process.
static COMPRESSIONS_RUNNING: AtomicU32 = AtomicU32::new(0);

/// How many oxipng compressions of the final tier run now, in this process, including those of
/// cancelled searches. For tests, to cancel a search while it compresses (#42), not for the app.
#[doc(hidden)]
#[uniffi::export]
pub fn compressions_running() -> u32 {
    COMPRESSIONS_RUNNING.load(Ordering::SeqCst)
}

/// Counts one compression in [`COMPRESSIONS_RUNNING`] while it lives.
struct Running;

impl Running {
    fn start() -> Self {
        COMPRESSIONS_RUNNING.fetch_add(1, Ordering::SeqCst);
        Running
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        COMPRESSIONS_RUNNING.fetch_sub(1, Ordering::SeqCst);
    }
}

/// The palette quantizers the lossy search runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Quantizer {
    /// libimagequant, the pngquant engine: every image, alpha included.
    Libimagequant,
    /// quantette's k-means: opaque images only, and only while the budget has room.
    Quantette,
    /// The engine's own quantizer (#184), instead of libimagequant when the option is on:
    /// every image, alpha included.
    Own,
}

/// A quantized image: palette and one index per pixel.
struct Quantized {
    palette: Vec<RGBA>,
    indices: Vec<u8>,
}

/// What every palette trial works on: the input's pixels and the metric's reference side.
struct Trials {
    /// 8-bit RGBA, the decoder's own buffer: the only copy of the pixels the search keeps.
    rgba: Vec<u8>,
    /// Some pixel has alpha 0.
    has_clear_pixels: bool,
    width: u32,
    height: u32,
    scorer: Scorer,
}

impl Trials {
    /// None when the image is not eligible (animated, or more than 8 bits per channel), or the
    /// budget ran out.
    fn new(decoded: DecodedImage, facts: &PngFacts, deadline: &Deadline) -> Option<Self> {
        if facts.animated || facts.sixteen_bit {
            return None;
        }
        let DecodedImage {
            width,
            height,
            rgba,
        } = decoded;
        let has_clear_pixels = rgba.as_chunks::<4>().0.iter().any(|p| p[3] == 0);
        let scorer =
            Scorer::for_rgba(&rgba, width, height, facts.icc_profile.as_deref(), deadline)?;
        Some(Self {
            rgba,
            has_clear_pixels,
            width,
            height,
            scorer,
        })
    }

    /// Every pixel is opaque, so quantette can run too.
    fn opaque(&self) -> bool {
        self.scorer.opaque()
    }

    /// Quantizes to `size` colors and scores the result. Ok(None) when the budget stopped the
    /// metric or the search was cancelled (#11); the quantizer failing otherwise is an encode
    /// failure.
    fn run(
        &self,
        quantizer: Quantizer,
        size: u16,
        dither: bool,
        deadline: &Deadline,
    ) -> Result<Option<(f64, Quantized)>, EncodeFailed> {
        let quantized = match quantizer {
            Quantizer::Libimagequant => self.quantize_with_libimagequant(size, dither, deadline),
            Quantizer::Quantette => self.quantize_with_quantette(size, dither),
            Quantizer::Own => self.quantize_with_own(size, dither, deadline),
        };
        // A cancel stops libimagequant between its stages; then, or after quantette, the trial
        // ends before the metric (#11).
        if deadline.stop_if_cancelled() {
            return Ok(None);
        }
        // The own quantizer returns nothing only when the cancel or the budget stopped it.
        let Some(quantized) = quantized else {
            return match quantizer {
                Quantizer::Own => Ok(None),
                _ => Err(EncodeFailed),
            };
        };
        let pixels = quantized
            .indices
            .iter()
            .map(|&i| quantized.palette[usize::from(i)])
            .flat_map(|c| [c.r, c.g, c.b, c.a])
            .collect::<Vec<u8>>();
        Ok(self
            .scorer
            .score_rgba(&pixels, deadline)
            .map(|score| (score, quantized)))
    }

    /// libimagequant at its default speed, with no quality floor, so it always returns a
    /// palette of at most `size` colors. Dithering is libimagequant's full Floyd–Steinberg.
    /// None also when the search was cancelled: libimagequant then stops at its next progress
    /// report.
    fn quantize_with_libimagequant(
        &self,
        size: u16,
        dither: bool,
        deadline: &Deadline,
    ) -> Option<Quantized> {
        #[cfg(test)]
        hooks::record(Quantizer::Libimagequant);
        #[cfg(test)]
        if hooks::libimagequant_fails() {
            return None;
        }
        let chunks = self.rgba.as_chunks::<4>().0;
        const { assert!(size_of::<RGBA>() == 4 && align_of::<RGBA>() == 1) };
        // SAFETY: RGBA is four u8 fields in r, g, b, a order (repr(C)), with the size and
        // alignment of [u8; 4], so the pixels are viewed in place rather than copied.
        let pixels =
            unsafe { std::slice::from_raw_parts(chunks.as_ptr().cast::<RGBA>(), chunks.len()) };
        let mut attr = imagequant::new();
        let cancellation = deadline.cancellation();
        attr.set_progress_callback(move |_| stop_when(&cancellation));
        attr.set_max_colors(u32::from(size)).ok()?;
        attr.set_quality(0, 100).ok()?;
        let mut image = attr
            .new_image_borrowed(pixels, self.width as usize, self.height as usize, 0.0)
            .ok()?;
        if self.has_clear_pixels {
            // Fully transparent areas stay exactly transparent, not faintly visible.
            image.add_fixed_color(RGBA::new(0, 0, 0, 0)).ok()?;
        }
        let mut result = attr.quantize(&mut image).ok()?;
        let cancellation = deadline.cancellation();
        result.set_progress_callback(move |_| stop_when(&cancellation));
        result
            .set_dithering_level(if dither { 1.0 } else { 0.0 })
            .ok()?;
        let (palette, indices) = result.remapped(&mut image).ok()?;
        Some(Quantized { palette, indices })
    }

    /// The engine's own quantizer (#184). It stops at its next check once the search is
    /// cancelled or the budget runs out, and then returns None.
    fn quantize_with_own(&self, size: u16, dither: bool, deadline: &Deadline) -> Option<Quantized> {
        #[cfg(test)]
        hooks::record(Quantizer::Own);
        let quantized =
            crate::quantize::quantize(&self.rgba, self.width, self.height, size, dither, deadline)?;
        Some(Quantized {
            palette: quantized
                .palette
                .iter()
                .map(|&[r, g, b, a]| RGBA::new(r, g, b, a))
                .collect(),
            indices: quantized.indices,
        })
    }

    /// quantette's k-means, for opaque images only: it has no alpha. Dithering is
    /// Floyd–Steinberg.
    fn quantize_with_quantette(&self, size: u16, dither: bool) -> Option<Quantized> {
        #[cfg(test)]
        hooks::record(Quantizer::Quantette);
        let pixels: Vec<Srgb<u8>> = self
            .rgba
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&[r, g, b, _]| Srgb::new(r, g, b))
            .collect();
        let image = ImageRef::new(self.width, self.height, &pixels).ok()?;
        let (palette, indices) = Pipeline::new()
            .palette_size(PaletteSize::try_from(size).ok()?)
            .quantize_method(QuantizeMethod::kmeans())
            .ditherer(dither.then(FloydSteinberg::new))
            .parallel(true)
            .input_image(image)
            .output_srgb8_indexed_image()
            .into_parts();
        let palette = palette
            .iter()
            .map(|c| RGBA::new(c.red, c.green, c.blue, 255))
            .collect();
        Some(Quantized { palette, indices })
    }
}

/// libimagequant's answer to a progress report: stop once the search is cancelled.
fn stop_when(cancellation: &Cancellation) -> imagequant::ControlFlow {
    if cancellation.is_cancelled() {
        imagequant::ControlFlow::Break
    } else {
        imagequant::ControlFlow::Continue
    }
}

/// The lossy PNG: the smallest palette that meets `target`, from the `first` quantizer
/// (libimagequant, or the own quantizer) and, on opaque images while the budget has room,
/// quantette too. Neither quantizer wins everywhere (see
/// docs/benchmarks/2026-11-29-libimagequant.md), so this keeps the smaller output. On a tie,
/// the first quantizer's.
///
/// Returns Ok(None) when the image is not eligible (see [`Trials::new`]), nothing passes, or
/// the budget ran out.
fn lossy(
    input: &[u8],
    decoded: DecodedImage,
    facts: &PngFacts,
    target: f64,
    first_quantizer: Quantizer,
    pure_rust_png: bool,
    deadline: &Deadline,
) -> Result<Option<Candidate>, EncodeFailed> {
    let pixels = u64::from(decoded.width) * u64::from(decoded.height);
    if !deadline.allows_first(estimate(Step::PaletteTrial, pixels)) {
        return Ok(None);
    }
    let (trials, setup_time) = timed(|| Trials::new(decoded, facts, deadline));
    // Measurement only (#281).
    #[cfg(feature = "first-trial-probe")]
    eprintln!(
        "FIRST_TRIAL_SETUP {{\"setup_ms\":{:.3}}}",
        setup_time.as_secs_f64() * 1000.0
    );
    let Some(trials) = trials else {
        return Ok(None);
    };
    let first_trial = first_trial_estimate(setup_time);
    let search = |quantizer| {
        palettes(
            &trials,
            quantizer,
            input,
            target,
            pure_rust_png,
            deadline,
            first_trial,
        )
    };
    let (first, first_time) = timed(|| search(first_quantizer));
    #[cfg(test)]
    let first_time = hooks::libimagequant_took().unwrap_or(first_time);
    #[cfg(test)]
    let quantette_off = hooks::quantette_off();
    #[cfg(not(test))]
    let quantette_off = false;
    // quantette has no alpha. It runs only when a search QUANTETTE_TIME_FACTOR times as long as
    // the first quantizer's still fits; its trials then check the deadline as libimagequant's do.
    // Skipping it is not running out of time, so this asks for the time left without
    // recording a cut-short search.
    let estimate = first_time.mul_f64(QUANTETTE_TIME_FACTOR);
    let fits = deadline.remaining().is_none_or(|left| left > estimate);
    if !trials.opaque() || quantette_off || !fits {
        return first;
    }
    // Either quantizer failing leaves the other's output. When the first failed and quantette
    // found nothing, the failure stands.
    match (first, search(Quantizer::Quantette)) {
        (Ok(first), Ok(second)) => Ok([first, second]
            .into_iter()
            .flatten()
            .min_by_key(|c| c.bytes.len())),
        (Ok(first), Err(EncodeFailed)) => Ok(first),
        (Err(EncodeFailed), Ok(Some(second))) => Ok(Some(second)),
        (Err(EncodeFailed), _) => Err(EncodeFailed),
    }
}

/// How long the first palette trial is expected to take, from how long the setup took: 1.25
/// times as long. A trial quantizes, then runs the metric that the setup prepared, so it often
/// takes longer (on a 6K opaque screenshot the setup takes 340 ms and the first trial 700 ms, M3
/// Pro). But the setup's time varies much more than the trial's. On the rig, on `photo.png`, the
/// setup took 80 to 409 ms, slowest in a new process, and the trial 320 to 464 ms; in a new
/// process the trial took 0.9 to 1.3 times the setup. Twice the setup refused trials that fit
/// in 24 of 60 runs there; 1.25 times, in none of the 240 runs measured (#281,
/// docs/benchmarks/2026-12-14-first-palette-trial.md). A trial that takes longer than this
/// estimate is still bounded by the check before the setup, which counts a whole trial at the
/// worst-case rate against the budget plus the slack.
fn first_trial_estimate(setup_time: Duration) -> Duration {
    setup_time * 5 / 4
}

/// Searches palette sizes from `quantizer` for the smallest one that meets `target`, then
/// encodes it. `first_estimate` is how long the first trial is expected to take.
///
/// Two families of trials, without and then with Floyd–Steinberg dithering. Without dithering
/// is tried first because it compresses much better (flat UI areas stay flat); dithering
/// scores higher on gradients and photos, so it is the fallback when no plain palette passes.
/// In each family, 256 colors is tried first: when that fails, no smaller palette passes, so
/// the family costs one trial. Otherwise a binary search finds the smallest passing size.
///
/// Returns Ok(None) when nothing passes or the budget ran out.
fn palettes(
    trials: &Trials,
    quantizer: Quantizer,
    input: &[u8],
    target: f64,
    pure_rust_png: bool,
    deadline: &Deadline,
    first_estimate: Duration,
) -> Result<Option<Candidate>, EncodeFailed> {
    // None when the budget ran out. A trial cannot be stopped inside the quantizer, and the
    // metric stops only between its scales. Before the first trial, the estimate is
    // `first_estimate`; then the last trial's time.
    let mut trial_time = first_estimate;
    #[cfg(feature = "first-trial-probe")]
    let mut probe_first = true;
    let mut trial = |size: u16, dither: bool| -> Result<Option<(f64, Quantized)>, EncodeFailed> {
        // Measurement only (#281): the first trial's check, then its real time. A refused
        // trial runs anyway with no budget, and its result is thrown away.
        #[cfg(feature = "first-trial-probe")]
        if std::mem::take(&mut probe_first) {
            let left = deadline.remaining();
            let allowed = deadline.allows(trial_time);
            let (result, elapsed) = if allowed {
                timed(|| trials.run(quantizer, size, dither, deadline))
            } else {
                let unlimited = Deadline::new(None);
                let (_, elapsed) = timed(|| trials.run(quantizer, size, dither, &unlimited));
                (Ok(None), elapsed)
            };
            let ms = |d: Duration| d.as_secs_f64() * 1000.0;
            eprintln!(
                "FIRST_TRIAL_PROBE {{\"quantizer\":\"{quantizer:?}\",\"estimate_ms\":{:.3},\
                 \"left_ms\":{},\"refused\":{},\"actual_ms\":{:.3},\"completed\":{}}}",
                ms(trial_time),
                left.map_or("null".to_string(), |l| format!("{:.3}", ms(l))),
                !allowed,
                ms(elapsed),
                matches!(result, Ok(Some(_))),
            );
            trial_time = elapsed;
            return result;
        }
        if !deadline.allows(trial_time) {
            return Ok(None);
        }
        let (result, elapsed) = timed(|| trials.run(quantizer, size, dither, deadline));
        trial_time = elapsed;
        result
    };

    let mut best = None;
    for dither in [false, true] {
        let top = PALETTE_SIZES.len() - 1;
        let Some((score, quantized)) = trial(PALETTE_SIZES[top], dither)? else {
            break;
        };
        if score < target {
            continue;
        }
        best = Some((score, quantized));
        // Invariant: PALETTE_SIZES[hi] passes; every size below lo is known or assumed to fail.
        let (mut lo, mut hi) = (0, top);
        while lo < hi {
            let mid = (lo + hi) / 2;
            let Some((score, quantized)) = trial(PALETTE_SIZES[mid], dither)? else {
                break;
            };
            if score >= target {
                hi = mid;
                best = Some((score, quantized));
            } else {
                lo = mid + 1;
            }
        }
        break;
    }

    let Some((score, quantized)) = best else {
        return Ok(None);
    };
    let bytes = encode(
        input,
        trials.width,
        trials.height,
        quantized,
        pure_rust_png,
        deadline,
    )?;
    Ok(bytes.map(|bytes| Candidate { bytes, score }))
}

/// One trial of the lossy search at a fixed palette size, outside the search: the PNG the search
/// would write and its score. For the calibration benchmark (#29), not for the app. None when
/// the input is not eligible for the lossy search or a step fails.
pub fn palette_trial(input: &[u8], size: u16, dither: bool) -> Option<Candidate> {
    let (decoded, facts) = decode_png(input).ok()?;
    let deadline = Deadline::new(None);
    let trials = Trials::new(decoded, &facts, &deadline)?;
    let (score, quantized) = trials
        .run(Quantizer::Libimagequant, size, dither, &deadline)
        .ok()??;
    let bytes = encode(
        input,
        trials.width,
        trials.height,
        quantized,
        // The C back end: a benchmark helper, with no setting to follow.
        false,
        &deadline,
    )
    .ok()??;
    Some(Candidate { bytes, score })
}

/// Encodes the palette image with oxipng, carrying over the input's color and density chunks
/// (iCCP, sRGB, gAMA, cHRM, pHYs and the like), so it shows with the same colors and size.
fn encode(
    input: &[u8],
    width: u32,
    height: u32,
    quantized: Quantized,
    pure_rust_png: bool,
    deadline: &Deadline,
) -> Result<Option<Vec<u8>>, EncodeFailed> {
    let palette = quantized
        .palette
        .iter()
        .map(|c| oxipng::RGBA8::new(c.r, c.g, c.b, c.a))
        .collect();
    let mut raw = oxipng::RawImage::new(
        width,
        height,
        oxipng::ColorType::Indexed { palette },
        oxipng::BitDepth::Eight,
        quantized.indices,
    )
    .map_err(|_| EncodeFailed)?;
    for (name, data) in ancillary_chunks(input) {
        raw.add_png_chunk(name, data);
    }
    let first = estimate(
        Step::PaletteCompression,
        u64::from(width) * u64::from(height),
    );
    compress(pure_rust_png, deadline, first, |opts| {
        raw.create_optimized_png(opts).ok()
    })
}

/// Ancillary chunks that still describe the image after quantization. Drops chunks tied to the
/// old color type or palette (tRNS, bKGD, hIST, sBIT, sPLT) and animation chunks. Only called on
/// input the pure-Rust decoder accepted; every length is still checked.
pub(crate) fn ancillary_chunks(input: &[u8]) -> Vec<([u8; 4], Vec<u8>)> {
    const DROP: [&[u8; 4]; 8] = [
        b"tRNS", b"bKGD", b"hIST", b"sBIT", b"sPLT", b"acTL", b"fcTL", b"fdAT",
    ];
    let mut chunks = Vec::new();
    let mut rest = input.get(8..).unwrap_or_default();
    while rest.len() >= 12 {
        let len = u32::from_be_bytes([rest[0], rest[1], rest[2], rest[3]]) as usize;
        let name = [rest[4], rest[5], rest[6], rest[7]];
        let Some(data) = rest.get(8..8 + len) else {
            break;
        };
        if &name == b"IEND" {
            break;
        }
        let ancillary = name[0].is_ascii_lowercase();
        if ancillary && !DROP.contains(&&name) {
            chunks.push((name, data.to_vec()));
        }
        rest = rest.get(12 + len..).unwrap_or_default();
    }
    chunks
}

/// Test hooks: turn quantette off, make libimagequant fail, set how long the libimagequant search is taken to have
/// lasted, and count the quantizations per quantizer.
#[cfg(test)]
pub(crate) mod hooks {
    use super::Quantizer;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::time::Duration;

    static QUANTETTE_OFF: AtomicBool = AtomicBool::new(false);
    static LIBIMAGEQUANT_FAILS: AtomicBool = AtomicBool::new(false);
    static LIBIMAGEQUANT_TOOK: Mutex<Option<Duration>> = Mutex::new(None);
    static LIBIMAGEQUANT_RUNS: AtomicUsize = AtomicUsize::new(0);
    static QUANTETTE_RUNS: AtomicUsize = AtomicUsize::new(0);
    static OWN_RUNS: AtomicUsize = AtomicUsize::new(0);
    /// Tests that touch the hooks hold this, so they do not see each other's settings.
    pub static LOCK: Mutex<()> = Mutex::new(());

    pub fn set(quantette_off: bool, libimagequant_took: Option<Duration>) {
        QUANTETTE_OFF.store(quantette_off, Ordering::SeqCst);
        LIBIMAGEQUANT_FAILS.store(false, Ordering::SeqCst);
        *LIBIMAGEQUANT_TOOK.lock().unwrap_or_else(|e| e.into_inner()) = libimagequant_took;
        LIBIMAGEQUANT_RUNS.store(0, Ordering::SeqCst);
        QUANTETTE_RUNS.store(0, Ordering::SeqCst);
        OWN_RUNS.store(0, Ordering::SeqCst);
    }

    /// Makes every libimagequant quantization fail, until the next [`set`].
    pub fn fail_libimagequant() {
        LIBIMAGEQUANT_FAILS.store(true, Ordering::SeqCst);
    }

    pub(super) fn libimagequant_fails() -> bool {
        LIBIMAGEQUANT_FAILS.load(Ordering::SeqCst)
    }

    pub fn runs(quantizer: Quantizer) -> usize {
        match quantizer {
            Quantizer::Libimagequant => LIBIMAGEQUANT_RUNS.load(Ordering::SeqCst),
            Quantizer::Quantette => QUANTETTE_RUNS.load(Ordering::SeqCst),
            Quantizer::Own => OWN_RUNS.load(Ordering::SeqCst),
        }
    }

    pub(super) fn quantette_off() -> bool {
        QUANTETTE_OFF.load(Ordering::SeqCst)
    }

    pub(super) fn libimagequant_took() -> Option<Duration> {
        *LIBIMAGEQUANT_TOOK.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(super) fn record(quantizer: Quantizer) {
        match quantizer {
            Quantizer::Libimagequant => LIBIMAGEQUANT_RUNS.fetch_add(1, Ordering::SeqCst),
            Quantizer::Quantette => QUANTETTE_RUNS.fetch_add(1, Ordering::SeqCst),
            Quantizer::Own => OWN_RUNS.fetch_add(1, Ordering::SeqCst),
        };
    }
}

#[cfg(test)]
mod tests {
    use std::sync::MutexGuard;
    use std::time::Duration;

    use super::{
        OXIPNG_LEVEL, Quantized, Quantizer, deflater, encode, first_trial_estimate, hooks, lossy,
    };
    use crate::budget::{Deadline, LAST_STEP_SLACK};
    use crate::decode_png;
    use crate::test_common as common;

    /// A budget no test comes near.
    const HOUR: Duration = Duration::from_secs(3600);

    /// The first trial is estimated at 1.25 times the setup's time (#281). The slowest setup of
    /// the rig runs on `photo.png` that refused the trial, 409 ms with 546 ms left (the trial
    /// took 382 ms), now starts it; a setup that used most of the budget still refuses it.
    #[test]
    fn first_trial_estimate_is_a_quarter_more_than_the_setup() {
        let ms = Duration::from_millis;
        assert_eq!(first_trial_estimate(ms(400)), ms(500));
        assert!(Deadline::standing_still(ms(546)).allows(first_trial_estimate(ms(409))));
        assert!(!Deadline::standing_still(ms(100)).allows(first_trial_estimate(ms(900))));
    }

    /// The target of the quantizer benchmark (docs/benchmarks/2026-11-29-libimagequant.md): the
    /// Balanced of that time. Fixed, so the quantizer facts below do not move with Balanced (#92).
    const TARGET: f64 = 85.0;

    /// The quantizations a search ran, per quantizer.
    struct Runs {
        libimagequant: usize,
        quantette: usize,
        own: usize,
    }

    impl Runs {
        /// What the hooks counted since the last [`hooks::set`].
        fn counted() -> Self {
            Self {
                libimagequant: hooks::runs(Quantizer::Libimagequant),
                quantette: hooks::runs(Quantizer::Quantette),
                own: hooks::runs(Quantizer::Own),
            }
        }
    }

    /// The lossy search on `input` at [`TARGET`], under a budget of an hour, with the hooks set;
    /// and the quantizations per quantizer. Holds the hooks' lock while it runs.
    fn lossy_png(
        input: &[u8],
        quantette_off: bool,
        libimagequant_took: Option<Duration>,
    ) -> (Option<crate::Candidate>, Runs) {
        lossy_png_with(input, quantette_off, libimagequant_took, false)
    }

    /// [`lossy_png`], with libimagequant failing when `libimagequant_fails`.
    fn lossy_png_with(
        input: &[u8],
        quantette_off: bool,
        libimagequant_took: Option<Duration>,
        libimagequant_fails: bool,
    ) -> (Option<crate::Candidate>, Runs) {
        lossy_png_from(
            input,
            Quantizer::Libimagequant,
            quantette_off,
            libimagequant_took,
            libimagequant_fails,
        )
    }

    /// [`lossy_png_with`] with `first` as the first quantizer; the quantizations of
    /// libimagequant, quantette and the own quantizer.
    fn lossy_png_from(
        input: &[u8],
        first: Quantizer,
        quantette_off: bool,
        libimagequant_took: Option<Duration>,
        libimagequant_fails: bool,
    ) -> (Option<crate::Candidate>, Runs) {
        let _lock: MutexGuard<'_, ()> = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set(quantette_off, libimagequant_took);
        if libimagequant_fails {
            hooks::fail_libimagequant();
        }
        let (decoded, facts) = decode_png(input).unwrap();
        let deadline = Deadline::new(Some(HOUR));
        let found = lossy(input, decoded, &facts, TARGET, first, false, &deadline)
            .ok()
            .unwrap();
        let runs = Runs::counted();
        hooks::set(false, None);
        (found, runs)
    }

    /// The benchmark (docs/benchmarks/2026-11-29-libimagequant.md) has quantette smaller on
    /// `code` and `chart` at 85, libimagequant on `settings`.
    #[test]
    fn on_opaque_screenshots_the_output_is_never_larger_than_libimagequant_alone() {
        for name in ["code@1x", "chart@1x", "settings@1x"] {
            let input = common::fixture(&format!("screenshots/{name}.png"));
            let (alone, alone_runs) = lossy_png(&input, true, None);
            let (both, runs) = lossy_png(&input, false, None);
            let (alone, both) = (alone.unwrap(), both.unwrap());

            assert_eq!(alone_runs.quantette, 0, "{name}");
            assert!(runs.libimagequant > 0 && runs.quantette > 0, "{name}");
            assert!(both.score >= TARGET, "{name}");
            assert!(both.bytes.len() <= alone.bytes.len(), "{name}");
            if name == "settings@1x" {
                assert_eq!(both.bytes, alone.bytes, "{name}");
            } else {
                assert!(
                    both.bytes.len() < alone.bytes.len(),
                    "{name}: quantette not picked"
                );
            }
        }
    }

    /// libimagequant taken to have used two of the hour: a quantette search as long would not
    /// fit, though each of its trials would.
    #[test]
    fn when_the_budget_has_no_room_after_libimagequant_quantette_does_not_run() {
        let input = common::fixture("screenshots/code@1x.png");
        let (alone, _) = lossy_png(&input, true, None);

        let (found, runs) = lossy_png(&input, false, Some(2 * HOUR));

        assert!(runs.libimagequant > 0);
        assert_eq!(runs.quantette, 0);
        assert_eq!(found.unwrap().bytes, alone.unwrap().bytes);
    }

    /// Opaque noise, 64 × 64, already compressed losslessly: no 256-color palette scores
    /// Balanced on noise, and oxipng finds nothing more to remove.
    fn incompressible_opaque_png() -> Vec<u8> {
        let mut state = 0x2545_f491_u32;
        let rgba: Vec<u8> = (0..64 * 64)
            .flat_map(|_| {
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
                let [r, g, b, _] = state.to_le_bytes();
                [r, g, b, 255]
            })
            .collect();
        let png = common::encode_rgba(64, 64, &rgba);
        let lossless = crate::optimize(
            png,
            crate::OptimizeOptions {
                quality: crate::Quality::Lossless,
                time_budget_ms: None,
                metadata: Default::default(),
                shrink_hdr: true,
                pure_rust_png: false,
                own_png_quantizer: false,
                pure_rust_webp: false,
                pure_rust_jpeg: false,
            },
        )
        .unwrap();
        lossless.bytes
    }

    /// Skipping quantette is a choice, not running out of time.
    #[test]
    fn when_quantette_is_skipped_and_nothing_beats_the_input_the_input_is_already_optimal() {
        let input = incompressible_opaque_png();
        let _lock: MutexGuard<'_, ()> = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set(false, Some(2 * HOUR));

        let result = crate::optimize(
            input.clone(),
            crate::OptimizeOptions {
                quality: crate::Quality::Balanced,
                time_budget_ms: Some(HOUR.as_millis() as u64),
                metadata: Default::default(),
                shrink_hdr: true,
                pure_rust_png: false,
                own_png_quantizer: false,
                pure_rust_webp: false,
                pure_rust_jpeg: false,
            },
        )
        .unwrap();
        let (libimagequant, quantette) = (
            hooks::runs(Quantizer::Libimagequant),
            hooks::runs(Quantizer::Quantette),
        );
        hooks::set(false, None);

        assert!(libimagequant > 0);
        assert_eq!(quantette, 0);
        assert_eq!(result.bytes, input);
        assert_eq!(
            result.report.unchanged_reason,
            Some(crate::UnchangedReason::AlreadyOptimal)
        );
    }

    /// quantette may take longer than libimagequant: a search 0.7 of the hour long leaves room
    /// for one as long, but not for one half as long again.
    #[test]
    fn quantette_runs_only_when_a_search_longer_than_libimagequant_still_fits() {
        let input = common::fixture("screenshots/code@1x.png");

        let (_, runs) = lossy_png(&input, false, Some(HOUR.mul_f64(0.7)));

        assert_eq!(runs.quantette, 0);
    }

    /// On `code@1x` quantette's output is the smaller, so it is what both quantizers give.
    #[test]
    fn when_libimagequant_fails_on_an_opaque_image_quantette_still_runs() {
        let input = common::fixture("screenshots/code@1x.png");
        let (both, _) = lossy_png(&input, false, None);

        let (found, runs) = lossy_png_with(&input, false, None, true);

        assert!(runs.quantette > 0);
        assert_eq!(found.unwrap().bytes, both.unwrap().bytes);
    }

    #[test]
    fn a_transparent_image_is_quantized_with_libimagequant_only() {
        let input = common::window_with_shadow("screenshots/code@1x.png");
        let (alone, _) = lossy_png(&input, true, None);

        let (found, runs) = lossy_png(&input, false, None);

        assert!(runs.libimagequant > 0);
        assert_eq!(runs.quantette, 0);
        assert_eq!(found.unwrap().bytes, alone.unwrap().bytes);
    }

    /// oxipng on `input` at the final search's preset and level 11, with zenflate and the stop
    /// token of `deadline`, as `compress` runs it.
    fn zenflate_level_11(input: &[u8], deadline: &Deadline) -> Vec<u8> {
        let mut opts = oxipng::Options::from_preset(OXIPNG_LEVEL);
        opts.deflater = deflater(true, 11);
        opts.stop = Some(oxipng::StopToken::new(deadline.compression_stop()));
        oxipng::optimize_from_memory(input, &opts).unwrap()
    }

    /// Under a budget, zenflate stops a compression that runs past the budget's end plus the
    /// slack, as it stops one on a cancel (#183). The stop comes 100 ms into a level 11
    /// compression of `screenshot.png`, which takes about 3 s (M3 Pro, release build): oxipng
    /// finds nothing, and writes what it writes when cancelled before it starts.
    #[test]
    fn a_pure_rust_compression_stops_at_the_budgets_end_plus_the_slack() {
        let input = common::fixture("screenshot.png");
        let stopped_in_the_run = Deadline::overrun_by(LAST_STEP_SLACK - Duration::from_millis(100));
        let stopped = zenflate_level_11(&input, &stopped_in_the_run);
        let cancellation = crate::Cancellation::new();
        cancellation.cancel();
        let cancelled = Deadline::cancellable(None, cancellation);
        let nothing_found = zenflate_level_11(&input, &cancelled);
        assert!(
            stopped == nothing_found,
            "{} bytes, where a stopped compression writes {}",
            stopped.len(),
            nothing_found.len()
        );
    }

    /// A palette compression that a cancel stops mid-run leaves the input unchanged out of time,
    /// not as an encode failure (#183): oxipng returns no output for it, as for a failed run.
    /// With no budget and under one, where `compress` runs the deflate ladder.
    #[test]
    fn a_stopped_palette_compression_is_out_of_time() {
        let input = common::fixture("screenshot.png");
        let (decoded, _) = decode_png(&input).unwrap();
        for budget in [None, Some(HOUR)] {
            let quantized = Quantized {
                palette: (0..=255)
                    .map(|v| imagequant::RGBA::new(v, v, v, 255))
                    .collect(),
                indices: decoded
                    .rgba
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .map(|p| p[1])
                    .collect(),
            };
            let cancellation = crate::Cancellation::new();
            let deadline = Deadline::cancellable(budget, std::sync::Arc::clone(&cancellation));
            let encoded = std::thread::scope(|scope| {
                scope.spawn(|| {
                    while super::compressions_running() == 0 {
                        std::thread::yield_now();
                    }
                    cancellation.cancel();
                });
                encode(
                    &input,
                    decoded.width,
                    decoded.height,
                    quantized,
                    true,
                    &deadline,
                )
            });
            let search = crate::Search {
                encode_failed: encoded.is_err(),
                ..crate::Search::default()
            };
            let result = crate::smallest(
                input.clone(),
                None,
                crate::ImageFormat::Png,
                search,
                &deadline,
            );
            assert_eq!(
                result.report.unchanged_reason,
                Some(crate::UnchangedReason::OutOfTime),
                "budget {budget:?}"
            );
        }
    }

    /// The own quantizer replaces libimagequant; quantette still runs on opaque images.
    #[test]
    fn with_the_own_quantizer_on_libimagequant_does_not_run() {
        let opaque = common::fixture("screenshots/code@1x.png");
        let transparent = common::window_with_shadow("screenshots/code@1x.png");

        let (opaque, runs) = lossy_png_from(&opaque, Quantizer::Own, false, None, false);
        assert!(opaque.unwrap().score >= TARGET);
        assert_eq!(runs.libimagequant, 0);
        assert!(runs.own > 0 && runs.quantette > 0);

        let (transparent, runs) = lossy_png_from(&transparent, Quantizer::Own, false, None, false);
        assert!(transparent.unwrap().score >= TARGET);
        assert_eq!((runs.libimagequant, runs.quantette), (0, 0));
        assert!(runs.own > 0);
    }

    /// A cancel once the own quantizer has started (#184) stops the search out of time: it
    /// finds nothing, and libimagequant never runs. With no budget, only the cancel stops it;
    /// left alone, the search of `screenshot.png` runs dozens of trials.
    #[test]
    fn a_cancel_during_the_own_quantizer_stops_the_search_out_of_time() {
        let input = common::fixture("screenshot.png");
        let _lock: MutexGuard<'_, ()> = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set(false, None);
        let (decoded, facts) = decode_png(&input).unwrap();
        let cancellation = crate::Cancellation::new();
        let deadline = Deadline::cancellable(None, std::sync::Arc::clone(&cancellation));

        let found = std::thread::scope(|scope| {
            scope.spawn(|| {
                while hooks::runs(Quantizer::Own) == 0 {
                    std::thread::yield_now();
                }
                cancellation.cancel();
            });
            lossy(
                &input,
                decoded,
                &facts,
                TARGET,
                Quantizer::Own,
                false,
                &deadline,
            )
        });
        let runs = Runs::counted();
        hooks::set(false, None);

        assert!(matches!(found, Ok(None)));
        assert!(runs.own > 0);
        assert_eq!(runs.libimagequant, 0);
        assert!(deadline.cut_short());
    }
}
