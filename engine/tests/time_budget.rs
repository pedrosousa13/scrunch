//! The time budget is honored on the fixture set: every call returns within the budget plus
//! one step the search cannot interrupt (one encode), with valid output.
mod common;

use std::time::{Duration, Instant};

use common::{decode_rgb, fixture};
use scrunch_engine::{OptimizeOptions, Quality, UnchangedReason, optimize};

const BUDGET: Duration = Duration::from_millis(1000);
/// The longest step the search does not interrupt: one jpegli encode of the 12 MP fixture
/// (about 300 ms), or one oxipng compression the estimate got wrong, plus scheduling noise.
const OVERRUN: Duration = Duration::from_millis(500);

#[test]
fn every_preset_returns_within_the_budget_on_the_fixture_set() {
    for name in ["screenshot.png", "photo.png", "photo-12mp.jpg"] {
        let input = fixture(name);
        for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
            let start = Instant::now();
            let result = optimize(
                input.clone(),
                OptimizeOptions {
                    quality,
                    time_budget_ms: Some(BUDGET.as_millis() as u64),
                },
            )
            .unwrap();
            let elapsed = start.elapsed();

            assert!(
                elapsed <= BUDGET + OVERRUN,
                "{name} {quality:?}: took {elapsed:?}"
            );
            assert!(result.bytes.len() <= input.len(), "{name} {quality:?}");
            decode_rgb(&result.bytes);
        }
    }
}

#[test]
fn with_no_time_left_the_input_comes_back_out_of_time() {
    let input = fixture("screenshot.png");

    let result = optimize(
        input.clone(),
        OptimizeOptions {
            quality: Quality::Balanced,
            time_budget_ms: Some(0),
        },
    )
    .unwrap();

    assert_eq!(result.bytes, input);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::OutOfTime)
    );
}
