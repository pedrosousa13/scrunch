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
