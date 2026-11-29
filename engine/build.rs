//! Builds the JPEG encoders' C shims (csrc/): jpegli from the pinned libjxl submodule, with
//! CMake, and the mozjpeg shim against the libjpeg that mozjpeg-sys builds.
//!
//! The C++ sources are git submodules under third_party/, pinned by commit (ADR-0001; cargo-deny
//! does not see them):
//! - libjxl v0.11.2 (BSD-3-Clause), the last libjxl release that contains jpegli. Only the
//!   encoder sources in lib/jpegli are built.
//! - Highway (Apache-2.0 OR BSD-3-Clause) and libjpeg-turbo (headers only; IJG, BSD-3-Clause,
//!   Zlib), at the commits libjxl v0.11.2 pins.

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
    println!("cargo:rustc-link-lib=c++");

    let libjpeg_include =
        std::env::var_os("DEP_JPEG_INCLUDE").expect("mozjpeg-sys reports its include directories");
    cc::Build::new()
        .file("csrc/mozjpeg_shim.c")
        .include("csrc")
        .includes(std::env::split_paths(&libjpeg_include))
        .opt_level(2)
        .compile("scrunch_mozjpeg_shim");

    // In fuzz builds (cfg(fuzzing)) rav1e links libFuzzer, whose entry point only the fuzz
    // target defines. The fuzzer never loads the engine's dynamic library, so let that library
    // leave the symbol unresolved instead of failing to link.
    if std::env::var_os("CARGO_CFG_FUZZING").is_some() {
        println!("cargo:rustc-cdylib-link-arg=-Wl,-undefined,dynamic_lookup");
    }
}
