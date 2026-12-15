# Scrunch

A macOS image optimizer.

## Install

Needs macOS 26 on Apple silicon.

```sh
brew trust pedrosousa13/tap        # Homebrew 7 loads casks only from trusted taps
brew install --cask pedrosousa13/tap/scrunch
```

Or download `Scrunch-<version>.dmg` from [Releases](https://github.com/pedrosousa13/scrunch/releases). Builds are signed with a Developer ID and notarized.

Scrunch can update itself with [Sparkle](https://sparkle-project.org). Update checks are off until you turn them on: Scrunch asks once at first launch, and Settings > Advanced changes it. "Check for Updates…" in the menu checks once. Every update is signed with an EdDSA key. Checking for updates is the only network traffic Scrunch makes.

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

Bump `MARKETING_VERSION` in `app/project.yml`, commit and push, then run:

```sh
scripts/release.sh 0.1.0
```

It builds the Release app, signs it and its decoder helper with the Developer ID Application
certificate in the login keychain, notarizes and staples it, then does the same for
`Scrunch-0.1.0.dmg`, and checks both with `spctl` and `stapler validate`. It needs the notarytool
keychain profile `scrunch-notary`. Outputs go to `release` under the build root,
`~/Library/Developer/Xcode/DerivedData/scrunch-<checkout>-<hash>` (`scripts/build-dir.sh`).

It then signs the DMG with the Sparkle EdDSA key in the login keychain (account `barista`) and
writes `release/appcast.xml` under the build root, with the signature of the DMG and a signature of
the feed itself. Before it builds, it checks that `SPARKLE_PUBLIC_ED_KEY` in `app/project.yml` is
set; after the build, it checks that the key in the keychain matches it.

It then creates a draft GitHub release `v0.1.0` with the DMG and opens a PR on
`pedrosousa13/homebrew-tap` with `Casks/scrunch.rb`. The cask says `auto_updates true`, because
Sparkle updates the app. Nothing is published: the maintainer publishes the draft release, then
merges the cask PR. Publishing the release deploys its `appcast.xml` to
https://scrunch.pedrosousa.me/appcast.xml (`.github/workflows/appcast.yml`), and installed copies
with update checks on then see the new version.

Scrunch shares its Sparkle key with the maintainer's barista app. The private key stays in the login
keychain under account `barista`; `SPARKLE_PUBLIC_ED_KEY` holds its public half, which
`generate_keys --account barista -p` prints (after any app build, Sparkle's tools are in
`DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin` under the build root).
`scripts/release.sh` names that account once (`sparkle_account`) and passes it to
`scripts/release/sparkle.sh`, through which every Sparkle call in the release goes. The offline
backup, a lost or leaked key, and the cost of the shared key are in
[docs/security/sparkle-key.md](docs/security/sparkle-key.md).

`scripts/release.sh 0.1.0 --local` stops after the verified DMG, with no draft release and no PR.

If the draft release is created but the cask PR fails, the script says how to recover: open the PR
by hand (from the pushed `scrunch-0.1.0` branch on the tap, or from `release/scrunch.rb` under the
build root), or delete that branch with `gh api -X DELETE
repos/pedrosousa13/homebrew-tap/git/refs/heads/scrunch-0.1.0` if it was pushed, delete the draft
with `gh release delete v0.1.0 --yes`, and run it again.
