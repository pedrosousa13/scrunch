# 0002: Performance budgets, configurability and privacy

Status: accepted (2026-11-28), amended (2026-11-29): a JPEG gets a fast tier to remove metadata;
amended (2026-11-30): HDR JPEG XMP keeps all but its location, and an Apple gain map JPEG keeps its
maker note; amended (2026-12-01): opt-in Sparkle update checks are built; amended (2026-12-04): the
decoder helper exits after 5 minutes idle; amended (2026-12-04): a backup keeps a bookmark to the
user file it came from; amended (2026-12-05): the final result has no time limit, and the user can
cancel a run; amended (2026-12-05): an HDR JPEG's final result re-encodes its base image and gain
map; amended (2026-12-05): AppKit callbacks that must answer on the main thread may read file URLs
from their pasteboard, and General's switches are not in Advanced; amended (2026-12-05): the
output folder the user chooses is kept as a bookmark; amended (2026-12-06): the watched folders are
kept as bookmarks, the only paths watched folders store; amended (2026-12-09): a settings export
the user starts may carry folder paths; amended (2026-12-09): History stores each result's quality
score; amended (2026-12-10): an image over Maximum size gets no first tier; amended (2026-12-11):
sound output formats and bitrates are fixed, and a sound gets no first tier; amended (2026-12-12):
watched folders, with each folder's preset and output format, are in General; amended
(2026-12-16): Convert to GIF's frame rate, size, quality and length cap are fixed; amended
(2026-12-16): a PDF's Fit under has a hang guard that grows with its size and ladder steps;
amended (2026-12-18): a "Pasted into" app rule re-encodes at paste within the paste wait, with a
warm-up on app activation, and can halve a Retina screenshot in the same budget

## Context

Scrunch runs all day in the menu bar and changes what the user pastes. A slow result breaks the paste, and a busy idle loop drains the battery. Users also want different results: some want the smallest file, some want lossless output, and some apps need their own rule. These rules apply to every feature, so each brief must follow them.

## Decision

### Performance budgets

The reference fixture is `engine/tests/fixtures/screenshot.png`: a 2880 × 1800 (Retina 1440 × 900) screenshot, 2.4 MB, RGBA. The budgets are for a release build on Apple Silicon.

- **150 ms to first result; the final result has no time limit (#28, #172).** A clipboard
  optimization of a PNG runs in two tiers. A JPEG has no fast lossless step, so it gets a fast tier
  only when the **Metadata policy** removes something: the fast tier then removes that metadata and
  changes nothing else, so a final search that fails or is cancelled never leaves the **Location**
  on the clipboard. Removing metadata edits the JPEG's segments and does not decode or encode the
  image, so it fits the 150 ms easily (about 2 ms on the 12 MP photo fixture,
  `engine/tests/benchmark.rs`). A fast lossless result is on the clipboard within 150 ms of the
  copy. The preset's full search then runs to its end, in the decoder helper, however long it takes.
  If nothing fast is smaller, the original stays until the final result is ready. The final result
  replaces the first one only when it is smaller and the clipboard did not change after the first
  write. Copied files and dropped files use the same two tiers.
- **The user can cancel a run (#172).** The Shrinking capsule and the menu have Cancel. The capsule
  and the glyph go back to idle within one frame: the app abandons the request at once, and the
  helper stops its search at its next check. What is on the clipboard stays: the original, or the
  fast result. A new copy still cancels a run.
- **Idle uses about 0% CPU.** The clipboard check compares only the pasteboard change count, every 300 ms. It reads nothing else unless the count changed.
- **No engine work or pasteboard I/O on the main thread.** The one exception is a paste that asks for a promised format (#7). That paste waits at most 300 ms, then gets the best result already made, or the original.
- Amendment (2026-12-05): a second exception is reading **file URLs**, and only file URLs, in
  AppKit callbacks that get a pasteboard on the main thread and that must read it before they
  return. The read is `FileURLPasteboard.fileURLs(on:)`; it reads no image data. The engine work
  and the file writes still run off the main thread. Two kinds of callback do this:
  - The Shrink with Scrunch Service handler (#107). The Service's pasteboard is valid only during
    the callback, and the read is what gives the sandboxed app access to the files.
  - AppKit's drag-destination callbacks (#103, #104). AppKit calls `draggingEntered` and
    `performDragOperation` on the main thread and waits for their answer.
    `performDragOperation` reads the dropped file URLs, which it must hand on before it returns.
    `draggingEntered` reads nothing for the drop zone, and nothing for the menu bar icon when the
    off-main poll of the drag pasteboard already decided whether the drag is eligible. Only when
    no poll saw the drag start (both drop zone triggers off, or the drag reached the icon before
    the poll's next tick) does it read the dragged file URLs, once per entry into the icon, for
    the icon's highlight. Its answer is decided without a read: the windows take drags only of
    file URLs.
- Amendment (2026-12-18): the maintainer decided (#21) that a "Pasted into" **App rule** picks
  the preset a paste into its app is made at. The conversion uses the existing paste budget: the
  helper's 1 s for a conversion, and at most 300 ms of waiting in the paste in total. When the
  rule's bytes are not ready within the wait, or fail, the paste gets what it would get with no
  rule, with no extra wait. A warm-up starts the rule's conversion before the paste: when an app
  with a "Pasted into" rule becomes frontmost while Scrunch's promise is on the clipboard (an
  `NSWorkspace` activation notification, never a poll), one conversion starts, for that app's
  most preferred format at the rule's preset. It is shared and cancelled with the copy's other
  conversions. Idle stays at about 0% CPU. The **Paste target** is used in memory only.
  Halve Retina screenshots (#120) has the same budget: a halved screenshot is resized and encoded
  in the helper's 1 s, a JPEG converted from it in what is left of that second, and the paste
  waits at most 300 ms in total. When the halved image is not ready within the wait, or fails,
  the paste gets the copy-time result at full size, with no extra wait. The warm-up on app
  activation starts the halved conversion too.
  The copy warms the same way for the app frontmost at the copy, which no activation follows
  (#337), for a preset rule as for a halving one: a rule's conversion started only at paste can
  miss the 300 ms wait for a large image. Halving a 3024 × 1964 Retina screenshot at Balanced took
  about 0.75 s for the downscale and encode alone, through the in-process helper, in a Debug build
  on the maintainer's Mac. In the app the halved job takes about 0.9 to 1.5 s, as the helper also
  runs the copy's own conversions.
  Early readers (#337, maintainer decision): a process that reads every clipboard type right after
  Scrunch's first write (a clipboard manager, the iOS Simulator) can get the full-size image. macOS
  keeps those bytes until Scrunch's final write, a few seconds later for a full-display
  screenshot. A paste after that is halved. This is accepted, as for every paste rule.
- **Each feature brief states its own budget.** A brief without a budget is not ready for an agent.
- **The benchmark reports speed.** The #11 benchmark reports time, together with size and SSIMULACRA2 score.
- Amendment (2026-12-05): the maintainer decided (#172): "We don't need a 1 second limit. Take as
  long as you need and let people cancel." This replaces "1 s to final result (#28)". With 1 s in
  all, a 3 MB PNG copied from a browser got little or no time for the full search after the fast
  tier, and saved 13% instead of what the full search finds. Paste-time conversions for promised
  formats (#7) keep their 1 s budget and the 300 ms paste wait.
  A search with no budget keeps no `requestTimeout`; a hang guard fails it after
  `DecoderHelper.searchTimeout` (10 minutes), and the helper exits after `searchWatchdogTimeout`
  (10 minutes and 1 s). The hang guard is a guard against a stuck helper, not a user policy, so
  the rule that agents never hard-code a time budget does not apply to it, and it has no setting.
  The worst case, a 100 MP PNG of noise at Smallest (release engine, M3 Pro, load average 17),
  took 189 s; Balanced 48 s, Lossless 14 s. The guard is about 3 times the worst case. Requests
  with a budget keep `requestTimeout` (5 s) and `watchdogTimeout` (6 s).
- Amendment (2026-12-04): the maintainer decided (#75) that the decoder helper exits after 5 minutes
  with no request (`DecoderHelper.idleTimeout`), to free the 250 to 990 MB it keeps after a run.
  malloc does not return that memory to the OS, and Activity Monitor shows it against Scrunch. The
  first copy after such an exit pays the helper's launch: about 270 ms to the first result on the
  reference fixture (M3 Pro, Debug build), instead of about 140 ms. That copy alone misses the
  150 ms budget; copies within 5 minutes of each other keep a warm helper.
- Amendment (2026-12-05): the maintainer decided (#171) that the final result of an **HDR image**
  JPEG is a real shrink that stays HDR. The base image goes through the JPEG quality search at
  the preset, as an SDR JPEG does; the gain map is re-encoded once at a fixed quality (85,
  measured in `engine/src/hdr.rs`), or rewritten losslessly when that is smaller; the container
  is rebuilt with the new sizes and offsets. Each image keeps its own metadata but what the
  **Metadata policy** removes, under the 2026-11-30 amendments below. A file that cannot be
  split and rebuilt, or that does not get smaller, falls back to the first result's blanking in
  place. The first result does not change. The HDR final search runs in the same final tier as
  any other, with no time limit, and the user can cancel it (#172). Budget: the gain map's
  encode and the rebuild add at most 15% to the final search of the same base image as a plain
  JPEG (`engine/tests/benchmark.rs`), and the split and rebuild alone take under 5 ms on a
  12 MP file (`engine/src/hdr.rs`, `split_and_rebuild_take_under_5_ms_on_12_mp`).
- Amendment (2026-12-10): the maintainer decided (#119) that an image over **Maximum size** gets
  no first tier, only the capped final tier, for copied images, copied files and dropped files
  alike. The final tier resizes it so its longest side is the limit and optimizes it at the
  preset. The reason: no result on the clipboard may exceed the limit, and a fast result keeps the
  original's pixel size, so for 150 ms or more the clipboard would hold an image over the
  limit. The capped image replaces the original even when it is not smaller in bytes. An image
  whose size cannot be read gets no first tier either while a limit is set. An image that the
  engine does not resize (HDR, animated, multi-page or CMYK) gets the full search, with no
  first tier, and keeps its size. This replaces "Copied files and dropped files use the same two
  tiers" above for such images.
- Amendment (2026-12-11): a **sound** (#139), a WAV, AIFF or FLAC file, gets no first tier, for
  copied files, dropped files, Shrink with Scrunch and watched folders alike. As for a GIF (#131,
  ADR-0001's 2026-12-10 amendment), there is no fast step: the conversion to MP3 or AAC is the
  only result, and it is not on the clipboard within 150 ms. Budget: that conversion is the final
  tier, with no time limit, in the decoder helper, and the user can cancel it (#172). It is kept
  only when it is smaller.
- Amendment (2026-12-16): Convert to WebM (#130) has a hang guard that grows with the video,
  because rav1e encodes AV1 slower than a video plays. The app waits
  `DecoderHelper.webmTimeout(for:)`: each frame at 60 fps gets its pixels' share of 400,000
  pixels a second, never less than the video shrink's hour (`videoTimeout`) and never more than
  30 days. A video whose size is not known counts as 4K. The request carries the wait, and the
  helper's watchdog is 1 s past it. Measured on the rig (AMD Ryzen 5 7600, 6 cores and 12
  threads, Linux, release engine, `rav1e_throughput_at_1080p` in `engine/tests/webm.rs`), rav1e
  at the app's speed 6 encodes 2 s of 1080p at 30 fps at 5.8 to 6.3 Mpx/s (about 3 fps) for a
  moving square on gradients, and at 1.2 to 1.3 Mpx/s (0.6 fps) for noise that is new in every
  frame, the worst case, at each of the three presets. The guard's 400,000 pixels a second is
  about 3 times slower than that worst case. The rate first chosen, 2 Mpx/s, was not measured and
  is faster than rav1e encodes noise, so it was not a margin. Apple silicon was not measured: on
  a Mac with slower cores than the rig, the margin is smaller. As for the search's hang guard,
  this is a guard against a stuck helper, not a user policy, and it has no setting.
- Amendment (2026-12-16): a PDF's Fit under (#136) runs Ghostscript once for each step of its
  ladder, up to 11 at Lossless, 6 at Balanced and 4 at Smallest, so it does not share the PDF
  shrink's guard of one run. Budget: no first tier; the ladder runs in the decoder helper with no
  time limit but its hang guard, and Cancel stops it after the step it is in. The app waits
  `DecoderHelper.pdfFitTimeout(bytes:quality:)`: 0.3 s for each megabyte of the PDF for each
  step of the preset's ladder, never less than the PDF shrink's 30 minutes (`pdfTimeout`). The
  app and the helper both work it out from the request's input, and the helper's watchdog is
  1 s past it. Measured on the rig (AMD Ryzen 5 7600, 6 cores and 12 threads, Linux, idle,
  release engine, `fit_ladder_steps_on_a_40_mb_scan` in `engine/src/pdf.rs`) on a 40.9 MB scan
  of 17 pages of 200 dpi gray JPEGs, with a limit no step meets so every step runs: one step
  takes 1.6 to 3.9 s, the slowest Lossless's first step that encodes every JPEG again; the
  whole ladder takes 26.3 s at Lossless, 14.1 s at Balanced and 10.0 s at Smallest, the same on
  two runs, measured when Balanced and Smallest had one step more, at their own resolution.
  The slowest step is about 0.095 s a megabyte, so the guard's 0.3 s is about 3 times
  it. For that scan the guard is the 30 minutes; it passes them from
  about 545 MB at Lossless. Apple silicon was not measured: on a Mac with slower cores than the
  rig, the margin is smaller. As for the other hang guards, this is a guard against a stuck
  helper, not a user policy, and it has no setting. The PDF shrink's own guard (#134), 30
  minutes for one run, has no entry of its own here and no measurement; this amendment does not
  change it.

### Configurability

- Every behavior has a sensible default and is a setting.
- Settings show a few presets first. Everything else is in the Advanced pane.
- Amendment (2026-12-05): the exceptions are the switches in Settings > General, which say
  when and where Scrunch works: Launch at login, Automatic mode, the Optimize Clipboard hotkey,
  Shrink copied image files, Shrink with Scrunch in Finder (#107), Show result capsule, Show in
  menu bar and Show in Dock. Every other behavior is in the Advanced pane.
- Amendment (2026-12-12): Watched folders is also in General. The maintainer
  put the list there (#108), and decided (#144) that each folder's preset and output format popups
  are in its row in that list, not in Advanced. They say what Scrunch does with new files in that
  folder, so they stay beside the folder.
- Agents never hard-code a policy that a user could want to change. Examples are quality targets, formats, per-app rules, history limits and time budgets. Put the value behind a setting with a default.
- Amendment (2026-12-11): the maintainer decided (#139) that a sound's output format and
  bitrate are fixed and have no setting. A WAV becomes an MP3 (LAME VBR, about V2 at Balanced and
  V5 at Smallest), and an AIFF or a FLAC becomes an AAC file in M4A (256 kbps at Balanced,
  160 kbps at Smallest). Settings > Formats does not apply to a sound. The issue's brief puts "a
  bitrate setting" out of scope, and the maintainer confirmed the Lossless rule and these
  bitrates on 2026-12-10. The preset still chooses the bitrate, and at Lossless a sound stays as
  it is. This is an exception to the rule above that agents never hard-code a format.
- Amendment (2026-12-16): the maintainer decided (#126) that Convert to GIF has no settings. Its
  limits are constants: the source frame rate capped at 15 fps, the longest side at most 800 px
  (never upscaled), and gifski's quality 100 at Lossless, 90 at Balanced and 70 at Smallest (a
  Target score gets the quality of the preset whose score it reaches). The capsule offers it only
  for a video of at most 60 s (`DecoderHelper.gifMaximumDuration`), and the helper refuses a
  longer one: every frame of a GIF is held in memory while it is encoded. The capsule's Convert
  menu is the only place it is offered; GIF is not a video output format in Settings > Formats.
  The preset still chooses the quality. This is an exception to the rule above that agents never
  hard-code a policy. Budget: no first tier; the conversion runs in the decoder helper with no
  time limit but the video hang guard, and Cancel stops it at the next frame and leaves no GIF.

### Privacy

The maintainer rule (2026-11-28) is "no user info ever".

- Scrunch collects no user information. It has no accounts, telemetry, analytics, crash reporting or identifiers.
- Nothing leaves the Mac. Today the app makes no network traffic at all.
- Sparkle update checks (#19, not built yet) will be the only exception. They will be opt-in and will send no user data.
- Local data (settings, statistics, history) stays in the sandbox container.
- Local data never records source apps, file names, paths or image contents, except what Restore needs.
- Amendment (2026-11-30): the XMP of an **HDR image** JPEG keeps all but its **Location**, even when **Keep other metadata** is off, because the gain map's own settings are in the XMP. This matches `GLOSSARY.md`.
- Amendment (2026-11-30): for the same reason, the EXIF maker note of an **HDR image** JPEG with an Apple gain map is kept too, because the gain map's headroom is in it (iOS 14 to 17). It holds no **Location**: GPS data is in the GPS IFD, which still goes.
- Amendment (2026-12-04): the maintainer decided (#105) that this is what Restore needs for a
  user file Scrunch writes over (a drop, a watched folder or an output folder): before the write,
  a backup of the file's original bytes and an app-scoped security-scoped bookmark to the file,
  in the sandbox container, each backup in its own folder with mode 0700. History stores only the
  backup's id. The bookmark is never shown and never decoded except to restore. A backup and its
  bookmark are deleted when their History entry is pruned, deleted or cleared; with Keep history
  Off, at the next shrink or when Scrunch quits. A backup's original counts toward Maximum stored.
  The backup also keeps the size and modification date of the file as Scrunch left it, so Restore
  never writes over a file the user changed since. Since #110 it also keeps a SHA-256 hash of the
  file's bytes as Scrunch left it: with "Keep file dates and tags" on, that modification date is
  the user's own, so an edit that keeps the size and the date is found by the hash. Budget: saving
  a backup of a 10 MB file takes under 30 ms, off the main thread; a restore takes under 50 ms.
- Amendment (2026-12-05): the maintainer decided (#109) that Settings > General > Save shrunk
  files can send shrunk files to a folder the user chooses. That folder is a stored path: an
  app-scoped security-scoped bookmark in the settings, never shown except as the folder's name in
  Settings, and deleted when the user goes back to in place. A shrunk file written there gets a
  record like a backup's, with no original bytes: a bookmark to the new file and its size and
  modification date, so Restore deletes it only while it is unchanged. The watched folders of
  #108 are stored paths in the same way. Budget: choosing the destination adds under 5 ms per file.
- Amendment (2026-12-06): the maintainer decided (#108) that the user can choose folders to
  watch, in Settings > General > Watched folders. The bookmarks of the folders the user chose are
  the only paths kept on disk for this feature: each an app-scoped security-scoped bookmark in the
  settings, never shown except as the folder's name in Settings, and deleted when the user removes
  the folder. The names of the files in a watched folder are never stored: Scrunch keeps them in
  memory only while it watches, to tell a new file from one that was there. A watched file it
  shrinks gets a backup and History entry like a drop's (#105). Budget: idle stays at about 0% CPU,
  with a dispatch source on each folder and no polling of its contents; a new file starts within
  2 s once its size has not changed for 1 s, then gets the usual 150 ms and final tiers.
- Amendment (2026-12-09): the maintainer decided (#148) that Export Settings… may write the
  output folder and the watched folders as plain paths into the file the user saves. Only the
  user starts it, and only to a file the user picks. The file holds no bookmarks, and a bookmark
  read from such a file is never used. On import, Scrunch asks for each folder that exists through
  an open panel and skips the rest, so access is always granted again on that Mac. History,
  backups, statistics, onboarding and update-check state are never exported.
- Amendment (2026-12-09): the maintainer decided (#153) that History stores each result's quality
  score, the engine's SSIMULACRA2 score of the result against the original, for Compare's line.
  It is one number about how much the pixels changed, not image contents, so the rule above
  still holds. A result the engine reports no score for stores none.
- Amendment (2026-12-01): Sparkle update checks are built (#4). They are off until the user turns them on (asked once at first launch, changeable in Settings > Advanced) or picks "Check for Updates…". The app has no network entitlement: Sparkle's sandboxed downloader service makes the request, with system profiling off. This replaces "Today the app makes no network traffic at all" and "not built yet" above: the update check is the only network traffic.

## Consequences

- The 150 ms tier uses a fast lossless step only: for a JPEG, only the removal of metadata. The
  SSIMULACRA2 search runs in the final tier, in the decoder helper, with no time limit (#172). A
  large image can take minutes; the user can cancel it.
- The Advanced pane gets long. The presets must cover what most users need, so that most users never open Advanced.
- No crash reports means that bugs come only from users who report them.
