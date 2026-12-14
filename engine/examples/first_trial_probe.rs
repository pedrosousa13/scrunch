//! Measurement only (#281): runs Smallest with a 1 s budget on one PNG, `runs` times in one
//! process. Build with `--features first-trial-probe`; the engine logs each first trial.

use scrunch_engine::{OptimizeOptions, Quality, optimize};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [input, runs] = &args[..] else {
        panic!("usage: first_trial_probe <in.png> <runs>");
    };
    let bytes = std::fs::read(input).expect("read input");
    for run in 0..runs.parse::<u32>().expect("runs") {
        let start = std::time::Instant::now();
        let result = optimize(
            bytes.clone(),
            OptimizeOptions {
                quality: Quality::Smallest,
                time_budget_ms: Some(1000),
                metadata: Default::default(),
                shrink_hdr: true,
                pure_rust_png: false,
                own_png_quantizer: false,
                pure_rust_webp: false,
                pure_rust_jpeg: false,
            },
        )
        .expect("optimize");
        eprintln!(
            "RUN {{\"run\":{run},\"total_ms\":{:.3},\"bytes\":{}}}",
            start.elapsed().as_secs_f64() * 1000.0,
            result.bytes.len()
        );
    }
}
