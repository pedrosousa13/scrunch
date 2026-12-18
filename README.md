# Scrunch

Scrunch is a free menu bar app for Mac that makes files smaller. It shrinks images, screen
recordings and videos, GIFs, PDFs and sounds when you copy them, drop them on its icon or send them
from Finder. In a watched folder, it shrinks new images, PDFs, sounds and MOV screen recordings.
Everything happens on your Mac.

<!-- Demo image goes here. -->

## What it does

- **Images.** PNG, JPEG, HEIC and AVIF on the clipboard. As files, also WebP, TIFF and GIF,
  animated or not. A JPEG or PNG with HDR stays HDR. Screenshots shrink in place when you watch
  the folder they are saved in. From the result you can make an image smaller in pixels, fit it
  under 1, 8, 10 or 25 MB, crop it to 16:9, 4:3, 1:1 or 9:16, or convert it to WebP, AVIF, JPEG
  or PNG.
- **Screen recordings and videos.** MP4 and MOV files, copied or dropped. Screen recordings (MOV)
  shrink in place when you watch the folder they are saved in. From the result you can make a
  video smaller in pixels, crop it, convert it to a GIF or to WebM with AV1, or remove its audio.
- **PDFs.** Shrunk with Ghostscript. A signed PDF is left as it is. When you drop a signed PDF on
  its own, the result offers Shrink anyway.
- **Sounds.** WAV becomes MP3. AIFF and FLAC become AAC.

Ways in: copy (automatic, or ⌃⇧C), drop on the menu bar icon or the drop zone, Shrink with
Scrunch in Finder (⌘⇧J), watched folders, the `scrunch` command, Shortcuts and a local MCP
server.

## Install

Needs macOS 26 on Apple silicon. Scrunch is built with the macOS 26 interface, Liquid Glass.

```sh
brew trust pedrosousa13/tap        # Homebrew 7 loads casks only from trusted taps
brew install --cask pedrosousa13/tap/scrunch
```

Or download `Scrunch-<version>.dmg` from the
[latest release](https://github.com/pedrosousa13/scrunch/releases/latest). Builds are signed with
a Developer ID and notarized.

Scrunch can update itself with [Sparkle](https://sparkle-project.org). Update checks are off until
you turn them on: Scrunch asks once at first launch, and Settings > Advanced changes it. "Check for
Updates…" in the menu checks once. Every update is signed with an EdDSA key. Checking for updates
is the only network traffic Scrunch makes.

## Privacy and permissions

- **No network.** No account, analytics or crash reports. The only network traffic is the update
  check, and only after you turn it on.
- **One prompt.** macOS asks whether Scrunch may read the clipboard. Choose Always Allow, or macOS
  asks each time you copy.
- **No other permissions.** Scrunch does not ask for Accessibility or Full Disk Access. It runs in
  the App Sandbox.
- **Sandboxed decoder.** Files are decoded in a separate sandboxed helper with no network access.

## What it never touches

- Passwords and other clipboard items that the source app marks as private, as temporary or as
  generated automatically.
- A clipboard with more than one item, unless every item is a copied file.
- The text and other data on the clipboard next to an image. Scrunch replaces only the image.
- The file you copied in Finder. Scrunch puts a smaller copy on the clipboard and leaves the file
  as it is. Turn this off with "Shrink copied image files" in Settings.

## Lossy by default

The default preset is Balanced. It looks nearly the same, but it is not the same pixel for pixel.
To go back:

- **Undo** in the result capsule puts the original back.
- **Restore Original** in the menu, in Recent and in History brings back an original. A file shrunk
  in place keeps a backup of its original.
- **Lossless** is a preset that keeps every pixel. Pick it in Settings.

## How it's built

AI coding agents write Scrunch's code, directed by the maintainer. This is how a change is
made today:

- **An issue first.** Each feature and fix starts as a GitHub issue with a written brief: what
  happens now, what should happen and how to check it. See the
  [closed issues](https://github.com/pedrosousa13/scrunch/issues?q=is%3Aissue+is%3Aclosed) (168
  as of 2026-12-18).
- **Tests first.** When a change has behaviour to test, it gets a test that fails without it,
  then the code makes the test pass.
- **Checks before merge.** Before a change merges, the full test suite and the typecheck run, and
  two AI review agents read it: one against the coding standards, one against the issue's brief.
  Each pull request's description records the checks and the review results. Some earlier
  changes, mostly from the project's first days, went through fewer checks. See the
  [merged pull requests](https://github.com/pedrosousa13/scrunch/pulls?q=is%3Apr+is%3Amerged)
  (152 as of 2026-12-18).
- **Security sweeps.** Milestones that add new kinds of input get an OWASP Top 10 security sweep;
  four so far. Its findings become issues. See [docs/security](docs/security/).
- **Fuzzing.** The decoders for images, GIFs, sounds and PDFs are fuzzed with cargo-fuzz:
  [scripts/fuzz.sh](scripts/fuzz.sh). The test suite replays the saved inputs.
- **Decisions on record.** Architecture decisions are in [docs/adr](docs/adr/).

The maintainer writes about the process in [Factory](https://pedrosousa.me/work/factory/) and
[Scrunch](https://pedrosousa.me/work/scrunch/).

## AI agents (MCP)

`scrunch mcp` is a local [MCP](https://modelcontextprotocol.io) server for AI agents. It talks only
over its standard input and output and opens no network connection. Its tools are `shrink`,
`convert` and `resize`, which take file paths and return the new files' paths and sizes, and
`get_settings`, which is read only.

To use it, turn on "Allow the scrunch command" and "Allow AI agents (MCP)" in Scrunch's Settings >
Advanced. Both are off by default. While "Allow AI agents (MCP)" is off, each tool call returns an
error. Scrunch must be running.

Then add the server to your MCP client. For example, in a client that reads an `mcpServers` JSON
file, such as Claude Desktop or Cursor:

```json
{
  "mcpServers": {
    "scrunch": {
      "command": "/Applications/Scrunch.app/Contents/Helpers/scrunch",
      "args": ["mcp"]
    }
  }
}
```

With Homebrew, `scrunch` is on the PATH, and `"command": "scrunch"` also works in a client that
searches the PATH. In Claude Code: `claude mcp add scrunch -- scrunch mcp`.

## URL actions

Other apps and scripts can open these URLs to control Scrunch, for example
`open scrunch://pause` in Terminal. Each one does what the same menu command does, with no prompt:

| URL | Does |
| --- | --- |
| `scrunch://shrink-clipboard` | Shrinks the image on the clipboard, as Optimize Clipboard does. Undo is in the result capsule. |
| `scrunch://pause` | Pauses automatic mode. |
| `scrunch://resume` | Resumes automatic mode. |
| `scrunch://settings` | Opens Settings. |

A URL cannot name a file: Scrunch ignores, and logs, a URL with a path, a query or an action it
does not know.

## Other apps

An app or tool that shrinks files sends them to Scrunch through its local interface, the XPC
interface the `scrunch` command uses: see [Shrink files from another app](docs/local-interface.md).

## Benchmarks

[2026-11-28: Scrunch, competitor A and competitor B](docs/benchmarks/2026-11-28.md) on the three
engine fixtures, scored with one SSIMULACRA2 implementation. Rerun with `scripts/bench.sh` (see
`bench/README.md`).

Headline: Scrunch does not beat the competitors on size where the quality is comparable, and it is
not faster than them without its time budget.

- At default settings Scrunch makes much bigger files, because its Balanced preset kept quality at
  SSIMULACRA2 90 or more when these fixtures were measured (85 after #29, 80 now, #92). On these
  fixtures that meant lossless PNGs (52 to 94% of the input) and an unchanged JPEG, while the
  competitors wrote lossy files at 15 to 75% of the input, scoring 64 to 82. That view is not
  apples-to-apples.
- At about the same quality, Scrunch Smallest ties competitor A's default on the photo PNG, is 9%
  bigger than competitor B's default there, and loses to competitor A on the synthetic screenshot
  (22% bigger at a lower score, with a 1 s budget, the one a paste-target conversion gets).
- At the most aggressive settings, competitors A and B make smaller files at much lower scores. The
  exception is the JPEG, where competitor B ignored `-q` and its file is bigger than Scrunch
  Smallest.
- Losslessly, Scrunch and the one measured competitor are within 0.5% on PNG. On the JPEG, the
  Lossless preset now saves 6% at SSIMULACRA2 100, the same size, to the byte, as that
  competitor's lossless mode ([2026-12-07 rerun](docs/benchmarks/2026-12-07.md)).
- Speed: with a 1 s budget (the one a paste-target conversion gets) Scrunch takes 0.05 to 1.07 s;
  Smallest on the PNGs hits the budget, which cuts the search short. With no budget it is slower
  than both competitors' defaults (1.6 to 3.2 s), except Balanced on the photo PNG.

## Releasing

The release steps are in [docs/releasing.md](docs/releasing.md).

## License

Scrunch is free software under GPL-3.0-or-later ([LICENSE](LICENSE)). Some parts it includes are
under AGPL-3.0: Ghostscript, gifski, zenjpeg and zenwebp. Every part and its license is in
[ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).
