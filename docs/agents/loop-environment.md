# Loop environment

Facts about this repo and machine that a Loop Session needs and cannot find in the code.
Read this file at Session start.

## Repository

- **Two repos.** `pedrosousa13/scrunch` is public. It holds history rewritten on 2026-12-01
  with the noreply author email, and issues from #1 on. `pedrosousa13/scrunch-archive` is
  private. It holds the original history, every PR up to #70, and the closed issues. In
  commit messages before 2026-12-01, `#N` means `pedrosousa13/scrunch-archive#N`.
- **Author email.** Commit as `4235827+pedrosousa13@users.noreply.github.com`. The repo-local
  `user.email` is set to it; keep it that way in every clone and worktree. A squash merge
  authored by `me@pedrosousa.me` is accepted (#28), so `--author-email` on `gh pr merge` is
  optional.
- **Remotes.** `origin` is HTTPS with the `gh` credential helper. Fetch and push with plain
  `git fetch origin` and `git push -u origin HEAD`. SSH to GitHub fails on this machine.
- **Merging.** `main` requires the CI check `test` (`.github/workflows/ci.yml`, runs on pull
  requests). Merge with auto-merge and wait for green. Branches are deleted on merge. Trust
  a merge only when GitHub shows it:
  - Never redirect a merge command's output to `/dev/null`. A silent failure once left the
    loop waiting 90 minutes for an auto-merge that was never on.
  - After turning on auto-merge, confirm it:
    `gh pr view <n> -R pedrosousa13/scrunch --json autoMergeRequest` must be non-null.
  - Before mirroring completion, confirm the merge:
    `gh pr view <n> -R pedrosousa13/scrunch --json state,mergeCommit` must show `MERGED` and
    a merge commit. A tool's "merged" answer is a hint, not proof: T3's `watch_pull_request`
    said "already merged" for open PRs #34 and #39.
  - `gh event listen` returned 403 on 2026-12-02 ("Event subscriptions are not enabled for
    this account"). To wait for a PR's required check, run `scripts/wait-for-ci.sh <branch>`
    in the background, then confirm with `gh pr view`. Do not pick the run with
    `gh run list --branch <branch> --limit 1`: right after a push or `gh pr update-branch`,
    GitHub has not made the new run yet, so it returns the previous head's run (#58).
- **Closing issues.** `Closes #N` in a PR body closes the issue on merge. Remove `in-progress`
  in its own `gh issue edit` call; it is skipped when chained after a failed `gh issue close`.

## Temp files

- **Temp files go only in the session scratchpad.** Delete them by exact name. Never delete
  with a glob outside the scratchpad: other sessions on this machine keep files in `/tmp`,
  `/private/tmp` and `$TMPDIR`, and a glob delete there once removed 22 of their files (#35).
  The hook `.claude/hooks/block-tmp-glob-rm.sh` (wired in `.claude/settings.json`) blocks
  such a command.

## Checks under load

Other sessions on this machine keep the load average high, and tests that depend on the
machine's speed fail under load. `scripts/test.sh` keeps them apart (#6):

- A test that depends on a budget or timeout runs only in the last step, Timing: one that
  asserts on elapsed time, and one that needs the machine to finish work within a fixed budget,
  timeout, watchdog or wait (a search that must find a smaller image in its 1 s budget, a
  request that must end before its timeout). The main runs check only behaviour that does not
  depend on speed. A test that can drop the dependency stays in the main run instead: give it
  a `TestClock` that stands still, or wait until the work is ready. Timing waits until the
  1-minute load average is below 10 (`SCRUNCH_TIMING_MAX_LOAD`), for up to 10 minutes, and
  runs a failed group once more. If a group fails both times, Timing reads the load again: at
  or above the threshold, the machine got busy during the run (#37). An unreadable load counts
  as busy.
- A Rust timing test is `#[ignore = "timing"]` and its name starts with `timing_`; no other
  test has `timing_` in its name. `scripts/check-timing-tests.sh` enforces this. Timing runs
  `cargo test --locked --workspace --all-targets --no-fail-fast -- --ignored timing_`: every
  timing test in every target, and never a benchmark.
- A Swift timing test lives in a suite whose name ends in `TimingTests`, in the package or the
  integration target. The main runs skip those suites by name; Timing runs only them. Split a
  test that also checks behaviour: the behaviour half stays in a main suite. Declare an
  integration timing suite as `@Suite struct <Name>TimingTests` at the start of a line:
  `scripts/test.sh` finds those suites by that pattern, and `scripts/check-timing-tests.sh`
  fails on any other declaration.
- Every step runs, even after one fails; the summary at the end lists each step's result.
  `BUSY  Timing: skipped: machine busy (load N)` means the load stayed high, and
  `BUSY  Timing: skipped: machine busy during the run (load N)` means a group failed twice and
  the load was high after it. The exit status is non-zero, but it is not a test failure. Re-run
  Timing later; it is not a Park. `Timing: failed` means a group failed twice at a low load.
- `SCRUNCH_SKIP_TIMING=1` skips Timing: it reports `skipped (CI)` and does not fail.
- **Line width.** Comment and doc lines that a branch adds are at most 100 characters (#56).
  `scripts/check-line-width.sh [<base-ref>]` checks the lines added since the merge-base with
  `origin/main` (or `<base-ref>`): comment lines (`//`, `///`, `//!`, `#`) in `.swift`, `.rs`
  and `.sh` files, and every line in `.md` files. Code lines are not checked. A line that is
  mostly a URL (URLs make up at least half of it), a Markdown table row and a line in a fenced
  code block are exempt. Each failure is printed as `file:line (N chars)`. With no merge-base,
  or on `main` itself, it passes. `scripts/typecheck.sh` runs it.
- **Rust doc links.** `scripts/typecheck.sh` fails on a broken or ambiguous Rust doc link (#59).
- **Competitor names.** The check that no tracked file names a competing product (#89) is
  not in the repository (#331). It lives at `scripts/local/check-competitor-names.sh`, which is
  untracked and gitignored, with its test `scripts/local/test-check-competitor-names.sh` beside
  it. It exempts only `website/compare.html`, the site comparison page. The local Landing gate
  runs it when the file exists and skips it when it does not:

  ```sh
  if [ -x scripts/local/check-competitor-names.sh ]; then scripts/local/check-competitor-names.sh; fi
  ```

  `scripts/typecheck.sh`, `scripts/test.sh` and CI do not run it.
- **CI** runs only some of the checks that need no build, in the required `test` job on Linux
  (#284): `cargo fmt`, the line width, pinned actions and fuzz lockfile checks,
  and the `cargo deny` license, advisory, ban and source checks. The full `scripts/typecheck.sh`
  and `scripts/test.sh` run only in the Landing gate. In CI, `origin/main` is set to the first
  parent of the PR's merge commit, which is the base the width check diffs against.
- Implementer checks: see "Implementer brief" below.
- `scripts/typecheck.sh`, `scripts/test.sh` and `scripts/release.sh` all rebuild
  `app/Frameworks` through `scripts/build-engine.sh`, which takes the lock
  `.engine.lock` in the build root (#8). They can run at once in the same checkout: a second
  run prints `Waiting for PID N`, then reuses the build the first one finished. A lock left by
  a killed run is taken over. A wait longer than 30 minutes fails and names the PID that holds
  the lock.

## Build output

- **Builds go outside the checkout (#195).** Every script that builds sources
  `scripts/build-dir.sh`, which sets the build root `$SCRUNCH_BUILD_ROOT` to
  `~/Library/Developer/Xcode/DerivedData/scrunch-<checkout>-<hash>`. The
  folder name and the hash of the checkout's path keep it the same for one checkout and
  different for two, so worktrees that build at once do not collide. Microsoft Defender skips
  that folder; a multi-GB `build/` or `target/` inside a worktree, scanned while several
  worktrees built, panicked the Mac twice. Set `SCRUNCH_BUILD_ROOT` to use another folder.
- **What is in the root:** `DerivedData` (the Debug app, at
  `DerivedData/Build/Products/Debug/Scrunch.app`; `scripts/test.sh` prints its path at the
  end), `DerivedDataTests`, the `*.xcresult` bundles, `target` (`CARGO_TARGET_DIR`), `release`,
  `SourcePackages`, `fuzz` (the fuzz build) and the engine build lock, and `swiftpm`, the
  Swift package build: the scripts pass `--scratch-path "$SCRUNCH_BUILD_ROOT/swiftpm"` to
  `swift build` and `swift test`, so no `app/.build` appears. Pass it to a targeted
  `swift test` too. The fuzz corpus stays in the checkout, in `engine/fuzz/local-corpus`.
- **Cleaning.** `scripts/clean-build.sh` deletes this checkout's root. At an issue boundary, run
  `git fetch --prune origin`, then `scripts/clean-build.sh --merged`: it deletes the roots of
  checkouts that no longer exist or whose branch is merged (it was pushed and is an ancestor of
  `origin/main`, or its upstream branch is gone and `origin/main` has all its changes). A branch
  whose upstream is gone but which has a change not on `origin/main` keeps its root. The script
  deletes only a `scrunch-*` folder directly in the DerivedData folder with a `.checkout`
  marker; it refuses any other path.

## Implementer brief

The orchestrator fills in this template for each issue and sends it to the implementer. Copy
it as it is and fill in the slots in `<>`. Do not write a brief from scratch: a hand-written
brief once told 12 of 14 implementers to run `scripts/test.sh`, and each issue paid for the
full suite twice (#55).

```
You are the implementer for issue #<n> on pedrosousa13/scrunch. Work in <worktree path> on
the branch `<branch>`, which is already checked out.

Read the issue first: `gh issue view <n> -R pedrosousa13/scrunch --json title,body,comments`.

Agreed seams: <the seams agreed for this issue, and the tests that go through them>.

Checks: run `scripts/typecheck.sh`, plus targeted `swift test --filter <suite>` or
`cargo test <name>` runs for the code you changed. Never run `scripts/test.sh`: the Landing
gate (the review-gated step before the PR merges) runs the full suite once. Do not wait for
the load average to drop.

Commit to the branch as the author email under "Author email" above. Each commit message
references #<n>. Do not push, do not write to the tracker (no comments, labels or state
changes), and do not ask the maintainer anything.

Return a short report: what changed, and the output of each check you ran.
```

## Releases

`scripts/release.sh` reads the Developer ID identity and the `scrunch-notary` notarytool
profile from the login keychain. The Bash sandbox hides the keychain, so run it outside the
sandbox. It signs updates with the Sparkle key under keychain account `barista`, shared with
the maintainer's barista app; never run `generate_keys` without `-p`, and never export the
key. Backup, loss and rotation: `docs/security/sparkle-key.md`. A full run takes about 15
minutes, mostly notarization.

The appcast (Sparkle's update feed) is served at `https://scrunch.pedrosousa.me/appcast.xml`
from the Cloudflare Pages project `scrunch`. `release.sh` attaches the signed `appcast.xml` to
the draft release next to the DMG. Publishing the draft runs `.github/workflows/appcast.yml`:
it downloads that asset, checks it with `scripts/release/check-appcast.sh` (well-formed XML,
every enclosure has a `sparkle:edSignature`), and deploys it with a pinned wrangler and a
`_headers` file that serves it as `application/xml`. It needs the repo secrets
`CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID`. To redeploy a release's appcast, run the
workflow by hand: `gh workflow run appcast.yml -R pedrosousa13/scrunch -f tag=v<version>`.
On publish it deploys only the latest release, so an older one cannot take the feed back. Each
deploy replaces the whole Pages site with `website/` (the site, #69) plus `appcast.xml`, so a
push to `main` that changes `website/` also runs it, with the latest release's appcast. It
deploys with `--branch main`, so the project's production branch must be `main`.

## Loop decisions

- **Review cap (maintainer, 2026-11-30).** A finding "still open after round 2" means one
  the loop cannot fix. Fix round-2 findings, re-run tests and typecheck, and land with no
  third review. Park only on a finding the loop cannot fix.
- **Push notifications** are not available in this harness. A Ping is the tracker comment
  plus the deadline timer.
