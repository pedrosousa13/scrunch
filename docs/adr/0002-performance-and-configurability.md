# 0002: Performance budgets, configurability and privacy

Status: accepted (2026-11-28)

## Context

Scrunch runs all day in the menu bar and changes what the user pastes. A slow result breaks the paste, and a busy idle loop drains the battery. Users also want different results: some want the smallest file, some want lossless output, and some apps need their own rule. These rules apply to every feature, so each brief must follow them.

## Decision

### Performance budgets

The reference fixture is `engine/tests/fixtures/screenshot.png`: a 2880 × 1800 (Retina 1440 × 900) screenshot, 2.4 MB, RGBA. The budgets are for a release build on Apple Silicon.

- **150 ms to first result, 1 s to final result (#28).** A clipboard optimization of a PNG runs in two tiers; a JPEG has no fast tier and gets only the final result. A fast lossless result is on the clipboard within 150 ms of the copy. The final result of the preset's search is on the clipboard within 1 s. If nothing fast is smaller, the original stays until the final result is ready. The final result replaces the first one only when it is smaller and the clipboard did not change after the first write.
- **Idle uses about 0% CPU.** The clipboard check compares only the pasteboard change count, every 300 ms. It reads nothing else unless the count changed.
- **No engine work or pasteboard I/O on the main thread.** The one exception is a paste that asks for a promised format (#7). That paste waits at most 300 ms, then gets the best result already made, or the original.
- **Each feature brief states its own budget.** A brief without a budget is not ready for an agent.
- **The benchmark reports speed.** The #11 benchmark reports time, together with size and SSIMULACRA2 score.

### Configurability

- Every behavior has a sensible default and is a setting.
- Settings show a few presets first. Everything else is in the Advanced pane.
- Agents never hard-code a policy that a user could want to change. Examples are quality targets, formats, per-app rules, history limits and time budgets. Put the value behind a setting with a default.

### Privacy

The maintainer rule (2026-11-28) is "no user info ever".

- Scrunch collects no user information. It has no accounts, telemetry, analytics, crash reporting or identifiers.
- Nothing leaves the Mac. Today the app makes no network traffic at all.
- Sparkle update checks (#19, not built yet) will be the only exception. They will be opt-in and will send no user data.
- Local data (settings, statistics, history) stays in the sandbox container.
- Local data never records source apps, file names, paths or image contents, except what Restore needs.

## Consequences

- The 150 ms tier uses a fast lossless step only. The SSIMULACRA2 search runs in the 1 s tier, in the decoder helper.
- The Advanced pane gets long. The presets must cover what most users need, so that most users never open Advanced.
- No crash reports means that bugs come only from users who report them.
