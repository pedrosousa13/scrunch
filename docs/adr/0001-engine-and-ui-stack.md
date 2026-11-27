# 0001: Engine and UI stack

Status: accepted (2026-11-27)

## Context

Scrunch competes with Competitor A and Competitor B, both GPL-3.0. Scrunch must stay sellable, possibly through the Mac App Store, and possibly closed source later. It must also keep every file on the user's Mac and decode untrusted images safely.

## Decision

Scrunch is MIT/Apache-2.0. No code is copied from Competitor A or Competitor B. Every dependency must have a permissive license; GPL, LGPL and AGPL libraries are not allowed.

| Job | Choice | License |
|---|---|---|
| UI | SwiftUI with Liquid Glass, macOS 26 and later | Apple |
| Swift to Rust bridge | UniFFI | MPL-2.0 (tool only) |
| Decoding untrusted input | Pure-Rust decoders (zune-jpeg, png, image-webp, gif) in a sandboxed XPC helper with no file or network access | MIT/Apache |
| JPEG encode | jpegli (libjxl), mozjpeg as fallback | BSD-3 / IJG |
| PNG lossy | quantette | MIT/Apache |
| PNG lossless | oxipng with zopfli | MIT |
| WebP | libwebp (libwebp-sys) | BSD / MIT |
| AVIF | ravif with rav1e | BSD |
| JPEG XL | libjxl through our own bindings (jpegxl-rs is GPL) | BSD-3 |
| Perceptual quality | ssimulacra2 | BSD-2 |
| Resize | fast_image_resize | MIT/Apache |
| Video | VideoToolbox HEVC/H.264, rav1e for AV1 | Apple / BSD |
| GIF | gif with quantette, or conversion to MP4 / animated WebP (gifski is AGPL) | MIT |
| PDF | lopdf, recompressing embedded images (Ghostscript is AGPL) | MIT |
| Audio | AVFoundation AAC, ebur128 for loudness | Apple / MIT |

Privacy: the app has the App Sandbox and no network entitlement. There is no telemetry, no crash reporter and no in-app updater. Distribution is a notarized DMG and a Homebrew cask.

## Consequences

- PNG output is expected to be slightly larger than libimagequant output. A commercial libimagequant license can be revisited later.
- JPEG XL and jpegli need our own C bindings to libjxl.
- Any new dependency needs a license check before it is added.
