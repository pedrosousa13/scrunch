# 0003: Scrunch is GPL-3.0-or-later

Status: accepted (2026-11-28), amended (2026-12-01): Sparkle is built; amended (2026-12-05): AGPL
dependencies are allowed.
Supersedes the license section of [ADR-0001](0001-engine-and-ui-stack.md).

## Context

ADR-0001 made Scrunch MIT/Apache-2.0 so that it could stay closed source or go to the Mac App Store later. That rule kept the best compressors out of Scrunch. libimagequant (PNG), gifski (GIF) and Ghostscript (PDF) are GPL-3.0 or AGPL-3.0, and LAME (MP3) is LGPL. Scrunch competes on output size and quality, so these encoders matter more than a closed-source option.

## Decision

Scrunch is licensed under GPL-3.0-or-later. The full text is in [`LICENSE`](../../LICENSE) at the repository root, and every crate has `license = "GPL-3.0-or-later"`. The workspace `Cargo.toml` sets it for its members, and `engine/fuzz/Cargo.toml` sets it for the fuzz crate.

- Scrunch can use any dependency with a license that is compatible with GPL-3.0: permissive licenses, MPL-2.0, LGPL, GPL-3.0 and AGPL-3.0. `deny.toml` holds the exact list.
- Licenses that GPL-3.0 cannot combine with stay out. Examples are GPL-2.0-only, proprietary licenses, and crates with no license or an unknown license. `cargo deny check licenses` enforces this in `scripts/test.sh`.
- Scrunch can still be sold. The GPL allows a fee for copies, and the source code stays available to each customer under the GPL.
- No code is copied from Competitor A or Competitor B. Both are GPL-3.0, so a copy would be legal, but the maintainer rule stays: Scrunch is our own code.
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
