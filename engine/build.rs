//! Builds the JPEG encoders' C shims (csrc/): jpegli from the pinned libjxl submodule, with
//! CMake, and the mozjpeg shim against the libjpeg that mozjpeg-sys builds.
//!
//! The C++ sources are git submodules under third_party/, pinned by commit (ADR-0001; cargo-deny
//! does not see them):
//! - libjxl v0.11.2 (BSD-3-Clause), the last libjxl release that contains jpegli. Only the
//!   encoder sources in lib/jpegli are built.
//! - Highway (Apache-2.0 OR BSD-3-Clause) and libjpeg-turbo (headers only; IJG, BSD-3-Clause,
//!   Zlib), at the commits libjxl v0.11.2 pins.
//!
//! It also builds libmp3lame, LAME's encoder library, for MP3 output (#139). LAME has no git
//! repository to pin as a submodule, so its sources are vendored in third_party/lame from the
//! LAME 4.1 release (LGPL-2.0-or-later): `lame-4.1.tar.gz` from
//! <https://downloads.sourceforge.net/project/lame/lame/4.1/lame-4.1.tar.gz>, SHA-256
//! 9e429838b6f7d222c1c8b13aba22adf51a3dbb5e85ef835a1a9dc3d17967bb11. Only libmp3lame's sources
//! (without mpglib_interface.c: the engine never decodes MP3, and of vector/ only the header
//! the scalar build includes), include/lame.h and the license
//! files are kept, unchanged. csrc/lame/config.h stands in for the one LAME's configure writes.

use std::path::Path;

fn main() {
    let third_party = Path::new("third_party");
    for (module, marker) in [
        ("libjxl", "lib/jpegli/encode.cc"),
        ("highway", "hwy/highway.h"),
        ("libjpeg-turbo", "jpeglib.h"),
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
