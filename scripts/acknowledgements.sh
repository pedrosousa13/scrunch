#!/usr/bin/env bash
# Writes ACKNOWLEDGEMENTS.md: every third-party component in the app, its license, and the full
# license texts that binary distributions must carry.
#   - Rust crates: cargo-about (MIT OR Apache-2.0, a dev tool only) with the config and templates
#     in scripts/acknowledgements/. It runs offline and reads only the crate sources in Cargo.lock.
#   - C and C++ libraries: their license files, copied from the pinned submodules and crates.
#     Ghostscript (#134) is AGPL-3.0-or-later with the libraries it bundles; cargo deny does not
#     see it, so this script checks its license (check_ghostscript_license) and fails when the
#     pinned source says otherwise.
#   - Sparkle (#4): its license file, from the Swift package at the revision pinned in
#     app/project.yml, which xcodebuild resolves into SourcePackages under the build root. The
#     script checks the checkout is that commit and the commit of the tag named in the
#     `# version:` line above it (#27), and prints that version.
# Run it again after any dependency or submodule change.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/build-dir.sh
build_root_mark

if ! command -v cargo-about >/dev/null; then
  echo "cargo-about is missing. Install it with: cargo install cargo-about --version 0.9.3 --locked --features cli" >&2
  exit 1
fi

out=ACKNOWLEDGEMENTS.md
dir=scripts/acknowledgements
third_party=engine/third_party

# The source folder of a crate in Cargo.lock.
crate_dir() {
  cargo metadata --format-version 1 --locked --offline \
    | jq -r --arg name "$1" '.packages[] | select(.name == $name) | .manifest_path' \
    | xargs dirname
}
crate_version() {
  cargo metadata --format-version 1 --locked --offline \
    | jq -r --arg name "$1" '.packages[] | select(.name == $name) | .version'
}
# Seven characters on every machine: --short alone grows with the repository and git config.
commit() { git -C "$third_party/$1" rev-parse --short=7 HEAD; }

about() {
  cargo about generate --frozen -c "$dir/about.toml" -m engine/Cargo.toml "$dir/$1"
}

# A license file as a section: heading, where it comes from, full text.
license_file() {
  local title="$1" path="$2" label="$3"
  printf '#### %s\n\nFrom `%s`.\n\n```text\n' "$title" "$label"
  cat "$path"
  printf '\n```\n\n'
}

# The Zlib copyright lines in licenses.hbs (its mozjpeg-sys block) are copied from the vendored
# mozjpeg SIMD sources the Apple Silicon build compiles (#12). Fail if one of them is not there
# any more, for example after a mozjpeg-sys upgrade. A holder that an upgrade adds is not caught:
# re-read the headers of vendor/simd/arm and vendor/simd/jsimd.h when mozjpeg-sys changes.
check_zlib_notices() {
  local simd="$1/vendor/simd" line
  while IFS= read -r line; do
    grep -rqF -- "$line" "$simd/arm" "$simd/jsimd.h" \
      || { echo "licenses.hbs: '$line' is not in the mozjpeg-sys sources; update the Zlib copyright lines" >&2; exit 1; }
  done < <(sed -n '/crate.name "mozjpeg-sys"/,/{{\/if}}/p' "$dir/licenses.hbs" | grep '^Copyright')
}

# Ghostscript's license, which ADR-0003 allows (its 2026-12-11 amendment): AGPL version 3 or
# later, with the full AGPL text beside it. The JPEG XR folder, under a license that is not
# AGPL compatible, is never built (engine/build.rs leaves it out).
ghostpdl="$third_party/ghostpdl"
check_ghostscript_license() {
  grep -q "GNU Affero General Public License" "$ghostpdl/LICENSE" \
    && grep -q "either version 3" "$ghostpdl/LICENSE" \
    && head -2 "$ghostpdl/doc/COPYING" | grep -q "GNU AFFERO GENERAL PUBLIC LICENSE" \
    || { echo "$ghostpdl/LICENSE is no longer AGPL version 3 or later; check its license against ADR-0003" >&2; exit 1; }
  grep -q '"jpegxr"' engine/build.rs \
    || { echo "engine/build.rs must leave out Ghostscript's jpegxr folder (not AGPL compatible)" >&2; exit 1; }
}
check_ghostscript_license
ghostscript_version="$(sed -nE 's/^GS_VERSION_(MAJOR|MINOR|PATCH)=([0-9]+).*/\2/p' "$ghostpdl/base/version.mak" | paste -sd. -)"
# The Adobe CMaps' license: the comment at the top of each, the same in every one.
adobe_cmap_license() { sed -n 's/^%%Copyright: \{0,1\}//p' "$ghostpdl/Resource/CMap/Identity-H"; }

mozjpeg="$(crate_dir mozjpeg-sys)"
check_zlib_notices "$mozjpeg"
libdeflate="$(crate_dir libdeflate-sys)/libdeflate"
libdeflate_version="$(sed -n 's/^#define LIBDEFLATE_VERSION_STRING[[:space:]]*"\(.*\)"/\1/p' "$libdeflate/libdeflate.h")"
libwebp="$(crate_dir libwebp-sys)/vendor"
libwebp_version="$(sed -nE 's/^#define ENC_(MAJ|MIN|REV)_VERSION[[:space:]]+([0-9]+).*/\2/p' "$libwebp/src/enc/vp8i_enc.h" | paste -sd. -)"
rav1e="$(crate_dir rav1e)"
# libopus, which the opusic-sys crate bundles and builds (#130): its version is in the source,
# and its COPYING is the crate's LICENSE (about.toml).
libopus="$(crate_dir opusic-sys)/opus"
libopus_version="$(sed -nE 's/^PACKAGE_VERSION="([^"]+)"/\1/p' "$libopus/package_version")"
cmp -s "$libopus/COPYING" "$(crate_dir opusic-sys)/LICENSE" \
  || { echo "opusic-sys: its LICENSE is no longer libopus's COPYING; print COPYING here" >&2; exit 1; }
# LAME's sources are vendored, not a submodule (#139): its version is in its version.h.
lame_version="$(sed -nE 's/^# define LAME_(MAJOR|MINOR)_VERSION[[:space:]]+([0-9]+).*/\2/p' "$third_party/lame/libmp3lame/version.h" | paste -sd. -)"

# The Sparkle entry in app/project.yml: its revision (the pin) and its `# version:` line.
sparkle_entry="$(awk '/^  Sparkle:/ { in_entry = 1; next } in_entry && /^[^ ]|^  [^ ]/ { exit } in_entry' app/project.yml)"
sparkle_revision="$(sed -nE 's/^[[:space:]]*revision:[[:space:]]*([0-9a-f]{40})[[:space:]]*$/\1/p' <<<"$sparkle_entry")"
sparkle_version="$(sed -nE 's/^[[:space:]]*#[[:space:]]*version:[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' <<<"$sparkle_entry")"
[[ -n "$sparkle_revision" ]] || { echo "no Sparkle revision (a 40-character commit) in app/project.yml" >&2; exit 1; }
[[ -n "$sparkle_version" ]] || { echo "no Sparkle '# version:' line in app/project.yml" >&2; exit 1; }
(cd app && xcodegen generate --quiet)
xcodebuild -resolvePackageDependencies -project app/Scrunch.xcodeproj \
  -clonedSourcePackagesDirPath "$SCRUNCH_BUILD_ROOT/SourcePackages" >/dev/null
sparkle="$SCRUNCH_BUILD_ROOT/SourcePackages/checkouts/Sparkle"
resolved="$(git -C "$sparkle" rev-parse HEAD)"
[[ "$resolved" == "$sparkle_revision" ]] \
  || { echo "Sparkle resolved to commit $resolved, not the revision $sparkle_revision in app/project.yml" >&2; exit 1; }
# The version line must name the tag of that commit, or the Version column would be wrong.
git -C "$sparkle" tag --points-at HEAD | grep -qxF -- "$sparkle_version" \
  || { echo "Sparkle revision $sparkle_revision in app/project.yml is not the commit of tag $sparkle_version (its '# version:' line); update them together" >&2; exit 1; }

{
  cat <<EOF
# Acknowledgements

<!-- Generated by scripts/acknowledgements.sh. Do not edit by hand. To regenerate, run: scripts/acknowledgements.sh -->

Scrunch is free software under the GNU General Public License, version 3 or later (see [\`LICENSE\`](LICENSE)). Scrunch includes the third-party components below. Each component keeps its own license. The app shows this file in About › Acknowledgements.

**This software is based in part on the work of the Independent JPEG Group.**

## C and C++ libraries

| Component | Version | License | Source | Used for |
|---|---|---|---|---|
| libjxl (jpegli encoder sources only) | v0.11.2, commit $(commit libjxl) | BSD-3-Clause | https://github.com/libjxl/libjxl | JPEG encode |
| Highway | commit $(commit highway) | Apache-2.0 OR BSD-3-Clause (used under BSD-3-Clause) | https://github.com/google/highway | SIMD for jpegli |
| libjpeg-turbo (headers only) | commit $(commit libjpeg-turbo) | IJG, BSD-3-Clause, Zlib | https://github.com/libjpeg-turbo/libjpeg-turbo | jpegli's libjpeg API headers |
| mozjpeg (built by the mozjpeg-sys crate) | mozjpeg-sys $(crate_version mozjpeg-sys) | IJG, BSD-3-Clause, Zlib | https://github.com/mozilla/mozjpeg | Fallback JPEG encode |
| libdeflate (built by the libdeflate-sys crate) | $libdeflate_version | MIT | https://github.com/ebiggers/libdeflate | DEFLATE compression in oxipng |
| libwebp (built by the libwebp-sys crate) | $libwebp_version, libwebp-sys $(crate_version libwebp-sys) | BSD-3-Clause | https://chromium.googlesource.com/webm/libwebp | WebP encode |
| Ghostscript (libgs with the pdfwrite device, its fonts, CMaps and ICC profiles) | $ghostscript_version, commit $(commit ghostpdl) | AGPL-3.0-or-later; its fonts with a font embedding exception; Adobe's CMaps BSD-3-Clause; Droid Sans Fallback Apache-2.0 | https://github.com/ArtifexSoftware/ghostpdl (its source is attached to each Scrunch release) | PDF shrink |
| jbig2dec (bundled with Ghostscript) | commit $(commit ghostpdl) | AGPL-3.0-or-later | https://github.com/ArtifexSoftware/ghostpdl | JBIG2 images in PDFs |
| FreeType (bundled with Ghostscript) | commit $(commit ghostpdl) | FTL (FreeType License) | https://freetype.org | Fonts in PDFs |
| OpenJPEG (bundled with Ghostscript) | commit $(commit ghostpdl) | BSD-2-Clause | https://www.openjpeg.org | JPEG 2000 images in PDFs |
| Little CMS (lcms2mt, bundled with Ghostscript) | commit $(commit ghostpdl) | MIT | https://www.littlecms.com | Color in PDFs |
| libjpeg (IJG, bundled with Ghostscript) | commit $(commit ghostpdl) | IJG | https://ijg.org | JPEG images in PDFs |
| zlib (bundled with Ghostscript) | commit $(commit ghostpdl) | Zlib | https://zlib.net | Compression in PDFs |
| Brotli (bundled with Ghostscript) | commit $(commit ghostpdl) | MIT | https://github.com/google/brotli | Compression in PDFs |
| LAME (libmp3lame, vendored in engine/third_party/lame) | $lame_version | LGPL-2.0-or-later | https://lame.sourceforge.io | MP3 encode |
| libopus (built by the opusic-sys crate) | $libopus_version, opusic-sys $(crate_version opusic-sys) | BSD-3-Clause | https://opus-codec.org | Opus sound in a WebM |

## Frameworks

| Component | Version | License | Source | Used for |
|---|---|---|---|---|
| Sparkle (with bsdiff, sais-lite and ed25519 inside it) | $sparkle_version | MIT; inside it, BSD-2-Clause (bsdiff, the signature verifier), MIT (sais-lite) and Zlib (ed25519), all GPL-3.0 compatible | https://github.com/sparkle-project/Sparkle | Update checks, which are off until the user turns them on |

## Rust crates

The Rust standard library (MIT OR Apache-2.0) is also linked into the app.

This list comes from the dependency tree of the engine, the only Rust code in the app, for macOS on Apple Silicon. It leaves out build dependencies and test-only crates. It includes procedural macros and their dependencies, which run only at build time and are not in the app.

EOF
  about crates.hbs
  cat <<'EOF'

## License texts

### C and C++ libraries

mozjpeg is a fork of libjpeg-turbo, which is based on the IJG's libjpeg. It carries the IJG and libjpeg-turbo terms below. The libjpeg-turbo license and IJG README texts apply to both libjpeg-turbo and mozjpeg. The license file of the mozjpeg-sys crate is under Rust crates below, as its BSD-3-Clause text; the copyright lines of its Zlib-licensed code are there with the Zlib text.

EOF
  license_file "libjxl: BSD-3-Clause" "$third_party/libjxl/LICENSE" "engine/third_party/libjxl/LICENSE"
  license_file "libjxl: patent grant" "$third_party/libjxl/PATENTS" "engine/third_party/libjxl/PATENTS"
  license_file "Highway: BSD-3-Clause" "$third_party/highway/LICENSE-BSD3" "engine/third_party/highway/LICENSE-BSD3"
  license_file "libjpeg-turbo and mozjpeg: libjpeg-turbo licenses (IJG, BSD-3-Clause, Zlib)" \
    "$third_party/libjpeg-turbo/LICENSE.md" "engine/third_party/libjpeg-turbo/LICENSE.md"
  license_file "libjpeg-turbo and mozjpeg: IJG README" \
    "$third_party/libjpeg-turbo/README.ijg" "engine/third_party/libjpeg-turbo/README.ijg"
  license_file "libdeflate: MIT" "$libdeflate/COPYING" "libdeflate-sys $(crate_version libdeflate-sys)/libdeflate/COPYING"
  license_file "libwebp: BSD-3-Clause" "$libwebp/COPYING" "libwebp-sys $(crate_version libwebp-sys)/vendor/COPYING"
  license_file "libwebp: patent grant" "$libwebp/PATENTS" "libwebp-sys $(crate_version libwebp-sys)/vendor/PATENTS"
  license_file "Ghostscript: license notice" "$ghostpdl/LICENSE" "engine/third_party/ghostpdl/LICENSE"
  license_file "Ghostscript and jbig2dec: GNU Affero General Public License, version 3" \
    "$ghostpdl/doc/COPYING" "engine/third_party/ghostpdl/doc/COPYING"
  license_file "jbig2dec: copying notice" "$ghostpdl/jbig2dec/COPYING" "engine/third_party/ghostpdl/jbig2dec/COPYING"
  license_file "Ghostscript's Adobe CMaps: BSD-3-Clause" <(adobe_cmap_license) \
    "engine/third_party/ghostpdl/Resource/CMap/Identity-H"
  license_file "Ghostscript's Droid Sans Fallback font: Apache-2.0" "$ghostpdl/DroidSansFallback.NOTICE" \
    "engine/third_party/ghostpdl/DroidSansFallback.NOTICE"
  license_file "FreeType: FreeType License" "$ghostpdl/freetype/docs/FTL.TXT" "engine/third_party/ghostpdl/freetype/docs/FTL.TXT"
  license_file "OpenJPEG: BSD-2-Clause" "$ghostpdl/openjpeg/LICENSE" "engine/third_party/ghostpdl/openjpeg/LICENSE"
  license_file "Little CMS (lcms2mt): MIT" "$ghostpdl/lcms2mt/COPYING" "engine/third_party/ghostpdl/lcms2mt/COPYING"
  license_file "libjpeg (IJG), bundled with Ghostscript: README" "$ghostpdl/jpeg/README" \
    "engine/third_party/ghostpdl/jpeg/README"
  license_file "zlib: Zlib" "$ghostpdl/zlib/LICENSE" "engine/third_party/ghostpdl/zlib/LICENSE"
  license_file "Brotli: MIT" "$ghostpdl/brotli/LICENSE" "engine/third_party/ghostpdl/brotli/LICENSE"
  license_file "LAME: LGPL-2.0-or-later" "$third_party/lame/COPYING" "engine/third_party/lame/COPYING"
  # libopus's COPYING is the opusic-sys crate's LICENSE, printed once with the Rust crates.
  printf 'libopus is under the license file of the opusic-sys crate, under Rust crates below.\n\n'
  cat <<'EOF'
### Frameworks

EOF
  license_file "Sparkle: MIT, with the licenses of the code inside it" "$sparkle/LICENSE" "Sparkle $sparkle_version/LICENSE"
  cat <<'EOF'
### Patent license of rav1e

rav1e, the AV1 encoder behind AVIF and a WebM's video, ships the Alliance for Open Media patent license next to its BSD-2-Clause license (listed with the other Rust crates).

EOF
  license_file "rav1e: AOMedia Patent License 1.0" "$rav1e/PATENTS" "rav1e $(crate_version rav1e)/PATENTS"
  cat <<'EOF'
### Rust crates

Each text below is the license file that the crates listed with it ship, with their copyright lines.

EOF
  about licenses.hbs
} >"$out"

echo "Wrote $out"
