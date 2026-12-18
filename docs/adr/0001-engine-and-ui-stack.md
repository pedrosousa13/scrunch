# 0001: Engine and UI stack

Status: accepted (2026-11-27). Amended 2026-11-28, 2026-11-29, 2026-11-30, 2026-12-01,
2026-12-04, 2026-12-06, 2026-12-07, 2026-12-09, 2026-12-10, 2026-12-11, 2026-12-13, 2026-12-16
and 2026-12-18 (see the amendments at the end).
The license section is superseded by [ADR-0003](0003-gpl-license.md).

## Context

Scrunch competes with two other Mac image optimisers, both GPL-3.0. Scrunch must stay sellable,
possibly through the Mac App Store, and possibly closed source later. It must also keep every file
on the user's Mac and decode untrusted images safely.

## Decision

Scrunch is MIT/Apache-2.0. No code is copied from the competitors. Every dependency must have a
permissive license; GPL, LGPL and AGPL libraries are not allowed.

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
| PDF | lopdf, recompressing embedded images (Ghostscript is AGPL). Replaced by Ghostscript: see the 2026-12-11 amendment to [ADR-0003](0003-gpl-license.md) | AGPL v3+ (lopdf was MIT) |
| Audio | AVFoundation AAC, ebur128 for loudness | Apple / MIT |

Privacy: the app has the App Sandbox and no network entitlement. There is no telemetry, no crash reporter and no in-app updater. Distribution is a notarized DMG and a Homebrew cask.

## Consequences

- PNG output is expected to be slightly larger than libimagequant output. A commercial libimagequant license can be revisited later.
- JPEG XL and jpegli need our own C bindings to libjxl.
- Any new dependency needs a license check before it is added.

## Amendment (2026-11-28)

This note changes the decision above. The text above stays as it was written.

- **License (superseded).** [ADR-0003](0003-gpl-license.md) replaces the license section. Scrunch is
  GPL-3.0-or-later. The rule "every dependency must have a permissive license" and the License
  column of the table are superseded. A dependency now needs a license that is compatible with
  GPL-3.0. No code is copied from the competitors.
- **Updates.** Sparkle 2 (MIT) will be the in-app updater. It is not built yet (#19). It will use its downloader XPC service, so the main app keeps no network entitlement. Update checks will be opt-in. The appcast will be signed with EdDSA and hosted on https://scrunch.pedrosousa.me. The Homebrew cask stays as the second channel. This replaces "no in-app updater".
- **UniFFI.** Its runtime crates (MPL-2.0) are linked into the app, unmodified. MPL-2.0 is per-file copyleft, so this is allowed. This replaces "tool only".
- **Perceptual quality.** Scoring uses `fast-ssim2`, an SSIMULACRA2 implementation (BSD-2-Clause, BSD-3-Clause and MIT). This replaces `ssimulacra2` in the engine. `ssimulacra2` stays as a test-only check.
- **JPEG encode.** Our own C shim calls jpegli from libjxl, pinned by commit (BSD-3-Clause). mozjpeg (IJG, BSD-3-Clause, Zlib) is the fallback.
- **JPEG decode.** zune-jpeg.
- **Time budget.** A first result in 150 ms and the final result in 1 s (two tiers, #28). This replaces the earlier single 150 ms budget. [ADR-0002](0002-performance-and-configurability.md) has the budgets.
- **Audio.** MP3 output uses LAME (LGPL), which GPL-3.0 allows (#20). AAC through AVFoundation stays available.
- **Privacy.** [ADR-0002](0002-performance-and-configurability.md) has the privacy rule. Today the app makes no network traffic at all. After #19, the only network traffic will be the opt-in Sparkle update check.

## Amendment (2026-11-29)

- **WebP and AVIF encode (#6).** WebP uses libwebp through libwebp-sys, to encode only: nothing libwebp decodes reaches it. AVIF uses ravif with rav1e, to encode only. The engine decodes its own WebP and AVIF output, never input, to score it: image-webp for WebP, and avif-parse with rav1d (a pure-Rust port of dav1d) for AVIF. Untrusted input is still only PNG and JPEG, decoded in pure Rust. Sizes, times and the rav1e speed are in [the WebP and AVIF benchmark](../benchmarks/2026-11-29-webp-avif.md).
- **PNG lossy.** libimagequant (the `imagequant` crate, GPL-3.0-or-later) becomes the first lossy PNG quantizer (#31), which [ADR-0003](0003-gpl-license.md) allows. Its palettes carry alpha, so transparent PNGs get lossy output too. On opaque images, quantette also runs while the time budget has room, and the smaller output is kept: each quantizer wins on some images. This replaces the "PNG lossy" row and the consequence that PNG output is larger than libimagequant output. The comparison is in [docs/benchmarks/2026-11-29-libimagequant.md](../benchmarks/2026-11-29-libimagequant.md).

## Amendment (2026-11-30)

- **Lossless JPEG rewrite (#30).** mozjpeg's libjpeg now reads untrusted JPEG input, to rewrite its DCT coefficients with optimized Huffman tables and progressive scans without decoding the pixels. It runs only after zune-jpeg has decoded the same input without error, inside the sandboxed helper, behind the C shim's setjmp error path, and in the fuzz target. Any libjpeg warning fails the rewrite, and the input comes back unchanged. This narrows "Decoding untrusted input": zune-jpeg still decodes every pixel the engine scores. The rewrite takes about 400 ms on the 12 MP photo fixture (release build), so it runs only in the final tier, never the 150 ms fast tier of ADR-0002.

## Amendment (2026-12-01)

- **Updates (built).** Sparkle 2.10.1 is built (#4; it was #19 in the archive repo). This replaces "It is not built yet" in the 2026-11-28 "Updates" note. Update checks are off until the user turns them on: onboarding asks once, and Settings > Advanced changes the choice. "Check for Updates…" in the menu checks once. Sparkle's own "Automatically download and install updates" option is off (`SUAllowsAutomaticUpdates`), so Settings is the only control. Every update DMG and the appcast feed are EdDSA-signed; the app requires both signatures. `scripts/release.sh` makes them.
- **Privacy (built).** This replaces "Today the app makes no network traffic at all" in the 2026-11-28 "Privacy" note: the opt-in update check is now the only network traffic. The main app still has no network entitlement. Sparkle's downloader XPC service makes the request, signed with the App Sandbox and the network client entitlement only (`app/Sparkle/Downloader.entitlements`). `scripts/check-entitlements.sh` allows a network entitlement there and nowhere else.
- **Sandbox exceptions.** The main app has one new entitlement: `com.apple.security.temporary-exception.mach-lookup.global-name` for `me.pedrosousa.scrunch-spks` and `me.pedrosousa.scrunch-spki`. A sandboxed app cannot look up Mach services outside its sandbox. Sparkle's installer runs outside the sandbox, to replace the app, and the app talks to it over these two services (the installer connection and its status). Without them, an update downloads but cannot install. They allow no network or file access.

## Amendment (2026-12-04)

- **Decoding untrusted input (enforced, #156).** A check now enforces this row. In
  `scripts/test.sh`, `scripts/check-engine-isolation.sh` fails when a Mach-O in the app outside
  `Contents/XPCServices` imports a system decoder (ImageIO image sources, CGPDFDocument,
  VideoToolbox decompression, PDFDocument, AVAsset, AVAssetReader, NSBitmapImageRep, CIImage),
  and `scripts/check-decode-sources.sh` fails on a decoding call in Swift code outside the
  helper, with file and line. Each new format (HEIC, PDF, video) must decode in the helper.
  One import is allowed: Sparkle's installer uses NSBitmapImageRep to draw the app icon for its
  authorization prompt, and parses no file bytes with it. A Swift line opts out only with a
  trailing `// decode-allowed #<issue>` comment, as `AppIcon` does to load Scrunch's own bundled
  `AppIcon.icns`.

- **User file write access (#103).** The main app's
  `com.apple.security.files.user-selected.read-only` becomes
  `com.apple.security.files.user-selected.read-write`. A file dropped on the menu bar icon
  is shrunk in place, in the same file, so the drop must grant write access to that file, and
  only the read-write key does. It gives access only to files the user drops or picks in an open
  panel, never to a folder Scrunch chooses. Before each write, the original goes to the backup
  store (#105), so Undo and History can put it back. `scripts/check-entitlements.sh` now requires
  the read-write key and fails on the read-only key or any other new key.

## Amendment (2026-12-06)

- **Watched folders (#108).** Settings > General > Watched folders keeps each folder the user
  picks in an open panel as an app-scoped security-scoped bookmark, so the watch survives a
  relaunch. This uses `com.apple.security.files.bookmarks.app-scope`, which the main app already
  has for backups (#105) and the output folder (#109), and
  `com.apple.security.files.user-selected.read-write`, so a new image in the folder can be shrunk
  in place. No other entitlement is added: no temporary exception for a file path (such as the
  Desktop) and no access to a standard folder (such as Pictures). Scrunch watches only folders the
  user picked. `scripts/check-entitlements.sh` passes with the app-scope key and fails on any
  other new key; `scripts/test-check-entitlements.sh` tests the file access keys a watched folder
  could seem to need.

## Amendment (2026-12-07)

- **HEIC input (#161).** HEIC files are decoded and encoded with ImageIO, in the decoder helper
  only (`app/Sources/ScrunchDecoderService/HEIC.swift`): the first untrusted input that is not
  decoded in pure Rust. This narrows "Decoding untrusted input" for HEIC, by the maintainer's
  decision of 2026-12-04. The app process never decodes the image: to tell a HEIC from a PNG or a
  JPEG, it reads only the signature in the first 64 bytes of the file, the file type box ("ftyp")
  and its brands (`ImageType(signatureOf:)`), as it reads the PNG and JPEG signatures.
  `scripts/check-decode-sources.sh` and `scripts/check-engine-isolation.sh` still pass. Before
  ImageIO reads a HEIC, the helper checks that its top-level boxes are not cut short, that one of
  them is the media data box, and that its size is within the engine's limits. A seeded fuzz pass
  (`HEICInputFuzzTests`) drives these checks and ImageIO's open and decode. The engine's quality
  search and SSIMULACRA2 metric pick the HEVC quality: the helper hands the engine the decoded
  pixels and an encoder (`search_foreign`, a UniFFI foreign trait), so HEIC meets the same targets
  as JPEG. ImageIO's HEVC encoder has no lossless mode, so at Lossless and in the first tier a
  HEIC only has its metadata replaced, its image data copied as it is. An HDR or animated HEIC is
  left as it is. Another output format starts from a lossless PNG of the HEIC that ImageIO writes
  in the helper.
- **HEIC budget (#161, ADR-0002).** On a 12 MP HEIC, the first tier (the Lossless metadata
  rewrite) gives its result within 150 ms; it measured 2 to 4 ms on an M3 Pro. The final tier is
  the preset's full search, with no time limit (#172). `HEICTimingTests` checks the 150 ms in the
  Timing step.
- **WebP input (#162).** WebP files are decoded with ImageIO, in the decoder helper only
  (`app/Sources/ScrunchDecoderService/WebP.swift`), as HEIC files are, by the maintainer's
  decision of 2026-12-04. The app process never decodes the image: to tell a
  WebP from the other formats, it reads only the RIFF signature in the first 12 bytes of the file
  ("RIFF", a size, "WEBP"; `ImageType(signatureOf:)`). `scripts/check-decode-sources.sh` and
  `scripts/check-engine-isolation.sh` still pass. Before ImageIO reads a WebP, the helper checks
  that the RIFF size ends at the end of the file, that no chunk is cut short, that one chunk holds
  image data, and that the image is within the engine's limits. A seeded fuzz pass
  (`WebPInputFuzzTests`) drives these checks, ImageIO's open and decode, and the PNG written from
  them. ImageIO does not write WebP, so the engine encodes the result with its own WebP encoder
  (libwebp, from #159), from a lossless PNG of the decoded image that ImageIO writes in the
  helper with the color profile and metadata: lossless for a graphic and at Lossless, the preset's
  SSIMULACRA2 quality search for a photo. The EXIF orientation is applied to the pixels, as for
  any conversion to WebP, and of the metadata only the EXIF and the XMP the policy keeps are kept,
  both with the orientation set to 1. An animated WebP is left as it is.
- **WebP budget (#162, ADR-0002).** A WebP has no fast lossless step, so the first tier gives no
  result. The final tier is the preset's full search, with no time limit (#172): on a 12 MP WebP
  it took 4.5 to 5 s on an M3 Pro (load average 2), of which 0.6 s is ImageIO's decode and the
  PNG, about the time of a 12 MP photo converted to WebP (#159). Under a budget (a copied file),
  the PNG's time comes off the engine's budget.
- **AVIF input (#163).** AVIF files are decoded with ImageIO, in the decoder helper only
  (`ImageIOInput` in `app/Sources/ScrunchDecoderService/`), as HEIC and WebP files are, by the
  maintainer's decision of 2026-12-04. The app process never decodes the image: to tell an AVIF
  from the other formats, it reads only the file type box ("ftyp") in the first 64 bytes of the
  file and its brands, "avif" or "avis" (`ImageType(signatureOf:)`), as for HEIC.
  `scripts/check-decode-sources.sh` and `scripts/check-engine-isolation.sh` still pass. Before
  ImageIO reads an AVIF, the helper checks its top-level boxes as for a HEIC, and that the image
  is within the engine's limits. A seeded fuzz pass (`AVIFInputFuzzTests`) drives these checks,
  ImageIO's open and decode, and the PNG written from them. The engine encodes the result with
  its own AVIF encoder (ravif, from #159), from a lossless PNG of the decoded image that ImageIO
  writes in the helper with the color profile and the metadata the policy keeps: the preset's
  SSIMULACRA2 quality search at Balanced and Smallest. At Lossless an AVIF stays as it is: ravif
  has no lossless mode, and ImageIO cannot rewrite an AVIF's metadata without decoding it ("not
  supported for lossless metadata modification"), so there is no lossless step. The orientation
  (an irot or imir property, or the EXIF's) is applied to the pixels, and of the metadata only
  the EXIF and the XMP the policy keeps are kept, both with the orientation set to 1. An animated
  AVIF, or an HDR one (a PQ or HLG color space, or a gain map), is left as it is: ravif takes
  8-bit pixels and would flatten it.
- **AVIF budget (#163, ADR-0002).** An AVIF has no fast lossless step, so the first tier gives no
  result. The final tier is the preset's full search, with no time limit (#172): on a 12 MP AVIF
  (photo-12mp.jpg saved by avifenc at quality 90) it took 6.1 s at Balanced and 4.6 s at Smallest
  on an M3 Pro under a load average of 10 to 12. Under a budget (a copied file), the PNG's time
  comes off the engine's budget.

## Amendment (2026-12-08)

- **TIFF input (#164).** TIFF files are decoded and written with ImageIO, in the decoder helper
  only (`app/Sources/ScrunchDecoderService/TIFF.swift` and `ImageIOInput`), as HEIC, WebP and
  AVIF files are, by the maintainer's decision of 2026-12-04. The app process never decodes the
  image: to tell a TIFF from the other formats, it reads only the header in the first 4 bytes of
  the file, the byte order and 42, or 43 for a BigTIFF (`ImageType(signatureOf:)`).
  `scripts/check-decode-sources.sh` and `scripts/check-engine-isolation.sh` still pass. Before
  ImageIO reads a TIFF, the helper checks that its first image file directory, every value it
  points to and every strip or tile of the image fit in the file, and that the head of the next
  directory does: ImageIO decodes a TIFF cut short in its image data without an error, the
  missing pixels gray. A file that ImageIO reads as a camera raw image is not a TIFF. A seeded
  fuzz pass (`TIFFInputFuzzTests`) drives these checks, ImageIO's open and decode, the PNG written
  from them and the TIFF written again. With "Same as original", a TIFF stays lossless at every
  preset: ImageIO writes the decoded image again with LZW and with Deflate, and the smaller is
  kept when it is smaller than the original. ImageIO ignores the compression for an image added
  with its metadata, so the helper writes the compressed image first, then copies it as it is with
  the metadata the policy keeps. Every pixel, the color profile and the orientation tag stay. A
  TIFF with more than one page is left as it is ("Skipped: multi-page image"), and so is one with
  a PQ or HLG profile. ImageIO gives a TIFF no frame delays, so Scrunch cannot tell an animated
  TIFF from a multi-page one: both are multi-page. Another output format starts from a lossless
  PNG of the TIFF that ImageIO writes in the helper, as for HEIC.
- **TIFF budget (#164, ADR-0002).** A TIFF has no fast lossless step within 150 ms: LZW alone
  took about 240 ms on a 12 MP image, so the first tier gives no result. The final tier has no
  time limit (#172): on a 12 MP uncompressed TIFF (photo-12mp.jpg saved by ImageIO, 36.6 MB) it
  took 0.9 s at every preset on an M3 Pro under a load average of 5, to a 15.1 MB LZW TIFF.
  The TIFF write takes no budget: the app sends a file's shrink with none.

## Amendment (2026-12-09)

- **Competitor names (#89).** By maintainer decision (#89), the repository no longer names the
  two competitors. The Context, the Decision and the 2026-11-28 amendment above were edited to
  say "two other Mac image optimisers" and "the competitors" in place of their names; the
  benchmark reports call them competitor A and competitor B. This is the one exception to "the
  text above stays as it was written". The decision itself is unchanged.

## Amendment (2026-12-10)

- **GIF input (#131).** GIF files, animated or not, are decoded by the gif crate (pure Rust, in
  the table above) in the engine, inside the sandboxed helper; the engine also writes them. The
  app reads only the signature in the first 6 bytes ("GIF87a" or "GIF89a",
  `ImageType(signatureOf:)`) and never decodes a GIF. The engine reads the block structure through
  the trailer first, so a GIF cut short is refused, and so is one with a pixel whose index is
  outside its palette, which viewers show differently. A GIF stays a GIF with every frame, its
  delay, the loop count and transparency. At Lossless the engine keeps the smaller of two
  pixel-identical rewrites: the same frames, each with only the palette entries it uses, and the
  frames rebuilt from how each one shows, each covering only what changed, the unchanged pixels
  transparent, with one global palette when the colors fit. Balanced and Smallest add the rebuilt
  frames in one palette from libimagequant (already a dependency, GPL-3.0-or-later) of fewer and
  fewer colors, while up to 8 sampled frames meet the preset's SSIMULACRA2 target. gifski was not
  needed: no new encoder crate. The output is kept only when it is smaller. The metadata policy
  applies to comment and application extensions; the loop count (NETSCAPE2.0, ANIMEXTS1.0) and an
  ICC profile (ICCRGBG1) always stay, and plain text extensions, which no browser draws, are
  dropped. A GIF has no fast step, so the first tier gives no result. It is never converted to
  another format, whatever Settings > Formats chooses, and its capsule has no downscale, crop,
  Convert or Fit under. The decoded frames may have at most 200 M pixels in all; the rebuilt and
  lossy candidates hold every frame on the canvas, at most 100 M pixels in all, and a longer
  animation gets only the rewrite that keeps its frames. A second fuzz target,
  `engine/fuzz/fuzz_targets/gif_input.rs`, feeds input behind a GIF signature to every preset;
  `scripts/fuzz.sh` runs it after `untrusted_input`.
- **zenjpeg's lossless JPEG rewrite (#200).** With the "Pure-Rust JPEG encoder" setting on,
  zenjpeg (pure Rust, its `decoder` feature) reads untrusted JPEG input in place of mozjpeg's
  libjpeg, to rewrite its DCT coefficients as progressive scans without decoding the pixels
  (`zenjpeg::lossless::restructure`). It runs inside the sandboxed helper. As for mozjpeg
  (2026-11-30), it runs on a primary image only after zune-jpeg has decoded the same input
  without error. An HDR gain map is the exception: the engine rewrites the gain map before
  anything decodes it (`engine/src/hdr.rs`), as it already did with mozjpeg. A strict read of
  the coefficients comes first: input it refuses, such as a scan cut short, fails the rewrite,
  and the input comes back unchanged. Input that zenjpeg would not write as the standard says,
  or whose Adobe transform libjpeg does not know, goes to mozjpeg, which rewrites or refuses it
  as before. This narrows "Decoding untrusted input" as the 2026-11-30 amendment does:
  zune-jpeg still decodes every pixel the engine scores. The fuzz target
  (`engine/fuzz/fuzz_targets/untrusted_input.rs`) runs `optimize` with the setting on, so
  zenjpeg's parse and rewrite of the input are fuzzed. Random input reaches the gain-map
  rewrite only when it forms an Ultra HDR file.
- **Video input (#125).** MP4 and MOV files are read and encoded again with AVFoundation and
  VideoToolbox, in the decoder helper only (`app/Sources/ScrunchDecoderService/Video.swift`), by
  the maintainer's decision of 2026-12-10. The app process never decodes a video: it tells one
  from the first 64 bytes (a file type box with a QuickTime or MPEG-4 major brand, or a QuickTime
  movie's first atom; `ImageType(signatureOf:)`), opens the file for reading and an empty file for
  writing. Detection walks past leading `wide`, `pnot`, `free` and `skip` atoms, and refuses
  the 3GPP, 3GPP2, DASH and F4V brands: they are other containers. The app passes both files
  to the helper as file handles over XPC (`VideoRequest`). No video bytes
  cross XPC, and no entitlement is added: the helper copies the video from its handle into its own
  temporary folder, which the App Sandbox gives it, and the result back to the other handle.
  `scripts/check-decode-sources.sh` and `scripts/check-engine-isolation.sh` still pass. HEVC is
  tried first, then H.264; each lossy preset has a VideoToolbox constant quality from a checked-in
  benchmark (`docs/benchmarks/2026-12-10-video-quality.md`), and three sampled frames must meet
  the preset's video SSIMULACRA2 target with the engine's metric: 75 at Balanced and 65 at
  Smallest, a table separate from and below the image targets (80 and 70), chosen with the same
  benchmark so that a typical 30 Mb/s recording shrinks at Balanced (the maintainer's decision of
  2026-12-10). A result that is not smaller is not kept. At Lossless the samples are copied into a
  new file of the same container. The Metadata policy applies to the movie's metadata; Remove
  location removes every QuickTime location item. An HDR video (PQ or HLG) is left as it is at
  Balanced and Smallest.

## Amendment (2026-12-11)

- **Sound input (#139).** WAV, AIFF and FLAC files are shrunk into another format: a WAV into an
  MP3, an AIFF or a FLAC into an AAC file in M4A, at Balanced and Smallest only; at Lossless a
  sound stays as it is. This uses the 2026-11-28 "Audio" note: LAME for MP3 and AVFoundation for
  AAC. The app reads only the signature in the first 12 bytes ("RIFF", a size, "WAVE"; "FORM", a
  size, "AIFF" or "AIFC"; "fLaC"; `ImageType(signatureOf:)`) and never decodes a sound. In the
  decoder helper, the engine first checks the file's chunks (WAV, AIFF) or metadata blocks (FLAC)
  and refuses one that is cut short, and reads its tags and cover art (`read_audio`). A WAV's
  sizes may be as recording and streaming tools leave them: a RIFF size of 0, 0xFFFFFFFF or past
  the end, and a data size of 0 or 0xFFFFFFFF, are read to the end of the file, and the last chunk
  may lack its pad byte. AVFoundation refuses a WAV whose RIFF or data size is 0, so such a file
  fails in the helper. A WAV over 4 GB (RF64) is not read. AVFoundation
  (`AVURLAsset`, `AVAssetReader`) then decodes the sound in the helper only, from a temporary file
  in the helper's own container, to 32-bit float samples, at most two channels; a sound that
  decodes to fewer frames than it says it holds is refused. `scripts/check-decode-sources.sh` and
  `scripts/check-engine-isolation.sh` still pass. A seeded fuzz pass (`AudioInputFuzzTests`) drives
  this open path, and a cargo-fuzz target (`engine/fuzz/fuzz_targets/audio_input.rs`) the engine's
  reader and the MP3 encoder.
- **LAME (#139).** libmp3lame is built into the engine from the LAME 4.1 release
  (LGPL-2.0-or-later, which GPL-3.0 allows). LAME has no git repository to pin as a submodule, as
  jpegli is, so its library sources are vendored unchanged in `engine/third_party/lame`; the
  release tarball's SHA-256 is in `engine/build.rs`. The sources are in the repository, so the
  source of a release's tag carries them, as ADR-0003's source terms ask. MP3s are VBR, about V2
  (190 kbps) at Balanced and V5 (130 kbps) at Smallest, with an ID3v2.4 tag and LAME's Info tag
  frame, so players read the exact duration.
- **AAC (#139).** `AVAssetWriter` encodes AAC at a long-term average of 256 kbps at Balanced and
  160 kbps at Smallest, for one channel or two, at the input's sample rate up to 48 kHz. Below
  44.1 kHz the encoder takes less (64 kbps for one channel at 22.05 kHz): such a sound gets the
  highest rate the encoder reports for it.
- **Tags (#139).** Title, artist, album, track number and cover art always stay; date, genre and
  comment follow "Keep other metadata"; a LOCATION tag follows "Remove location". The cover art,
  a JPEG or a PNG, is shrunk by the engine at the run's preset and kept only when smaller.
- **Local interface (#141).** Other processes of the user's shrink files through one XPC
  interface of the running app: the scrunch command now, and the MCP server (#146) and URL actions
  (#147) later, with the same request and response (`ScrunchServiceProtocol`). The app is
  sandboxed and cannot publish a Mach service itself. A launch agent in the bundle, the broker
  (`Contents/Helpers/ScrunchBroker`), publishes two Mach services. The app registers it with
  `SMAppService.agent` only when the user turns on "Allow the scrunch command" in Settings >
  Advanced, and unregisters it when the user turns that off; off is the default. So a user who
  never turns it on gets no Login Items entry and no Background Items notification. While it is
  on, macOS lists it in System Settings > General > Login Items, and each launch registers it
  again if macOS lost it. With it off, a caller reaches no broker, and the scrunch command says
  to turn it on. The running
  app hands the broker the endpoint of an anonymous listener, and a caller gets that endpoint from
  the broker, then talks to the app directly. With no app running, the caller gets no endpoint
  and says so. Only code signed as the app may register (`setConnectionCodeSigningRequirement`).
  The scrunch command requires the broker's and the app's code signatures, and gets one reply
  from the app before it sends file handles, because XPC checks a requirement only on what the
  peer sends (#263).
- **Application group (#141).** The app and the broker get one new entitlement,
  `com.apple.security.application-groups`, with the one group `89925R72N3.<bundle id>`: the
  broker's Mach services are named under it, the only names the sandboxed broker may publish and
  the sandboxed app may look up. No group container is used: the scrunch command keeps its
  backups in a folder of its own (2026-12-16, "Command-line backups (#256)"), as macOS protects a
  team-ID group container from a process without the group entitlement. The broker has the App
  Sandbox and this group and nothing else; the scrunch command has no entitlement.
  `scripts/check-entitlements.sh` allows exactly this group on the app and the broker.
- **Who may call (#141).** Any process of the same user may call the local interface. This is
  the trust of a Finder Service, and it is accepted: such a process can already read and write
  the files it would send. Callers are not authenticated beyond that.
- **Files as handles (#141).** The caller opens each file itself and passes two file handles:
  the file, open for reading, and a new, empty file for the result. The app never writes into the
  file it reads, and refuses a request that asks it to. To shrink in place, the scrunch command
  (which has no sandbox) makes the new file hidden beside the original, and renames it over the
  original with `rename(2)` only when the app answers with a smaller result; otherwise it
  deletes it. So a run that fails partway leaves the original as it was. The renamed file gets
  the original's permissions and extended attributes, Finder Tags among them. The app gets no
  access to any path, and no new file access. The sandbox does not let the app read or set an
  extended attribute or a date through a handle, so the caller checks and writes the **Shrunk
  mark**, and copies the dates itself. The app cannot restore the file either. The files are
  shrunk by the drop's code (`DroppedFileShrinker`), queued behind drops. Since #256, the scrunch
  command keeps a backup, saves a file in the preset's output format under its new extension and
  keeps the dates when "Keep file dates and tags" is on: see the 2026-12-16 amendment,
  "Command-line backups (#256)". The MCP server (#146) still keeps each file's format and no
  backup. Known gap: the app records the History entry when it writes the new file, so when the
  command's final rename then fails, History shows a file as shrunk that the command reports as
  failed; the command deletes that file's backup, so the entry's `scrunch restore` finds none.
- **Distribution (#141).** The scrunch command ships in `Scrunch.app/Contents/Helpers`, not in
  `Contents/MacOS`, where "scrunch" and "Scrunch" would clash on a case-insensitive volume. The
  Homebrew cask links it with a `binary` stanza; Settings > Advanced shows its path.

## Amendment (2026-12-12)

- **MCP server (#146).** `scrunch mcp` runs the scrunch command as a Model Context Protocol
  server, for AI agents: newline-delimited JSON-RPC 2.0 on its standard input and output, which
  the agent's client starts as a child process. It opens no socket and listens on no network
  port; HTTP and SSE transports are out of scope. It is a minimal hand-written implementation
  (`ScrunchCommandLine/MCPServer.swift`: `initialize`, `ping`, `tools/list`, `tools/call`), so
  no dependency was added. Its tools `shrink`, `convert` and `resize` reuse the scrunch command's
  run: the command opens each file and sends handles, as with "Files as handles (#141)" above,
  so the same file access rules apply. A convert writes a new file under the format's extension,
  beside the original or in the output folder, and never over the original; a resize is written
  in place or in the output folder. In the app, a convert or resize goes through the Shortcuts
  actions' run (#142) on the handle's bytes. `get_settings` returns the preset, Maximum size, the
  **Metadata policy** and "Shrink HDR images", read only: nothing writes a setting over the local
  interface.
- **Allow AI agents (#146).** A request from the MCP server says so (`ShrinkRequest.client`),
  and the app answers it, and the request for its settings, only while "Allow AI agents (MCP)"
  is on in Settings > Advanced; off is the default. Convert and resize are for agents only: the
  app refuses a request with a format or a resize unless it says it comes from an agent, so the
  switch gates them also for a caller that does not say so. The app checks it, not the command: the
  command cannot read the sandboxed app's settings, and a caller cannot skip a check made on the
  other side. The MCP server asks for the settings before each tool call, so with the switch off
  every call is an error that names the switch, and no file is opened. The broker runs only while
  "Allow the scrunch command" is on, so the AI agents switch needs it, and is dimmed without it.
  Any process of the user's can still call the local interface as the scrunch command does, as
  "Who may call (#141)" above accepts; the switch keeps agents that use MCP out, not code that
  runs as the user.
- **URL actions (#147).** This replaces "and URL actions (#147) later" in "Local interface
  (#141)": URL actions do not use the local interface. A URL cannot give the sandboxed app access
  to a path it names, so `scrunch://` carries no file path: its actions shrink the clipboard,
  pause or resume automatic mode and open Settings, each with the menu's command. Another app
  that shrinks files uses the local interface as the scrunch command does; it is documented for
  them in `docs/local-interface.md`, with its request and response types.

## Amendment (2026-12-13)

- **Sparkle prerelease (#262).** Sparkle moves from 2.10.1 to 2.11.0-beta.2, for
  GHSA-rw5q-p75w-q253. This replaces the version in the 2026-12-01 "Updates (built)" note. The
  app stays on this prerelease until Sparkle 2.11.0 is stable, then moves to that release.

## Amendment (2026-12-16)

- **Video to GIF (#126).** An MP4 or MOV converts to an animated GIF with gifski
  (AGPL-3.0-or-later, which [ADR-0003](0003-gpl-license.md)'s 2026-12-05 amendment allows), in
  the engine. This narrows the GIF row's "gifski is AGPL": gifski encodes a video's frames only;
  a GIF still shrinks with the gif crate and libimagequant (#131). The engine never reads the
  video. The decoder helper reads it from a file handle, as for a video shrink (#125), and
  decodes with AVFoundation (`AVAssetImageGenerator`, `VideoGIF.swift`) the frames the
  engine's plan asks for (`gif_plan`): the source frame rate capped at 15 fps, the longest side
  at most 800 px, upright, never upscaled. These caps are constants, not settings. It hands
  each frame and its time to the engine's encoder (`GifEncoder`), whose gifski quality is 100
  at Lossless, 90 at Balanced and 70 at Smallest; the GIF loops forever, and the sound is
  dropped. An HDR video's frames are tone-mapped to SDR (`forceSDR`). The limits, and the 60 s
  cap on the videos offered, are in ADR-0002's 2026-12-16 amendment. The GIF goes back through
  the other file handle (`VideoConvertRequest`); no video or GIF bytes cross XPC, and no
  entitlement is added. `scripts/check-decode-sources.sh` and
  `scripts/check-engine-isolation.sh` still pass. The app declares GIF, MPEG-4 and QuickTime
  movies as related items (`NSIsRelatedItemType`), so the GIF can be written beside its video
  and Restore can write the video back beside the GIF.
- **Video to WebM (#130).** An MP4 or MOV converts to a WebM of AV1 video and Opus sound, only
  from the capsule's Convert menu ("WebM (AV1)"). Apple Silicon has no AV1 hardware encoder, so
  the engine encodes AV1 with rav1e (BSD-2-Clause), already in the tree through ravif, now also a
  direct dependency pinned to ravif's version, at speed 6 and a quantizer of 60 (Lossless), 100
  (Balanced) or 140 (Smallest), 8-bit 4:2:0 BT.709. Three dependencies are added, each pinned
  exactly: opusic-sys 0.7.9 (BSD-3-Clause), which builds libopus 1.6.1 (BSD-3-Clause) from the
  source it bundles, with CMake, for the sound at 64 kbps a channel at Balanced; webm-muxer 0.1.0
  (MIT OR Apache-2.0), a pure-Rust WebM muxer with no dependencies; and matroska-demuxer 0.8.2
  (Zlib OR MIT OR Apache-2.0), pure Rust with no dependencies, which reads back the engine's own
  WebM (`read_webm`) for tests, never input. No VP9 and no SVT-AV1. As for a GIF, the engine
  never reads the video: the decoder helper decodes every frame, upright, as BT.709 SDR, and the
  mixed sound at 48 kHz in one or two channels, with AVFoundation (`VideoWebM.swift`), and hands
  them to the engine's `WebmEncoder`. The request is a `VideoConvertRequest`; no video or WebM
  bytes cross XPC, and no entitlement is added. The app declares WebM (`org.webmproject.webm`) a
  related item, as for a GIF, so the WebM can be written beside its video.
- **Command-line backups (#256).** A run of the scrunch command now works like a drop, with
  these differences. This updates the limits in the 2026-12-11 "Files as handles (#141)" note.
  - **Backup location.** Before it sends the request, the command copies each file it shrinks in
    place (a clone on APFS) into a folder of its own:
    `~/Library/Application Support/Scrunch/CommandBackups/<application group>`, one folder per
    backup, mode 0700, named by its id. Each holds the original bytes and a record: the original's
    path, the new file's name after a format change, and the size, modification date and SHA-256
    hash of the file as the command left it. No entitlement is added and no prompt shows. The
    app-group container is not used: on macOS 15 and later, a process without the group
    entitlement cannot write a team-ID group container without a privacy prompt, and a run with
    no one to answer it would fail. A folder per application group keeps the Debug command from
    pruning the Release app's backups. A file shrunk into `--output` gets no backup: its
    original is not changed.
  - **History.** The request names the backup's id and the file's path (`ShrinkRequest.File`).
    The app records them in the History entry (`HistoryEntry.commandLine`), which marks a
    command-line entry; the path gives the app no file access. This is the one path History
    stores on disk, for the command its Restore shows (docs/design/README.md, "Privacy rule").
    The app has no access to the backup, so Restore of such an entry does not change the file:
    it shows `scrunch restore '<path>'`, with Copy Command.
  - **Prune.** The app cannot delete these backups. At the end of each run, the command asks the
    app over the local interface which backup ids History still uses (`backupsInUse`), and
    deletes its other backups. It keeps those of a run in progress: a run holds a shared `flock`
    on each backup it made until it exits, and a backup is made under a hidden name and renamed
    to its id once whole. When the app does not answer, nothing is pruned. A file that does not
    shrink, or whose result cannot be put in place, leaves no backup.
  - **Output format.** The app applies the preset's output format, as for a drop (#159), and
    returns the result's extension when the format changed (`ShrinkFileResult.format`). The
    command renames the new file beside the original under that extension, never over a file
    (`renamex_np` with `RENAME_EXCL`), then removes the original, which is in the backup. A
    taken name fails the file. With `--output`, the new file in the folder gets the new
    extension.
  - **Dates and Tags.** The response says whether "Keep file dates and tags" is on
    (`ShrinkResponse.keepsFileDatesAndTags`). When it is, the command gives the written file the
    original's creation and modification dates and its Date Added (`setattrlist`); the extended
    attributes, Finder Tags among them, are copied with `copyfile` either way. The **Shrunk mark**
    is written last, since it records the modification date.
  - **Restore.** `scrunch restore <file>...` puts back each file's newest backup without the
    app. The original goes back in place only while the file is as the command left it (size,
    modification date and hash); after a format change, under its own name, and the new file
    goes. Otherwise the original is written beside the file as a new file, never over a file.
    In place, the original is written to a new hidden file beside the file, then renamed over
    it, so a restore that fails leaves the file as it was; a link at the path is never followed,
    and counts as a changed file. The backup is then deleted. History does not learn of the
    restore.

## Amendment (2026-12-18)

- **Sparkle stable (#313).** Sparkle moves from 2.11.0-beta.2 to the stable 2.11.0. This
  completes the 2026-12-13 "Sparkle prerelease" note: the app no longer uses a prerelease.
