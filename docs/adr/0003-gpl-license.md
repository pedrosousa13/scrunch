# 0003: Scrunch is GPL-3.0-or-later

Status: accepted (2026-11-28), amended (2026-12-01): Sparkle is built; amended (2026-12-05): AGPL
dependencies are allowed; amended (2026-12-11): Ghostscript shrinks PDFs; amended (2026-12-14):
a PDF keeps less metadata, and one left as it is for its attachments says so. Amended (2026-12-16):
gifski turns videos into GIFs. Amended (2026-12-18): the attachment test reads inside object
streams, and one it cannot check counts as an attachment.
Supersedes the license section of [ADR-0001](0001-engine-and-ui-stack.md).

## Context

ADR-0001 made Scrunch MIT/Apache-2.0 so that it could stay closed source or go to the Mac App Store later. That rule kept the best compressors out of Scrunch. libimagequant (PNG), gifski (GIF) and Ghostscript (PDF) are GPL-3.0 or AGPL-3.0, and LAME (MP3) is LGPL. Scrunch competes on output size and quality, so these encoders matter more than a closed-source option.

## Decision

Scrunch is licensed under GPL-3.0-or-later. The full text is in [`LICENSE`](../../LICENSE) at the repository root, and every crate has `license = "GPL-3.0-or-later"`. The workspace `Cargo.toml` sets it for its members, and `engine/fuzz/Cargo.toml` sets it for the fuzz crate.

- Scrunch can use any dependency with a license that is compatible with GPL-3.0: permissive licenses, MPL-2.0, LGPL, GPL-3.0 and AGPL-3.0. `deny.toml` holds the exact list.
- Licenses that GPL-3.0 cannot combine with stay out. Examples are GPL-2.0-only, proprietary licenses, and crates with no license or an unknown license. `cargo deny check licenses` enforces this in `scripts/test.sh`.
- Scrunch can still be sold. The GPL allows a fee for copies, and the source code stays available to each customer under the GPL.
- No code is copied from the competitors. Both are GPL-3.0, so a copy would be legal, but the
  maintainer rule stays: Scrunch is our own code.
- Each bundled third-party component and its license is in [`ACKNOWLEDGEMENTS.md`](../../ACKNOWLEDGEMENTS.md). The app shows this file in About › Acknowledgements.

## Consequences

- A closed-source version of Scrunch is no longer possible.
- The Mac App Store is effectively out. Its terms of use add restrictions that conflict with the GPL.
- Distribution is a notarized DMG and a Homebrew cask. Sparkle 2 will add in-app updates (#19, not built yet). See the 2026-11-28 amendment to ADR-0001.
- Each new dependency still needs a license check. The check now asks "is it compatible with GPL-3.0?", not "is it permissive?". After a dependency change, run `scripts/acknowledgements.sh` to update `ACKNOWLEDGEMENTS.md`.
- The ADR-0001 alternatives that existed only to avoid copyleft can now be replaced. Examples: libimagequant for PNG, gifski for GIF, Ghostscript for PDF and LAME for MP3. Each change needs its own issue.

## Amendment (2026-12-01)

- Sparkle 2 (MIT) is built (#4; #19 in the archive repo). This replaces "not built yet" in the Consequences. Its license and the licenses of the code inside it (bsdiff and its signature verifier: BSD-2-Clause; sais-lite: MIT; ed25519: Zlib) are compatible with GPL-3.0 and are in `ACKNOWLEDGEMENTS.md`.

## Amendment (2026-12-05): AGPL-3.0 dependencies

Maintainer decision (#185): **AGPL is allowed for now.** A later issue may revisit this.

- Scrunch stays GPL-3.0-or-later. It now includes code under AGPL-3.0-only: zenwebp, the
  pure-Rust WebP encoder (#185), and zenjpeg, the pure-Rust JPEG encoder (#186). Their license
  expression is `AGPL-3.0-only OR LicenseRef-Imazen-Commercial`; Scrunch takes the AGPL option.
- GPLv3 section 13 allows the combination: a GPLv3 work can be combined with AGPLv3 code into one
  work. Each part keeps its own license, but the AGPL's network-interaction requirement (section
  13 of AGPLv3) applies to the combination as such, not only to the AGPL parts.
- The source terms are the GPL's: each copy must come with its complete corresponding source, or
  with access to it. Scrunch does this through GPLv3 section 6(d): the DMG is downloaded from a
  GitHub release of the public repository, and the same release offers the source of its tag.
  That source archive does not include the Rust crates that are statically linked into the app.
  The complete corresponding source is the tagged repository plus the exact crate versions that
  its `Cargo.lock` names, which crates.io serves. The AGPL parts add no new source duty for a
  distribution.
- The network-interaction requirement applies to users who interact with a modified version of
  the combined work over a network. Scrunch is a local Mac app with no server: nobody interacts
  with it remotely, so the requirement changes nothing today. It would matter if Scrunch code ran
  as a network service.
- The AGPL parts are version 3 only. While they are in Scrunch, the combined work cannot move to
  a later GPL version. Scrunch's own code stays "or later".
- The commercial license option of those crates is not needed for a GPL app, and Scrunch does
  not take it.
- The Mac App Store stays closed, as in the Consequences above.
- `deny.toml` already allows `AGPL-3.0-only`. `cargo deny check licenses` accepts the
  `OR LicenseRef-Imazen-Commercial` expression with no new exception, because one side of the
  `OR` is allowed.
- New encoders land behind an Advanced setting, off by default, until their benchmark shows
  parity. A separate issue turns the default on and removes the old dependency.

## Amendment (2026-12-11): Ghostscript for PDF (#134)

Maintainer decision (#134, 2026-12-10): **PDF files shrink with Ghostscript**, linked into the
decoder helper. This replaces the PDF row of ADR-0001's table (lopdf, which was there only to
avoid the AGPL). lopdf stays out: it was the fallback if Ghostscript could not run sandboxed, and
it can.

- **What and which version.** Ghostscript 10.08.1, from the ghostpdl repository at commit
  `ac1cf68d3272ab9355959f054668920ec89a3418` (the `ghostpdl-10.08.1` tag, #310), a git submodule
  at `engine/third_party/ghostpdl` pinned by commit, like libjxl. `engine/build.rs` builds it with
  its own configure script (autoconf must be installed) and make: only the PostScript and PDF
  interpreter (libgs) with the pdfwrite device, its init files, fonts, CMaps and ICC profiles
  compiled in. The PCL, XPS and JPEG XR folders are never built. It is linked with a small C shim
  (`engine/csrc/ghostscript_shim.c`) into one object that exports only `scrunch_gs_run`, so the
  libraries Ghostscript bundles (its libjpeg, zlib and others) never clash with the engine's.
  That object is part of the engine, which only the decoder helper links;
  `scripts/check-engine-isolation.sh` checks that `scrunch_gs_run` is in the helper and nowhere
  else.
- **License.** Ghostscript and jbig2dec are AGPL-3.0-or-later; Ghostscript's fonts are AGPL with
  an exception for documents that embed them. The libraries it bundles and links are FreeType
  (FreeType License), OpenJPEG (BSD-2-Clause), Little CMS (MIT), the IJG's libjpeg (IJG), zlib
  (Zlib) and Brotli (MIT); its Adobe CMaps are BSD-3-Clause and its Droid Sans Fallback font is
  Apache-2.0. All are compatible with GPL-3.0, and the AGPL parts combine with Scrunch as the
  2026-12-05 amendment says. As Ghostscript is "or later", it adds no new version lock.
- **License check.** cargo deny does not see a submodule. `scripts/acknowledgements.sh` checks
  Ghostscript's license notice and its AGPL text, fails when the pinned source says otherwise or
  when the JPEG XR folder would be built, and lists every part above with its license text in
  `ACKNOWLEDGEMENTS.md`.
- **Source.** Ghostscript is not on crates.io, and the source archive GitHub makes for a tag
  leaves submodules out. So `scripts/release.sh` attaches `ghostpdl-<commit>-source.tar.gz`, the
  pinned submodule's source, to each draft release, and the release notes name it: with the
  tagged repository and the crate versions of its `Cargo.lock`, that is the complete corresponding
  source the GPL and the AGPL ask for (GPLv3 section 6(d)).
- **Sandbox.** The helper keeps the App Sandbox as its only entitlement: no file access, no
  network. The app opens the PDF and an empty output file and sends their file handles over XPC
  (`PDFRequest`); no PDF bytes cross XPC. Ghostscript opens files only through its file system
  callouts (`gsapi_add_fs`): the shim maps the two names on its command line to the two
  descriptors and refuses every other file. Its scratch files go to the helper's own temporary
  folder, in its container. It always runs with `-dSAFER`, and stops at an error it would
  otherwise work around (`-dPDFSTOPONERROR`), so a damaged file stays as it is.
- **Presets.** pdfwrite writes text, vectors and fonts as they are: nothing is rasterized, and
  pages are never turned. Lossless changes no image: none is downsampled, a JPEG is copied as it
  is, and every other image is Flate. Balanced downsamples color and gray images above 225 dpi to
  150 dpi and monochrome ones above 450 dpi to 300 dpi, and encodes photos as JPEG at a QFactor of
  0.4; Smallest uses 100 and 200 dpi and a QFactor of 0.76 with chroma subsampling. A JPEG that
  is not downsampled is copied as it is. There is no SSIMULACRA2 search for a PDF, and a result
  that is not smaller is never kept. On a two-page scan at 300 dpi (`scanned.pdf`, 597 KB),
  Balanced gives 300 KB and Smallest 144 KB; Lossless leaves it as it is.
- **Metadata.** pdfwrite keeps only the title, author, subject, keywords and creator of the document
  information and writes its own XMP from them, so a location elsewhere in either goes. With "Keep
  other metadata" off, the engine sets those five to empty strings after the input (a `/DOCINFO
  pdfmark`) and writes no XMP (`-dOmitXMP`); the producer is always Ghostscript. pdfwrite always
  writes a `%%Invocation:` comment with its arguments, the engine's own (the file names are fixed,
  never the user's): Ghostscript 10.08 has no option to leave it out. A JPEG it copies keeps its own
  metadata: the engine blanks what the policy removes where it is (the same blanking an HDR JPEG
  gets), so the file's offsets hold. With Remove location on, a JPEG 2000 image is written again
  rather than copied. Ghostscript keeps a document's attachments (embedded files) as they are,
  and an attached photo can hold a location that nothing here reads. So with Remove location on,
  a PDF with an attachment (the name `/EmbeddedFile` or `/FileAttachment` in its bytes, or in
  the inflated data of its object streams, where Ghostscript reads objects too) is left as it is,
  with its own outcome that says why (below): no attachment is dropped without the user knowing,
  and none keeps a location. An object stream the test cannot check (a filter other than Flate
  alone, data that does not inflate or passes a size cap, or a dictionary the test cannot read,
  such as one hidden in a string or in another stream's data) counts as an attachment, so with
  Remove location on the PDF stays as it is. A stream whose `/Type` is a reference is checked as
  an object stream. With Remove location off, attachments are kept.
- **Accepted limit (maintainer decision, #134, 2026-12-14).** With "Keep other metadata" on, a
  PDF keeps only the title, author, subject, keywords and creator of its document information.
  Its own XMP and any other (custom) document information key are dropped: pdfwrite does not
  copy them (it writes new XMP from those five), and Scrunch does not add them back.
- **Attachments say why (maintainer decision, #134, 2026-12-14).** The rule above stays: with
  Remove location on, a PDF with an attachment is left as it is. But the result does not say
  "Already optimal": it says "Has attachments; turn off Remove location to shrink"
  (`UnchangedReason.hasAttachment`, from the engine's `PdfOutcome::HasAttachment`).
- **Fuzzing.** `engine/fuzz/fuzz_targets/pdf_input.rs` feeds input behind a PDF header to the
  engine's PDF path; in fuzz builds Ghostscript itself is built with the fuzzer's coverage and
  AddressSanitizer. `scripts/fuzz.sh` runs it after `gif_input`, and the Rust tests replay its
  corpus.
- **Not in this change.** A PDF copied to the clipboard is left as it is. Signed PDFs (#135) and
  Fit under for PDFs (#136) have their own issues.

## Amendment (2026-12-16): gifski for video to GIF (#126)

- gifski 1.34.0 (AGPL-3.0-or-later), a crates.io dependency of the engine with no default
  features, encodes the frames of a video converted to a GIF. It combines with Scrunch as the
  2026-12-05 amendment says, and as it is "or later", it adds no version lock. `deny.toml`
  already allowed `AGPL-3.0-or-later`; `scripts/acknowledgements/about.toml` now accepts it too,
  and `ACKNOWLEDGEMENTS.md` lists gifski with the AGPL text. Its source is on crates.io at the
  version `Cargo.lock` names, as for the other crates.
