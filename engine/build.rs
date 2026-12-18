//! Builds the JPEG encoders' C shims (csrc/): jpegli from the pinned libjxl submodule, with
//! CMake, and the mozjpeg shim against the libjpeg that mozjpeg-sys builds.
//!
//! The C++ sources are git submodules under third_party/, pinned by commit (ADR-0001; cargo-deny
//! does not see them):
//! - libjxl v0.11.2 (BSD-3-Clause), the last libjxl release that contains jpegli. Only the
//!   encoder sources in lib/jpegli are built.
//! - Highway (Apache-2.0 OR BSD-3-Clause) and libjpeg-turbo (headers only; IJG, BSD-3-Clause,
//!   Zlib), at the commits libjxl v0.11.2 pins.
//! - Ghostscript 10.08.1 (ghostpdl, AGPL-3.0-or-later), for PDF input (#134): only the
//!   PostScript and PDF interpreter (libgs) with the pdfwrite device, built with its own
//!   configure and make ([`ghostscript`]).
//!
//! It also builds libmp3lame, LAME's encoder library, for MP3 output (#139). LAME has no git
//! repository to pin as a submodule, so its sources are vendored in third_party/lame from the
//! LAME 4.1 release (LGPL-2.0-or-later): `lame-4.1.tar.gz` from
//! <https://downloads.sourceforge.net/project/lame/lame/4.1/lame-4.1.tar.gz>, SHA-256
//! 9e429838b6f7d222c1c8b13aba22adf51a3dbb5e85ef835a1a9dc3d17967bb11. Only libmp3lame's sources
//! (without mpglib_interface.c: the engine never decodes MP3, and of vector/ only the header
//! the scalar build includes), include/lame.h and the license
//! files are kept, unchanged. csrc/lame/config.h stands in for the one LAME's configure writes.

use std::path::{Path, PathBuf};
use std::process::Command;

fn main() {
    let third_party = Path::new("third_party");
    for (module, marker) in [
        ("libjxl", "lib/jpegli/encode.cc"),
        ("highway", "hwy/highway.h"),
        ("libjpeg-turbo", "jpeglib.h"),
        ("ghostpdl", "base/gs.mak"),
    ] {
        if !third_party.join(module).join(marker).exists() {
            panic!(
                "engine/third_party/{module} is missing. Run: git submodule update --init --depth 1"
            );
        }
    }
    // Only what the build reads: the shims, jpegli's sources and the headers they include,
    // Highway, and the three libjpeg-turbo headers.
    for path in [
        "csrc",
        "third_party/libjxl/lib/jpegli",
        "third_party/libjxl/lib/jxl/base",
        "third_party/libjxl/lib/include/jxl",
        "third_party/highway/hwy",
        "third_party/highway/CMakeLists.txt",
        "third_party/libjpeg-turbo/jconfig.h.in",
        "third_party/libjpeg-turbo/jpeglib.h",
        "third_party/libjpeg-turbo/jmorecfg.h",
        "third_party/ghostpdl",
    ] {
        println!("cargo:rerun-if-changed={path}");
    }

    // Always optimized: jpegli is far too slow unoptimized, even in test builds.
    let jpegli = cmake::Config::new("csrc")
        .profile("Release")
        .build_target("scrunch_jpegli")
        .build();
    println!(
        "cargo:rustc-link-search=native={}",
        jpegli.join("build/lib").display()
    );
    println!("cargo:rustc-link-lib=static=scrunch_jpegli");
    println!("cargo:rustc-link-lib=static=hwy");
    // jpegli and Highway are C++: link the platform's C++ runtime, libstdc++ on Linux and
    // libc++ everywhere else (#215).
    let cxx = match std::env::var("CARGO_CFG_TARGET_OS").as_deref() {
        Ok("linux") => "stdc++",
        _ => "c++",
    };
    println!("cargo:rustc-link-lib={cxx}");

    let libjpeg_include =
        std::env::var_os("DEP_JPEG_INCLUDE").expect("mozjpeg-sys reports its include directories");
    cc::Build::new()
        .file("csrc/mozjpeg_shim.c")
        .include("csrc")
        .includes(std::env::split_paths(&libjpeg_include))
        .opt_level(2)
        .compile("scrunch_mozjpeg_shim");

    ghostscript(&third_party.join("ghostpdl"));
    let lame = Path::new("third_party/lame");
    println!("cargo:rerun-if-changed=third_party/lame");
    let sources = std::fs::read_dir(lame.join("libmp3lame"))
        .expect("engine/third_party/lame/libmp3lame is there")
        .map(|entry| entry.expect("a readable directory entry").path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "c"));
    cc::Build::new()
        .files(sources)
        .include("csrc/lame")
        .include(lame.join("include"))
        .include(lame.join("libmp3lame"))
        .define("HAVE_CONFIG_H", None)
        .warnings(false)
        .opt_level(2)
        .compile("mp3lame");

    // In fuzz builds (cfg(fuzzing)) rav1e links libFuzzer, whose entry point only the fuzz
    // target defines. The fuzzer never loads the engine's dynamic library, so let that library
    // leave the symbol unresolved instead of failing to link.
    if std::env::var_os("CARGO_CFG_FUZZING").is_some() {
        println!("cargo:rustc-cdylib-link-arg=-Wl,-undefined,dynamic_lookup");
    }
}

/// The parts of the ghostpdl tree that libgs does not build from: the other interpreters (PCL,
/// XPS and the one that holds them all), OCR, platform ports and documentation.
const GHOSTPDL_UNUSED: &[&str] = &[
    ".git",
    "pcl",
    "xps",
    "gpdl",
    "tesseract",
    "leptonica",
    "windows",
    "doc",
    "examples",
    "demos",
    "toolbin",
    "ios",
    "man",
    "jpegxr",
    "contrib",
    "cups",
];

/// Builds libgs and the shim that runs it on file descriptors (csrc/ghostscript_shim.c), then
/// links them into one object that exports only `scrunch_gs_run`. Ghostscript brings its own
/// libjpeg, zlib, libpng and others, whose symbols would clash with mozjpeg's libjpeg in the
/// engine; hidden, they stay Ghostscript's own.
///
/// The submodule is copied into the build folder first (only files newer than the copy), as
/// its configure script is generated by autoconf and the build writes in its source tree. Its
/// configure runs once for each commit and flags; make rebuilds what changed. Only the pdfwrite
/// device is built, with the init files and fonts compiled in (COMPILE_INITS), so Ghostscript
/// needs no file of its own at run time. In fuzz builds Ghostscript is built with the fuzzer's
/// coverage and AddressSanitizer, so the fuzzer sees inside it.
fn ghostscript(source: &Path) {
    let out = PathBuf::from(std::env::var_os("OUT_DIR").unwrap()).join("ghostscript");
    let tree = out.join("src");
    let fuzzing = std::env::var_os("CARGO_CFG_FUZZING").is_some();
    // -fPIC: the engine is also a dynamic library.
    let cflags = if fuzzing {
        "-O1 -g -fPIC -fsanitize=fuzzer-no-link,address"
    } else {
        "-O2 -fPIC"
    };
    // A build configured with other flags or from another commit starts over: the copy is
    // deleted, so no file the pinned source has dropped stays, and configure runs again.
    let stamp = out.join("configured");
    let configured = format!("{cflags}\n{}", pinned_commit(source));
    if std::fs::read_to_string(&stamp).ok() != Some(configured.clone()) {
        let _ = std::fs::remove_dir_all(&tree);
    }
    copy_newer(source, &tree, GHOSTPDL_UNUSED);
    if !tree.join("Makefile").exists() {
        // The configure script wants these helpers at the top; the bundled libjpeg has
        // recent copies.
        for helper in ["config.guess", "config.sub", "install-sh"] {
            std::fs::copy(tree.join("jpeg").join(helper), tree.join(helper)).unwrap();
        }
        run(
            Command::new("autoconf").current_dir(&tree),
            "autoconf (install it to build Ghostscript)",
        );
        let mut configure = Command::new("./configure");
        if fuzzing {
            // The fuzzer's coverage flags are clang's.
            configure.env("CC", "clang");
        }
        run(
            configure.current_dir(&tree).env("CFLAGS", cflags).args([
                "--without-x",
                "--disable-cups",
                "--disable-dbus",
                "--disable-gtk",
                "--disable-fontconfig",
                "--without-libidn",
                "--without-libpaper",
                "--without-tesseract",
                "--without-ijs",
                "--without-libtiff",
                "--without-urf",
                "--without-pdftoraster",
                "--with-libiconv=no",
                "--disable-contrib",
                "--without-pcl",
                "--without-xps",
                "--without-gpdl",
                "--with-local-zlib",
                "--with-local-brotli",
                "--with-drivers=",
            ]),
            "Ghostscript's configure",
        );
        std::fs::write(&stamp, &configured).unwrap();
    }
    let jobs = std::env::var("NUM_JOBS").unwrap_or_else(|_| "4".into());
    run(
        Command::new("make")
            .current_dir(&tree)
            .args([&format!("-j{jobs}"), "libgs"])
            // pdfwrite only: no raster or printer device is built.
            .args([
                "DEVICE_DEVS=",
                "DEVICE_DEVS1=$(DD)pdfwrite.dev",
                "DEVICE_DEVS6=",
            ]),
        "Ghostscript's make",
    );
    let shim = out.join("shim");
    let mut shim_build = cc::Build::new();
    if fuzzing {
        shim_build.compiler("clang");
    }
    let objects = shim_build
        .file("csrc/ghostscript_shim.c")
        .include("csrc")
        .include(tree.join("base"))
        .include(tree.join("psi"))
        .include(tree.join("obj"))
        .flags(if fuzzing {
            cflags.split(' ').collect()
        } else {
            vec![]
        })
        // Ghostscript's headers warn under the default warnings; the shim is small.
        .warnings(false)
        .opt_level(2)
        .out_dir(&shim)
        .compile_intermediates();
    let library = tree.join("bin/gs.a");
    let combined = out.join("scrunch_gs.o");
    // Only the members the shim needs, as a final link takes them: the archive holds some
    // objects twice.
    let mut link = Command::new("ld");
    link.arg("-r").arg("-o").arg(&combined).args(&objects);
    if cfg!(target_vendor = "apple") {
        // -r turns every symbol the list does not name private, then local.
        link.arg(&library)
            .args(["-exported_symbol", "_scrunch_gs_run"]);
        run(&mut link, "ld -r for Ghostscript");
    } else {
        link.arg(&library);
        run(&mut link, "ld -r for Ghostscript");
        run(
            Command::new("objcopy")
                .arg("--keep-global-symbol=scrunch_gs_run")
                .arg(&combined),
            "objcopy for Ghostscript",
        );
    }
    let archive = out.join("libscrunch_gs.a");
    let _ = std::fs::remove_file(&archive);
    run(
        Command::new("ar").arg("crs").arg(&archive).arg(&combined),
        "ar for Ghostscript",
    );
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=scrunch_gs");
    if !cfg!(target_vendor = "apple") {
        println!("cargo:rustc-link-lib=m");
    }
}

/// The commit the ghostpdl submodule at `source` is checked out at. Without git (a source
/// archive, or a copy of the tree), its version file instead, which each release changes.
fn pinned_commit(source: &Path) -> String {
    let head = Command::new("git")
        .arg("-C")
        .arg(source)
        .args(["rev-parse", "--show-toplevel", "HEAD"])
        .output();
    // Only the submodule's own repository: not one around it.
    if let Ok(head) = head
        && head.status.success()
        && let Some((top, commit)) = String::from_utf8_lossy(&head.stdout)
            .trim()
            .split_once('\n')
        && Path::new(top).canonicalize().ok() == source.canonicalize().ok()
    {
        return commit.into();
    }
    std::fs::read_to_string(source.join("base/version.mak")).unwrap()
}

/// Copies every file under `from` to the same place under `to` when the copy is missing or
/// older, leaving out the top-level folders in `skip`.
fn copy_newer(from: &Path, to: &Path, skip: &[&str]) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let name = entry.file_name();
        if skip.iter().any(|s| name == *s) {
            continue;
        }
        let (source, target) = (entry.path(), to.join(&name));
        let kind = entry.file_type().unwrap();
        if kind.is_dir() {
            copy_newer(&source, &target, &[]);
        } else if kind.is_file() {
            let newer = match (source.metadata(), target.metadata()) {
                (Ok(s), Ok(t)) => s.modified().unwrap() > t.modified().unwrap(),
                _ => true,
            };
            if newer {
                std::fs::copy(&source, &target).unwrap();
            }
        }
    }
}

/// Runs a build step, failing the build with its name when it fails.
fn run(command: &mut Command, what: &str) {
    match command.status() {
        Ok(status) if status.success() => {}
        Ok(status) => panic!("{what} failed: {status}"),
        Err(error) => panic!("{what} could not start: {error}"),
    }
}
