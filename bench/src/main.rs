//! Runs the engine fixtures through Scrunch and two competitors, competitor A and competitor B,
//! and writes a dated report: size, SSIMULACRA2 score and wall-clock time per app and setting.
//! Run it with `scripts/bench.sh`.
//!
//!     scrunch-bench run <report-dir> <date> [--allow-missing]
//!     scrunch-bench scrunch <lossless|balanced|smallest> <budget-ms|none> <input> <output>
//!
//! `run` works on copies of the fixtures in a temporary folder, one folder per app, setting and
//! run, so the originals are never touched. It never uses the clipboard. Every app runs as a
//! separate process and is timed the same way: wall clock from spawn to exit. The competitors
//! are only invoked as installed binaries (`COMPETITOR_A` and `COMPETITOR_B` name them; see
//! bench/README.md). The harness never starts competitor A or changes its settings: it must
//! already be running, with every watcher that acts on the user's files or clipboard turned off.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Instant;

use scrunch_engine::{OptimizeOptions, Quality, optimize};
use serde_json::{Value, json};

const FIXTURES: [&str; 3] = ["screenshot.png", "photo.png", "photo-12mp.jpg"];
const RUNS: usize = 5;
/// The time budget of a paste target's format conversion (#7): `DecoderHelper.optimizerBudget`
/// in app/Sources/ScrunchDecoderProtocol/DecoderXPC.swift. Not the app default: since #172 the
/// app's own shrinks have no budget (`DecoderHelper.noBudget`), as the no-budget runs do.
const PASTE_BUDGET_MS: u64 = 1000;
/// How the report names each competitor's CLI in a command and its key in the JSON, in place of
/// the competitor's real name.
const COMPETITOR_A_KEY: &str = "competitor-a";
const COMPETITOR_B_KEY: &str = "competitor-b";

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["scrunch", preset, budget, input, output] => scrunch_once(preset, budget, input, output),
        ["run", dir, date] => run(Path::new(dir), date, false),
        ["run", dir, date, "--allow-missing"] => run(Path::new(dir), date, true),
        _ => {
            eprintln!(
                "usage: scrunch-bench run <report-dir> <date> [--allow-missing]\n       \
                 scrunch-bench scrunch <lossless|balanced|smallest> <budget-ms|none> <in> <out>"
            );
            std::process::exit(2);
        }
    }
}

/// One Scrunch optimization, as the app's decoder helper runs it.
fn scrunch_once(preset: &str, budget: &str, input: &str, output: &str) {
    let quality = match preset {
        "lossless" => Quality::Lossless,
        "balanced" => Quality::Balanced,
        "smallest" => Quality::Smallest,
        other => panic!("unknown preset {other}"),
    };
    let time_budget_ms = (budget != "none").then(|| budget.parse().expect("budget in ms"));
    let bytes = std::fs::read(input).expect("read input");
    let result = optimize(
        bytes,
        OptimizeOptions {
            quality,
            time_budget_ms,
            metadata: Default::default(),
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        },
    )
    .expect("optimize");
    std::fs::write(output, result.bytes).expect("write output");
    if let Some(reason) = result.report.unchanged_reason {
        println!("unchanged: {reason:?}");
    }
}

#[derive(Clone, Copy)]
enum View {
    Default,
    Aggressive,
    Lossless,
}

impl View {
    fn key(self) -> &'static str {
        match self {
            View::Default => "default",
            View::Aggressive => "most-aggressive",
            View::Lossless => "lossless",
        }
    }
}

enum Tool {
    Scrunch {
        preset: &'static str,
        budget: Option<u64>,
    },
    CompetitorA {
        compression: Option<&'static str>,
    },
    CompetitorB {
        args: &'static [&'static str],
    },
    NotMeasured(&'static str),
}

struct Setting {
    view: View,
    app: &'static str,
    label: &'static str,
    tool: Tool,
}

fn settings() -> Vec<Setting> {
    use Tool::*;
    use View::*;
    let s = |view, app, label, tool| Setting {
        view,
        app,
        label,
        tool,
    };
    vec![
        s(
            Default,
            "Scrunch",
            "Balanced, 1 s paste-target budget",
            Scrunch {
                preset: "balanced",
                budget: Some(PASTE_BUDGET_MS),
            },
        ),
        s(
            Default,
            "Scrunch",
            "Balanced, no budget (app default)",
            Scrunch {
                preset: "balanced",
                budget: None,
            },
        ),
        s(
            Default,
            "Competitor A",
            "default (no flags)",
            CompetitorA { compression: None },
        ),
        s(
            Default,
            "Competitor B",
            "default (no flags: -q 80, balanced effort)",
            CompetitorB { args: &[] },
        ),
        s(
            Aggressive,
            "Scrunch",
            "Smallest, 1 s paste-target budget",
            Scrunch {
                preset: "smallest",
                budget: Some(PASTE_BUDGET_MS),
            },
        ),
        s(
            Aggressive,
            "Scrunch",
            "Smallest, no budget",
            Scrunch {
                preset: "smallest",
                budget: None,
            },
        ),
        s(
            Aggressive,
            "Competitor A",
            "--compression 100",
            CompetitorA {
                compression: Some("100"),
            },
        ),
        s(
            Aggressive,
            "Competitor B",
            "app Smallest preset (-q 65 -e max)",
            CompetitorB {
                args: &["-q", "65", "-e", "max"],
            },
        ),
        s(
            Aggressive,
            "Competitor B",
            "-q 1 -e max (CLI minimum)",
            CompetitorB {
                args: &["-q", "1", "-e", "max"],
            },
        ),
        s(
            Lossless,
            "Scrunch",
            "Lossless, 1 s paste-target budget",
            Scrunch {
                preset: "lossless",
                budget: Some(PASTE_BUDGET_MS),
            },
        ),
        s(
            Lossless,
            "Scrunch",
            "Lossless, no budget",
            Scrunch {
                preset: "lossless",
                budget: None,
            },
        ),
        s(
            Lossless,
            "Competitor A",
            "lossless",
            NotMeasured(
                "Competitor A's CLI takes --compression 5 to 100 or adaptive only; lossless is an app setting, and the harness does not change competitor A's settings",
            ),
        ),
        s(
            Lossless,
            "Competitor B",
            "-l",
            CompetitorB { args: &["-l"] },
        ),
    ]
}

/// The external tools, or why one cannot be measured.
struct Apps {
    competitor_a: Result<PathBuf, String>,
    competitor_b: Result<PathBuf, String>,
}

/// A temporary folder that is deleted when dropped, also when the harness panics.
struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn run(report_dir: &Path, date: &str, allow_missing: bool) {
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("../engine/tests/fixtures");
    let apps = Apps {
        competitor_a: find_competitor_a(),
        competitor_b: find_competitor_b(),
    };
    let missing: Vec<&String> = [&apps.competitor_a, &apps.competitor_b]
        .into_iter()
        .filter_map(|app| app.as_ref().err())
        .collect();
    for reason in &missing {
        eprintln!("\n!!! {reason}\n");
    }
    if !missing.is_empty() {
        if !allow_missing {
            eprintln!(
                "Stopped: the report would show these apps as \"not measured\". Fix the above \
                 and rerun, or pass --allow-missing to write the report without them."
            );
            std::process::exit(1);
        }
        eprintln!("--allow-missing: these apps are reported as \"not measured\".\n");
    }
    let work = TempDir(std::env::temp_dir().join(format!("scrunch-bench-{}", std::process::id())));
    let work = &work.0;

    let mut fixture_results = Vec::new();
    for name in FIXTURES {
        eprintln!("==> {name}");
        let original = std::fs::read(fixtures.join(name)).expect("read fixture");
        let reference = decode_rgb(&original).expect("fixture decodes");
        let mut rows = Vec::new();
        for (index, setting) in settings().iter().enumerate() {
            eprintln!("    {} {}", setting.app, setting.label);
            // No dot in folder names: competitor A drops ".png" from folder names in its output
            // path.
            let stem = name.split('.').next().unwrap();
            let dir = work.join(stem).join(index.to_string());
            rows.push(measure(setting, &apps, name, &original, &reference, &dir));
        }
        fixture_results.push(json!({
            "name": name,
            "format": format_of(&original),
            "width": reference.width,
            "height": reference.height,
            "input_size": original.len(),
            "icc_profile": has_icc(&original),
            "results": rows,
        }));
    }

    let report = json!({
        "date": date,
        "machine": machine(),
        "apps": app_versions(&apps),
        "runs": RUNS,
        "scrunch_paste_budget_ms": PASTE_BUDGET_MS,
        "metric": "SSIMULACRA2, rust-av ssimulacra2 crate 0.5.1, every output against the original fixture",
        "fixtures": fixture_results,
    });
    std::fs::create_dir_all(report_dir).expect("create report dir");
    let json_path = report_dir.join(format!("{date}.json"));
    let md_path = report_dir.join(format!("{date}.md"));
    let old_report: Option<Value> = std::fs::read_to_string(&json_path)
        .ok()
        .and_then(|old| serde_json::from_str(&old).ok());
    std::fs::write(
        &json_path,
        serde_json::to_string_pretty(&report).unwrap() + "\n",
    )
    .expect("write json");
    let old_markdown = std::fs::read_to_string(&md_path).ok();
    let headline = kept_headline(old_markdown.as_deref(), old_report.as_ref(), &report);
    std::fs::write(&md_path, markdown(&report, headline)).expect("write markdown");
    eprintln!("wrote {} and {}", md_path.display(), json_path.display());
}

/// Competitor A's settings that make it act on the user's own files or clipboard while it runs.
const COMPETITOR_A_WATCHERS: [&str; 5] = [
    "enableClipboardOptimiser",
    "enableAutomaticImageOptimisations",
    "enableAutomaticVideoOptimisations",
    "enableAutomaticAudioOptimisations",
    "enableAutomaticPDFOptimisations",
];

/// Competitor A's CLI (`COMPETITOR_A`), when the app is running with all its watchers off. The
/// harness never starts competitor A and never changes its settings; it only reads them.
fn find_competitor_a() -> Result<PathBuf, String> {
    let missing = |why: String| {
        format!(
            "Competitor A is missing: {why}. Install it and set COMPETITOR_A to the CLI in its \
             app bundle (see bench/README.md)."
        )
    };
    let path = match std::env::var_os("COMPETITOR_A") {
        None => return Err(missing("COMPETITOR_A is not set".into())),
        Some(path) if !Path::new(&path).exists() => {
            return Err(missing(format!(
                "COMPETITOR_A is set to {}, and nothing is there",
                Path::new(&path).display()
            )));
        }
        Some(path) => PathBuf::from(path),
    };
    let not_ready = |why: String| {
        format!(
            "Competitor A is not ready: {why}. Start it yourself and, in its settings, turn off \
             the clipboard optimiser and every automatic optimisation (watch paths for images, \
             videos, audio and PDFs), so it cannot act on your Desktop or clipboard while the \
             benchmark runs. Then rerun. The harness never starts competitor A or changes its \
             settings."
        )
    };
    // The CLI talks to the running app; this fails when the app is not running.
    let out = Command::new(&path)
        .args(["settings", "get", "imageCompression"])
        .output()
        .map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(not_ready(format!(
            "its CLI failed ({})",
            String::from_utf8_lossy(&out.stderr)
                .lines()
                .next()
                .unwrap_or("")
        )));
    }
    for key in COMPETITOR_A_WATCHERS {
        match competitor_a_setting(&path, key).as_deref() {
            Some("false") => {}
            Some(value) => return Err(not_ready(format!("{key} is {value}"))),
            None => return Err(not_ready(format!("could not read {key}"))),
        }
    }
    Ok(path)
}

/// One of competitor A's settings, read with its CLI's `settings get`.
fn competitor_a_setting(cli: &Path, key: &str) -> Option<String> {
    let out = Command::new(cli)
        .args(["settings", "get", key])
        .output()
        .ok()?;
    let prefix = format!("{key} = ");
    String::from_utf8_lossy(&out.stdout).lines().find_map(|l| {
        l.trim()
            .strip_prefix(prefix.as_str())
            .and_then(|v| v.split_whitespace().next())
            .map(str::to_string)
    })
}

/// Competitor B's CLI (`COMPETITOR_B`), when it runs.
fn find_competitor_b() -> Result<PathBuf, String> {
    let path = std::env::var_os("COMPETITOR_B").map(PathBuf::from);
    let works = |p: &Path| {
        Command::new(p)
            .arg("--version")
            .output()
            .is_ok_and(|out| out.status.success())
    };
    match path {
        Some(path) if works(&path) => Ok(path),
        _ => Err(
            "Competitor B is missing: COMPETITOR_B does not name a working CLI. Build it \
             and set COMPETITOR_B to its path (see bench/README.md)."
                .into(),
        ),
    }
}

/// Runs one app and setting `RUNS` times on fresh copies of the fixture, then scores the run
/// with the median output size.
fn measure(
    setting: &Setting,
    apps: &Apps,
    name: &str,
    original: &[u8],
    reference: &Rgb,
    dir: &Path,
) -> Value {
    let base = json!({
        "view": setting.view.key(),
        "app": setting.app,
        "setting": setting.label,
    });
    let not_measured = |reason: &str| {
        let mut row = base.clone();
        row["measured"] = json!(false);
        row["reason"] = json!(reason);
        row
    };
    let ext = Path::new(name).extension().unwrap().to_str().unwrap();
    let tool = match &setting.tool {
        Tool::NotMeasured(reason) => return not_measured(reason),
        Tool::CompetitorA { .. } if apps.competitor_a.is_err() => {
            return not_measured(apps.competitor_a.as_ref().unwrap_err());
        }
        Tool::CompetitorB { .. } if apps.competitor_b.is_err() => {
            return not_measured(apps.competitor_b.as_ref().unwrap_err());
        }
        tool => tool,
    };

    let mut runs = Vec::new();
    let mut command_line = String::new();
    for run in 0..RUNS {
        let run_dir = dir.join(run.to_string());
        std::fs::create_dir_all(&run_dir).expect("create run dir");
        let input = run_dir.join(format!("in.{ext}"));
        std::fs::write(&input, original).expect("copy fixture");
        let mut command = command(tool, apps, &input, &run_dir, ext);
        command_line = describe(&command, tool, &run_dir);
        let start = Instant::now();
        let out = command.output().expect("spawn");
        let ms = start.elapsed().as_secs_f64() * 1000.0;
        if !out.status.success() {
            return not_measured(&format!(
                "`{command_line}` failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        if std::fs::read(&input).expect("read input copy") != original {
            return not_measured(
                "the app changed its input file although an output path was given",
            );
        }
        // Competitor A says where it wrote the output, or nothing when it kept the original. For
        // the others, the output is whatever new file they wrote; none means they kept the
        // original.
        let output = match tool {
            Tool::CompetitorA { .. } => match competitor_a_output(&out.stdout) {
                Ok(path) => path,
                Err(reason) => return not_measured(&format!("`{command_line}`: {reason}")),
            },
            _ => new_files(&run_dir, &input).into_iter().next(),
        };
        let bytes = match &output {
            Some(path) => std::fs::read(path).expect("read output"),
            None => original.to_vec(),
        };
        runs.push((ms, bytes, output.is_none()));
    }

    let mut times: Vec<f64> = runs.iter().map(|r| r.0).collect();
    times.sort_by(f64::total_cmp);
    let mut sizes: Vec<usize> = runs.iter().map(|r| r.1.len()).collect();
    sizes.sort_unstable();
    let median_size = sizes[RUNS / 2];
    let (_, bytes, no_output) = runs.iter().find(|r| r.1.len() == median_size).unwrap();

    let mut notes = Vec::new();
    if *no_output {
        notes.push("no output written: the app kept the original".to_string());
    } else if bytes.as_slice() == original {
        notes.push("output is the original, byte for byte".to_string());
    }
    if sizes[0] != sizes[RUNS - 1] {
        notes.push(format!(
            "size varies between runs: {} to {} bytes",
            sizes[0],
            sizes[RUNS - 1]
        ));
    }
    let format = format_of(bytes);
    if format != format_of(original) {
        notes.push(format!("changed format to {format}"));
    }
    if has_icc(original) && !has_icc(bytes) {
        notes.push(
            "drops the ICC colour profile (the score compares pixel values and cannot see this)"
                .to_string(),
        );
    }
    let (score, width, height) = match decode_rgb(bytes) {
        None => {
            notes.push(format!(
                "not scored: the harness has no decoder for {format}"
            ));
            (None, None, None)
        }
        Some(out) if (out.width, out.height) != (reference.width, reference.height) => {
            notes.push(format!(
                "not comparable: resized to {} × {}",
                out.width, out.height
            ));
            (None, Some(out.width), Some(out.height))
        }
        Some(_) if bytes.as_slice() == original => {
            (Some(100.0), Some(reference.width), Some(reference.height))
        }
        Some(out) => (
            Some(ssimulacra2(reference, &out)),
            Some(out.width),
            Some(out.height),
        ),
    };

    let mut row = base;
    row["measured"] = json!(true);
    row["command"] = json!(command_line);
    row["times_ms"] = json!(runs.iter().map(|r| round1(r.0)).collect::<Vec<_>>());
    row["median_ms"] = json!(round1(times[RUNS / 2]));
    row["sizes"] = json!(runs.iter().map(|r| r.1.len()).collect::<Vec<_>>());
    row["output_size"] = json!(median_size);
    row["percent_of_input"] = json!(round1(median_size as f64 * 100.0 / original.len() as f64));
    row["output_format"] = json!(format);
    row["width"] = json!(width);
    row["height"] = json!(height);
    row["score"] = json!(score.map(|s| (s * 100.0).round() / 100.0));
    row["notes"] = json!(notes);
    row
}

fn command(tool: &Tool, apps: &Apps, input: &Path, run_dir: &Path, ext: &str) -> Command {
    match tool {
        Tool::Scrunch { preset, budget } => {
            let mut c = Command::new(std::env::current_exe().unwrap());
            c.arg("scrunch")
                .arg(preset)
                .arg(budget.map_or("none".into(), |b| b.to_string()))
                .arg(input)
                .arg(run_dir.join(format!("out.{ext}")));
            c
        }
        Tool::CompetitorA { compression } => {
            let mut c = Command::new(apps.competitor_a.as_ref().unwrap());
            // -n: no progress on stderr; -f: process even if the app marked the file optimised.
            c.args(["optimise", "image", "-n", "-f", "--json"]);
            if let Some(compression) = compression {
                c.args(["--compression", compression]);
            }
            c.arg("--output").arg(run_dir.join(format!("out.{ext}")));
            c.arg(input);
            c
        }
        Tool::CompetitorB { args } => {
            let mut c = Command::new(apps.competitor_b.as_ref().unwrap());
            c.args(*args).arg("-o").arg(run_dir.join("out")).arg(input);
            c
        }
        Tool::NotMeasured(_) => unreachable!(),
    }
}

/// The command as a reader would type it, with the run folder shortened to `$RUN`. A competitor's
/// CLI is shown by its key (`COMPETITOR_A_KEY`, `COMPETITOR_B_KEY`), not by its file name.
fn describe(command: &Command, tool: &Tool, run_dir: &Path) -> String {
    let dir = run_dir.to_string_lossy();
    let program = match tool {
        Tool::CompetitorA { .. } => COMPETITOR_A_KEY.to_string(),
        Tool::CompetitorB { .. } => COMPETITOR_B_KEY.to_string(),
        _ => Path::new(command.get_program())
            .file_name()
            .unwrap()
            .to_string_lossy()
            .into_owned(),
    };
    std::iter::once(program)
        .chain(
            command
                .get_args()
                .map(|a| a.to_string_lossy().replace(dir.as_ref(), "$RUN")),
        )
        .collect::<Vec<_>>()
        .join(" ")
}

/// The output path from competitor A's `optimise --json`, or None when it kept the original.
fn competitor_a_output(stdout: &[u8]) -> Result<Option<PathBuf>, String> {
    let text = String::from_utf8_lossy(stdout);
    let json: Value = text
        .find('{')
        .and_then(|start| serde_json::from_str(&text[start..]).ok())
        .ok_or_else(|| format!("unexpected output: {}", text.trim()))?;
    if let Some(failed) = json["failed"].as_array().filter(|f| !f.is_empty()) {
        return Err(format!(
            "Competitor A reported a failure: {}",
            Value::from(failed.clone())
        ));
    }
    let path = json["done"][0]["path"].as_str().map(PathBuf::from);
    match path {
        Some(path) if !path.exists() => Err(format!(
            "Competitor A reported {} but no file is there",
            path.display()
        )),
        path => Ok(path),
    }
}

/// Files under `dir` (one level of subfolders) other than `input`.
fn new_files(dir: &Path, input: &Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    for entry in std::fs::read_dir(dir).unwrap().flatten() {
        let path = entry.path();
        if path.is_dir() {
            found.extend(new_files(&path, input));
        } else if path != input {
            found.push(path);
        }
    }
    found.sort();
    found
}

fn round1(x: f64) -> f64 {
    (x * 10.0).round() / 10.0
}

fn format_of(bytes: &[u8]) -> &'static str {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        "PNG"
    } else if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        "JPEG"
    } else if bytes.len() > 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        "WebP"
    } else if bytes.len() > 12 && &bytes[4..8] == b"ftyp" {
        match &bytes[8..12] {
            b"avif" | b"avis" => "AVIF",
            b"heic" | b"heix" | b"mif1" => "HEIC",
            _ => "ISO-BMFF",
        }
    } else if bytes.starts_with(&[0xFF, 0x0A]) || bytes.starts_with(b"\0\0\0\x0cJXL ") {
        "JPEG XL"
    } else {
        "unknown"
    }
}

/// Whether the file carries an ICC profile: an iCCP chunk in a PNG, an APP2 ICC_PROFILE
/// segment in a JPEG.
fn has_icc(bytes: &[u8]) -> bool {
    match format_of(bytes) {
        "PNG" => {
            let mut at = 8;
            while at + 8 <= bytes.len() {
                let len = u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap()) as usize;
                let kind = &bytes[at + 4..at + 8];
                if kind == b"iCCP" {
                    return true;
                }
                if kind == b"IDAT" || kind == b"IEND" {
                    return false;
                }
                at += 12 + len;
            }
            false
        }
        "JPEG" => bytes.windows(12).any(|w| w == b"ICC_PROFILE\0"),
        _ => false,
    }
}

/// RGB8 pixels from the pure-Rust decoders. Alpha is dropped: every fixture is opaque.
struct Rgb {
    width: usize,
    height: usize,
    pixels: Vec<u8>,
}

/// Decodes a PNG or JPEG; None for any other format.
fn decode_rgb(bytes: &[u8]) -> Option<Rgb> {
    match format_of(bytes) {
        "PNG" => {
            let mut decoder = png::Decoder::new(std::io::Cursor::new(bytes));
            decoder.set_transformations(png::Transformations::normalize_to_color8());
            let mut reader = decoder.read_info().expect("PNG header decodes");
            let mut buf = vec![0; reader.output_buffer_size().unwrap()];
            let info = reader.next_frame(&mut buf).expect("PNG pixels decode");
            buf.truncate(info.buffer_size());
            let channels = info.color_type.samples();
            let pixels = buf
                .chunks(channels)
                .flat_map(|p| match channels {
                    1 | 2 => [p[0], p[0], p[0]],
                    _ => [p[0], p[1], p[2]],
                })
                .collect();
            Some(Rgb {
                width: info.width as usize,
                height: info.height as usize,
                pixels,
            })
        }
        "JPEG" => {
            use zune_jpeg::zune_core::{
                bytestream::ZCursor, colorspace::ColorSpace, options::DecoderOptions,
            };
            let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::RGB);
            let mut decoder =
                zune_jpeg::JpegDecoder::new_with_options(ZCursor::new(bytes), options);
            let pixels = decoder.decode().expect("JPEG decodes");
            let (width, height) = decoder.dimensions().unwrap();
            Some(Rgb {
                width,
                height,
                pixels,
            })
        }
        _ => None,
    }
}

/// SSIMULACRA2 from the rust-av implementation. Pixel values are read as sRGB for every app,
/// so all outputs are judged the same way.
fn ssimulacra2(a: &Rgb, b: &Rgb) -> f64 {
    use ssimulacra2::{ColorPrimaries, Rgb as Frame, TransferCharacteristic};
    let frame = |img: &Rgb| {
        let data = img
            .pixels
            .chunks(3)
            .map(|p| [p[0], p[1], p[2]].map(|c| f32::from(c) / 255.0))
            .collect();
        Frame::new(
            data,
            img.width,
            img.height,
            TransferCharacteristic::SRGB,
            ColorPrimaries::BT709,
        )
        .unwrap()
    };
    ssimulacra2::compute_frame_ssimulacra2(frame(a), frame(b)).unwrap()
}

fn shell(program: &str, args: &[&str]) -> String {
    Command::new(program)
        .args(args)
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_default()
}

fn machine() -> Value {
    if cfg!(target_os = "linux") {
        let read = |path| std::fs::read_to_string(path).unwrap_or_default();
        return linux_machine(
            &read("/proc/cpuinfo"),
            &read("/proc/meminfo"),
            &read("/etc/os-release"),
            &shell("uname", &["-r"]),
        );
    }
    let ram: u64 = shell("sysctl", &["-n", "hw.memsize"]).parse().unwrap_or(0);
    json!({
        "chip": shell("sysctl", &["-n", "machdep.cpu.brand_string"]),
        "ram_gb": ram / (1 << 30),
        "macos": shell("sw_vers", &["-productVersion"]),
        "macos_build": shell("sw_vers", &["-buildVersion"]),
    })
}

/// The machine on Linux, from the text of /proc/cpuinfo, /proc/meminfo and /etc/os-release, and
/// the kernel release (`uname -r`). Cores are the distinct (physical id, core id) pairs; threads
/// are the processor entries. A missing field is empty, or 0.
fn linux_machine(cpuinfo: &str, meminfo: &str, os_release: &str, kernel: &str) -> Value {
    let field = |line: &str, key: &str| {
        let (k, v) = line.split_once(':')?;
        (k.trim() == key).then(|| v.trim().to_string())
    };
    let mut cpu = String::new();
    let mut threads = 0;
    let mut cores = std::collections::BTreeSet::new();
    for entry in cpuinfo.split("\n\n") {
        let value = |key| entry.lines().find_map(|line| field(line, key));
        if value("processor").is_none() {
            continue;
        }
        threads += 1;
        if cpu.is_empty() {
            cpu = value("model name").unwrap_or_default();
        }
        if let Some(core) = value("core id") {
            cores.insert((value("physical id"), core));
        }
    }
    let ram_kb: u64 = meminfo
        .lines()
        .find_map(|line| field(line, "MemTotal"))
        .and_then(|v| v.trim_end_matches("kB").trim().parse().ok())
        .unwrap_or(0);
    let os = os_release
        .lines()
        .find_map(|line| line.strip_prefix("PRETTY_NAME="))
        .map(|v| v.trim_matches('"').to_string())
        .unwrap_or_default();
    json!({
        "cpu": cpu,
        "cores": cores.len(),
        "threads": threads,
        "ram_gb": ram_kb * 1024 / (1 << 30),
        "os": os,
        "kernel": kernel,
    })
}

fn app_versions(apps: &Apps) -> Value {
    let root = concat!(env!("CARGO_MANIFEST_DIR"), "/..");
    let commit = shell("git", &["-C", root, "rev-parse", "--short", "HEAD"]);
    let dirty = !shell(
        "git",
        &["-C", root, "status", "--porcelain", "--", "engine"],
    )
    .is_empty();
    let competitor_a = match &apps.competitor_a {
        Ok(cli) => {
            let plist = cli.parent().unwrap().parent().unwrap().join("Info.plist");
            let plist = plist.to_string_lossy();
            let version = |key| shell("plutil", &["-extract", key, "raw", &plist]);
            json!({
                "version": version("CFBundleShortVersionString"),
                "build": version("CFBundleVersion"),
                "image_compression_setting": competitor_a_setting(cli, "imageCompression"),
            })
        }
        Err(reason) => json!({ "not_measured": reason }),
    };
    let competitor_b = match &apps.competitor_b {
        Ok(cli) => json!({
            "version": without_program_name(&shell(&cli.to_string_lossy(), &["--version"]), cli),
            "source_commit": std::env::var("COMPETITOR_B_COMMIT").ok(),
        }),
        Err(reason) => json!({ "not_measured": reason }),
    };
    json!({
        "scrunch": { "commit": commit, "engine_uncommitted_changes": dirty },
        COMPETITOR_A_KEY: competitor_a,
        COMPETITOR_B_KEY: competitor_b,
    })
}

/// A `--version` line without the program's name in front, which would name the competitor.
fn without_program_name(version: &str, cli: &Path) -> String {
    let name = cli
        .file_name()
        .map(|n| n.to_string_lossy())
        .unwrap_or_default();
    match version.split_once(char::is_whitespace) {
        Some((first, rest)) if first.eq_ignore_ascii_case(&name) => rest.trim().to_string(),
        _ => version.to_string(),
    }
}

/// Marks a headline kept from an earlier run whose results differ from this run's.
const STALE_HEADLINE: &str = "**Written for an earlier run: the sizes or scores below have changed since. Check every number before relying on it.**";

/// What a headline describes: per fixture and setting, whether it was measured, and the size
/// and score. Times are left out: they vary a little on every run.
fn outcomes(report: &Value) -> Vec<Value> {
    report["fixtures"]
        .as_array()
        .into_iter()
        .flatten()
        .flat_map(|f| {
            f["results"].as_array().into_iter().flatten().map(move |r| {
                json!([
                    f["name"],
                    r["app"],
                    r["setting"],
                    r["measured"],
                    r["output_size"],
                    r["score"]
                ])
            })
        })
        .collect()
}

/// The headline of an earlier report for the same day, marked as stale when the sizes or
/// scores changed.
fn kept_headline(
    old_markdown: Option<&str>,
    old_report: Option<&Value>,
    report: &Value,
) -> Option<String> {
    let text = existing_headline(old_markdown?)?;
    let text = text
        .trim_start_matches(STALE_HEADLINE)
        .trim_start()
        .to_string();
    if old_report.map(outcomes) == Some(outcomes(report)) {
        Some(text)
    } else {
        Some(format!("{STALE_HEADLINE}\n\n{text}"))
    }
}

/// The hand-written headline of an earlier run of the same day, kept across reruns.
fn existing_headline(markdown: &str) -> Option<String> {
    let start = markdown.find("## Headline\n")? + "## Headline\n".len();
    let rest = &markdown[start..];
    let end = rest.find("\n## ").map_or(rest.len(), |e| e + 1);
    Some(rest[..end].trim().to_string())
}

const METHOD: &str = "\
- Two views per fixture: (1) each app at its default settings: size, SSIMULACRA2 score, time; (2) each app at its most aggressive setting: size and score.
- Scrunch is never tuned per fixture. Same Mac, release builds, median of 5 runs. The report states the Mac, OS, app versions and date.
- Scores are computed by one SSIMULACRA2 implementation for all three apps, against the original.
- Anything that cannot be measured (a Pro-only mode, a missing CLI) is reported as \"not measured\" with the reason, never estimated.";

/// The Setup line that names the machine: a Mac's fields if it has a `chip`, or else a Linux
/// machine's ([`linux_machine`]). A missing text field is empty.
fn machine_line(m: &Value) -> String {
    let text = |key: &str| m[key].as_str().unwrap_or_default();
    if m.get("chip").is_none() {
        return format!(
            "- Machine: {} ({} cores, {} threads), {} GB RAM, {}, Linux {}\n",
            text("cpu"),
            m["cores"],
            m["threads"],
            m["ram_gb"],
            text("os"),
            text("kernel")
        );
    }
    format!(
        "- Mac: {}, {} GB RAM, macOS {} ({})\n",
        text("chip"),
        m["ram_gb"],
        text("macos"),
        text("macos_build")
    )
}

fn markdown(report: &Value, headline: Option<String>) -> String {
    let apps = &report["apps"];
    let version = |app: &Value| {
        app["version"]
            .as_str()
            .map(str::to_string)
            .unwrap_or_else(|| {
                format!(
                    "not measured: {}",
                    app["not_measured"].as_str().unwrap_or("")
                )
            })
    };
    let mut out = format!(
        "# Benchmark: Scrunch and competitors ({})\n\n",
        report["date"].as_str().unwrap()
    );
    out += "Generated by `scripts/bench.sh`; raw results in the JSON file next to this one.\n\n";
    out += "## Headline\n\n";
    out +=
        &headline.unwrap_or_else(|| "Write the headline by hand after reading the tables.".into());
    out += "\n\n## Setup\n\n";
    out += &machine_line(&report["machine"]);
    out += &format!(
        "- Scrunch: engine at commit `{}`{}, release build, called through `optimize` exactly as the app's decoder helper calls it, with no time budget, as the app shrinks (#172), and with the {} ms budget of a paste target's format conversion (#7)\n",
        apps["scrunch"]["commit"].as_str().unwrap(),
        if apps["scrunch"]["engine_uncommitted_changes"] == json!(true) {
            " with uncommitted engine changes"
        } else {
            ""
        },
        report["scrunch_paste_budget_ms"]
    );
    let competitor_a = &apps[COMPETITOR_A_KEY];
    out += &format!("- Competitor A: {}", version(competitor_a));
    if let Some(build) = competitor_a["build"].as_str() {
        out += &format!(
            " (build {build}), its CLI from the app bundle, driving the running app; app setting `imageCompression = {}` (the install default)",
            competitor_a["image_compression_setting"]
                .as_str()
                .unwrap_or("?")
        );
    }
    out += "\n";
    let competitor_b = &apps[COMPETITOR_B_KEY];
    out += &format!("- Competitor B: {}", version(competitor_b));
    if let Some(commit) = competitor_b["source_commit"].as_str() {
        out += &format!(
            ", CLI built from source at commit `{commit}` (`cargo build --release` in `core/`)"
        );
    }
    out += "\n";
    out += &format!("- Metric: {}\n", report["metric"].as_str().unwrap());
    out += "- Time: wall clock of the app's command, spawn to exit, median of 5 runs. Each run works on a fresh copy of the fixture in a temporary folder. Scrunch runs as a small CLI around the engine (`bench/`), so its time includes process start and file I/O, like the others.\n";
    out += "- Size: bytes of the median-size output of the 5 runs; KB = 1000 bytes. That run is the one scored.\n\n";
    out += "## Method\n\n";
    out += METHOD;
    out += "\n\nThis report adds a third view, lossless, because it is the only view in which all settings promise the same thing (identical pixels).\n\n";
    out += "## Fixtures\n\n";
    out += "From `engine/tests/fixtures` (sources and licenses in its README). `screenshot.png` is synthetic: drawn by `make-screenshot.swift`, with a large smooth wallpaper gradient and flat UI shapes. It is not a real screenshot, and gradient-heavy images favour some encoders over others, so treat its numbers with care.\n\n";

    for fixture in report["fixtures"].as_array().unwrap() {
        out += &format!(
            "## {}\n\n{} × {} {}, {}{}.\n\n",
            fixture["name"].as_str().unwrap(),
            fixture["width"],
            fixture["height"],
            fixture["format"].as_str().unwrap(),
            kb(fixture["input_size"].as_u64().unwrap()),
            if fixture["icc_profile"] == json!(true) {
                ", with an ICC profile"
            } else {
                ""
            },
        );
        out += "| View | App | Setting | Output | % of input | SSIMULACRA2 | Time | Notes |\n";
        out += "|---|---|---|---:|---:|---:|---:|---|\n";
        for row in fixture["results"].as_array().unwrap() {
            let view = row["view"].as_str().unwrap();
            let lead = format!(
                "| {view} | {} | {} |",
                row["app"].as_str().unwrap(),
                row["setting"].as_str().unwrap()
            );
            if row["measured"] == json!(false) {
                out += &format!(
                    "{lead} not measured | | | | {} |\n",
                    row["reason"].as_str().unwrap()
                );
                continue;
            }
            let notes: Vec<&str> = row["notes"]
                .as_array()
                .unwrap()
                .iter()
                .filter_map(Value::as_str)
                .collect();
            out += &format!(
                "{lead} {} | {}% | {} | {} | {} |\n",
                kb(row["output_size"].as_u64().unwrap()),
                row["percent_of_input"],
                row["score"]
                    .as_f64()
                    .map_or("not scored".into(), |s| format!("{s:.1}")),
                seconds(row["median_ms"].as_f64().unwrap()),
                notes.join("; "),
            );
        }
        out += "\n";
    }
    out += "## Rerun\n\n";
    out += "Install competitor A and build competitor B's CLI outside this repository, and set `COMPETITOR_A` and `COMPETITOR_B` to their CLIs, in the environment or in `bench/competitors.env`. Start competitor A with its clipboard optimiser and automatic optimisations turned off, then run `scripts/bench.sh`. The harness never starts competitor A or changes its settings. See `bench/README.md`.\n";
    out
}

fn kb(bytes: u64) -> String {
    format!("{:.1} KB", bytes as f64 / 1000.0)
}

fn seconds(ms: f64) -> String {
    if ms < 1000.0 {
        format!("{ms:.0} ms")
    } else {
        format!("{:.2} s", ms / 1000.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report(size: u64) -> Value {
        json!({ "fixtures": [{ "name": "a.png", "results": [
            { "app": "Scrunch", "setting": "Balanced", "measured": true, "output_size": size, "score": 90.0 }
        ]}]})
    }

    const MARKDOWN: &str = "# Title\n\n## Headline\n\nScrunch wins.\n\n## Setup\n\n- Mac\n";

    #[test]
    fn headline_is_kept_as_is_when_the_results_are_the_same() {
        let kept = kept_headline(Some(MARKDOWN), Some(&report(100)), &report(100));
        assert_eq!(kept.as_deref(), Some("Scrunch wins."));
    }

    #[test]
    fn headline_is_marked_stale_when_the_results_changed() {
        let kept = kept_headline(Some(MARKDOWN), Some(&report(100)), &report(120)).unwrap();
        assert_eq!(kept, format!("{STALE_HEADLINE}\n\nScrunch wins."));
        // A second changed run marks it once, not twice.
        let again = MARKDOWN.replace("Scrunch wins.", &kept);
        let kept = kept_headline(Some(&again), Some(&report(120)), &report(130)).unwrap();
        assert_eq!(kept, format!("{STALE_HEADLINE}\n\nScrunch wins."));
    }

    #[test]
    fn headline_is_marked_stale_without_the_earlier_results() {
        let kept = kept_headline(Some(MARKDOWN), None, &report(100)).unwrap();
        assert!(kept.starts_with(STALE_HEADLINE));
    }

    #[test]
    fn no_earlier_report_means_no_kept_headline() {
        assert_eq!(kept_headline(None, None, &report(100)), None);
    }

    /// Three of a 6-core, 12-thread Ryzen's /proc/cpuinfo entries, trimmed: processors 1 and 7
    /// share core 1.
    const CPUINFO: &str = "\
processor\t: 0
vendor_id\t: AuthenticAMD
model name\t: AMD Ryzen 5 7600 6-Core Processor
physical id\t: 0
siblings\t: 12
core id\t\t: 0
cpu cores\t: 6

processor\t: 1
vendor_id\t: AuthenticAMD
model name\t: AMD Ryzen 5 7600 6-Core Processor
physical id\t: 0
siblings\t: 12
core id\t\t: 1
cpu cores\t: 6

processor\t: 7
model name\t: AMD Ryzen 5 7600 6-Core Processor
physical id\t: 0
core id\t\t: 1
";
    const MEMINFO: &str = "MemTotal:       31386864 kB\nMemFree:         3891776 kB\n";
    const OS_RELEASE: &str =
        "PRETTY_NAME=\"Ubuntu 26.04.1 LTS\"\nNAME=\"Ubuntu\"\nVERSION_ID=\"26.04\"\n";

    #[test]
    fn linux_machine_reads_cpu_memory_and_os_from_the_system_files() {
        let machine = linux_machine(CPUINFO, MEMINFO, OS_RELEASE, "7.0.0-48-generic");
        assert_eq!(
            machine,
            json!({
                "cpu": "AMD Ryzen 5 7600 6-Core Processor",
                "cores": 2,
                "threads": 3,
                "ram_gb": 29,
                "os": "Ubuntu 26.04.1 LTS",
                "kernel": "7.0.0-48-generic",
            })
        );
    }

    #[test]
    fn setup_names_a_mac_as_before() {
        let mac = json!({
            "chip": "Apple M4 Pro", "ram_gb": 48, "macos": "26.1", "macos_build": "25B78",
        });
        assert_eq!(
            machine_line(&mac),
            "- Mac: Apple M4 Pro, 48 GB RAM, macOS 26.1 (25B78)\n"
        );
    }

    #[test]
    fn setup_names_a_mac_by_its_chip_even_without_the_macos_version() {
        let mac = json!({ "chip": "Apple M4 Pro", "ram_gb": 48 });
        assert_eq!(
            machine_line(&mac),
            "- Mac: Apple M4 Pro, 48 GB RAM, macOS  ()\n"
        );
    }

    #[test]
    fn setup_names_a_linux_machine() {
        let linux = linux_machine(CPUINFO, MEMINFO, OS_RELEASE, "7.0.0-48-generic");
        assert_eq!(
            machine_line(&linux),
            "- Machine: AMD Ryzen 5 7600 6-Core Processor (2 cores, 3 threads), 29 GB RAM, \
             Ubuntu 26.04.1 LTS, Linux 7.0.0-48-generic\n"
        );
    }

    #[test]
    fn version_drops_the_program_name_in_any_case() {
        let cli = Path::new("/opt/tool/Tool");
        assert_eq!(
            without_program_name("tool 1.0.0 (a · b)", cli),
            "1.0.0 (a · b)"
        );
        assert_eq!(without_program_name("1.0.0", cli), "1.0.0");
        assert_eq!(without_program_name("other 1.0.0", cli), "other 1.0.0");
    }
}
