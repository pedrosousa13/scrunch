# Scrunch design note

Follow this note when you build or change any Scrunch UI. It records the approved design from issue #15: mood A1 and icon B1.

- Approved mockups: https://claude.ai/code/artifact/ed08dfd9-34ae-42b8-b945-077d4fceacc1
- Local copy: [`mockups.html`](mockups.html). Open it in a browser. It shows every screen in light and dark.
- Icon sources: [`icon/scrunch-icon-b1.svg`](icon/scrunch-icon-b1.svg) and [`icon/menubar-glyph.svg`](icon/menubar-glyph.svg).

The mockups are HTML approximations. When the mockups and this note differ, this note wins. When this note and Apple's macOS 26 Human Interface Guidelines differ, ask the maintainer.

## Principles (mood A1)

1. **The size numbers are the hero.** The new size is the boldest thing on screen. Everything else is quieter.
2. **Clear glass, minimal chrome.** Use native Liquid Glass and native controls. Add no borders,
   badges or decoration of our own. The one exception is the Beta badge (#80).
3. **One marigold tint, nothing else (#173).** Scrunch's marigold, from the app icon, takes the
   place of the system accent. All other color is semantic.
4. **System motion only.** Use the default SwiftUI and AppKit animations. Do not write custom
   curves, springs or durations, except the capsule times below. The working glyph's fill (#72) is
   not an animation: it is a state, redrawn when the run's elapsed time reaches the next pixel row.
   The drag-over highlight (#104) crossfades at the system's default duration. The drop zone (#104)
   uses the system Liquid Glass transition (`glassEffectTransition(.materialize)` in a
   `GlassEffectContainer`) driven by the system spring (`Animation.smooth`), with no duration of
   our own.
5. **Quiet by default.** Show a result, then go away. Errors say what happened and how to fix it, in one row.

## Privacy rule

Scrunch never collects user information ([ADR-0002](../adr/0002-performance-and-configurability.md)). This rule applies to every screen.

- No accounts, telemetry, analytics, crash reporting or identifiers.
- Nothing leaves the Mac, except update checks that the user turns on.
- History and Recent never show the source app name, window titles, file names, paths, or text
  in images, and never store them on disk, with one exception: the path of a file entry of the
  **scrunch command**, below. An entry has only sizes, formats, preset, time, whether HDR was
  kept or lost (#13), the quality score of its result (#153), a thumbnail and the image data for
  Restore and Compare (#24). In memory only, while Scrunch runs, History also keeps the path of a
  copied image file, so its Restore can put that file back (#79). On disk, an entry records only
  that its source was a copied file, never which one (#88).
- A file entry, from a user file Scrunch wrote over, keeps a backup of the original and a
  bookmark to that file until the entry is pruned, deleted or cleared (#105). The bookmark is
  never shown, and is read only to restore. A file saved in place in another format (#159) also
  keeps its original's file name with the backup, so Restore can put the original back under it;
  the name is never shown either (ADR-0002).
- A file entry of the **scrunch command** (#256) keeps the id of the command's own backup and the
  file's path, the one path History stores on disk: its Restore shows the command
  `scrunch restore '<path>'`, which needs it. The path is shown only there, at the user's Restore.
- Watched folders (#108) keep only the bookmark of each folder the user chose, shown as the
  folder's name in Settings, with its preset and output format (#144). These are the only paths
  stored for the feature. The names of the files in a watched folder are never stored.
- Do not add UI that asks for, shows or exports such data. The one exception is Export
  Settings… (#148, ADR-0002): a file the user saves may carry the output folder and watched
  folders as paths, never bookmarks.

## Materials

- Use native SwiftUI Liquid Glass: `.glassEffect(...)` on custom surfaces, and `GlassEffectContainer` when several glass shapes sit together (the capsule and its buttons, onboarding).
- Menus, the Settings sidebar, toolbars and windows get glass from the system. Do not add glass to them a second time.
- Never fake glass in the app with blur, `.ultraThinMaterial` layers, gradients or inner highlights. The mockup CSS (`backdrop-filter`, `.glass::before` sheen, inset shadows) only approximates real glass. Do not copy it into Swift.
- Content (images in Compare, Recent thumbnails) is not glass. Glass sits on top of content.

## Color

- Use only Scrunch's tint and semantic colors: `.tint`, `.primary`, `.secondary`, `.tertiary`,
  `Color(nsColor: .separatorColor)`, `.controlBackgroundColor` and so on. Do not use
  `Color.accentColor` or the system selection colors: they follow the user's accent.
- The tint is marigold, #FFC531, from the app icon's gradient (#173). It is defined once, in
  `ScrunchTint` (ScrunchCore), and set with `.scrunchTint()` at the root of each window's content:
  the menu panel, Settings, History, Compare, onboarding and the capsule. Views below use `.tint`.
  Do not set it per view or hard-code its values in a view.
- The app's accent color asset (`AccentColor`) holds the same values, for the native controls
  `.tint` does not reach, such as checkboxes. `ScrunchTintTests` checks that the two match.
- #FFC531 is too light for text or thin strokes on a light surface (1.6:1 on white), so each mode
  has its own shade. Every shade meets WCAG AA for text, 4.5:1, on the window, menu glass and
  grouped row surfaces of its mode, and on a light wash of the tint (`ScrunchTintTests`):

  | Mode | Tint | Label on a tint fill |
  |---|---|---|
  | Light | #754C00 | white |
  | Light, Increase Contrast | #5A3B00 | white |
  | Dark | #FFC531 | black |
  | Dark, Increase Contrast | #FFD466 | black |

- Text on a control filled with the tint (the onboarding buttons, the menu selection) uses
  `.labelOnTint`: white on the light shades, black on marigold. White on #FFC531 fails AA.
- The menu bar glyph has no color: it stays a template image.
- Warnings use the system orange (`Color.orange`) with a filled warning symbol, as in "Hotkey unavailable".
- The tint is the only brand color in the UI. The full marigold-to-tangerine gradient (#FFC531 to
  #FF7A1A) lives only in the app icon.
- Light and dark mode must both work. Check every screen in both.

## Type

- Use the system font (SF Pro). Do not bundle fonts. The mockup page headings use other fonts; those are for the review page only.
- Size numbers are bold and use tabular digits: `.monospacedDigit()`. The old size is regular weight in `.secondary`.
- Prefer system text styles. Use the mock size as the target and pick the nearest style.

| Use | Mock size (pt) | Weight |
|---|---|---|
| Menu item, row label, body | 13 | regular |
| Secondary line, row subtitle, Recent time | 11.5 | regular, `.secondary` |
| Menu section header ("Recent") | 11.5 | semibold, `.secondary` |
| Menu status line: new size | 14.5 | bold |
| Capsule: old size / new size | 12.5 / 15 | regular / bold |
| Capsule buttons, Recent Restore and Copy | 12.5 / 12 | medium |
| Settings pane title (toolbar) | 15 | bold |
| Settings group header | 12 | semibold, `.secondary` |
| Settings totals, preset size | 20 / 19 | bold |
| Onboarding title | 21 | bold |
| Onboarding size example | 30 | bold |

## Spacing and shapes

Values come from the mock CSS. 1 CSS px = 1 pt. Use native control sizes; do not resize native controls to match the mock.

| Element | Value |
|---|---|
| Menu | width 292, inner padding 5, corner radius 13 |
| Menu item | min height 24, padding 2 × 10, highlight radius 7 |
| Menu separator | 1 pt, inset 10 left and right, 4 above and below |
| Recent row | thumbnail 34 × 25 (radius 5), gap 10, padding 4; gap 8 before and between buttons |
| Capsule | height 38, full capsule shape, padding 14 leading / 5 trailing, gap 6 |
| Capsule button | height 28, padding 11, capsule shape; the minus button (#116), Fit under (#121), Crop (#118), Convert (#122) and Remove audio (#127) too |
| Capsule panel | 740 × 56, the capsule centered at its top: room for the widest capsule, a downscaled result with "−", Undo, Compare, Fit under, Crop and Convert (about 675) |
| Skipped capsule | height 28, padding 10 leading / 12 trailing, icon 14 |
| HDR lost capsule | as Skipped, with Undo: height 38, padding 10 leading / 5 trailing |
| Shrinking capsule | as Capsule, with Cancel: height 38, padding 14 leading / 5 trailing |
| Windows | corner radius 16 (system default on macOS 26) |
| Settings window | width 640, sidebar 178, sidebar item height 28 |
| Settings toolbar | height 50, pane padding 22 |
| Settings group | corner radius 10, 12 between groups |
| Settings row | padding 9 × 12, gap 14 |
| Group header | 16 above, 6 to its group |
| Quality preset card | 3 columns, gap 8, radius 12, padding 11 |
| Compare window | width 580, image 300 high, image radius 10, margin 12 |
| Onboarding window | 420 × 430 minimum, radius 24, padding 16 / 26 / 22 |
| Onboarding hero icon | 92 |

Settings uses `Form` with `.formStyle(.grouped)`. That gives these groups, radii and row padding by default.

## Screens

### Menu bar menu

Opens from the menu bar glyph. Items, top to bottom: Optimize Clipboard (⌃⇧C), status line,
Cancel Shrinking (only during a run), Pause Automatic Mode (switch), Restore Original (disabled
when there is nothing to restore), totals status line ("12 images optimized, 48 MB saved"),
Recent, History… (⌘Y), Settings… (⌘,), Quit Scrunch (⌘Q).

- **Open.** The status line shows the last result: "Shrunk 2.4 MB → **380 KB** (−84%)".
- **Working (#64, #72).** While a run is in progress, automatic, from the hotkey or from files
  dropped on the icon (#103), the glyph fills from the bottom up, like a progress bar. The fill
  follows the time since the run started over a 1 s scale, not the engine's progress. The
  scale is not a time limit: the full search has none (#172, ADR-0002). The fill stops one pixel
  row short of full while the run lasts past 1 s. When the run ends, is cancelled or skips, the
  glyph goes back to its idle look. It always shows, even
  with the result capsule off, because it is the quiet signal.
  With Reduce Motion, the glyph is half filled for the whole run. The dimmed look stays as it is.
  When the menu bar icon is hidden (#23), there is nothing to fill.
- **Cancel Shrinking (#172).** During a run, an item right after the status line stops it. It
  is the same action as Cancel in the Shrinking capsule. It shows only while a run is in
  progress.
- **Paused.** The glyph is dimmed. The Pause Automatic Mode switch is on. The hotkey still
  works. When at least one folder is in Settings > General > Watched folders (#108), a status line
  right under the switch says "Watched folders paused"; with no watched folder, no line shows.
  Images that come into a watched folder while paused are left alone, also after the user resumes.
- **Hotkey unavailable.** Optimize Clipboard loses its shortcut. A warning row says "Hotkey ⌃⇧C unavailable" and who uses the shortcut: "Another app uses this shortcut.", "macOS uses this shortcut." or "Every app uses this shortcut." The next item is "Choose Another Hotkey…". The glyph stays normal.
- **Clipboard access (#22).** When automatic mode needs "Always Allow", or macOS denies access, use the same warning row form, with a button to the Paste from Other Apps pane.
- **Beta (#80).** While the version is below 1.0, a header row above Optimize Clipboard shows
  "Scrunch" in the section header style with the Beta badge after it. From 1.0 the row goes away.
- **Recent.** The last three results. Each row: thumbnail, "2.4 MB → **380 KB**", "−84%, just now",
  and a Copy button in tint text (#173). Copy puts that result's shrunk image on the clipboard
  again, with Scrunch's marker so it is not shrunk twice: the same action as History's Copy Again.
  VoiceOver reads it as "Copy shrunk image, <entry>". A row for a file Scrunch wrote (a **User
  file** from a drop, Shrink with Scrunch or a watched folder, or a new file in the **Output
  folder**; see GLOSSARY.md) has a Restore button before Copy, in the same tint text (#178).
  Restore does what History's Restore does: it puts the original back from its **Backup**, or
  deletes the new file in the output folder. VoiceOver reads it as "Restore original, <entry>". A
  clipboard result, a copied file's included, has only Copy. Sizes too long for one line beside
  the buttons, as "123.5 MB → 98.8 MB", put the new size on a second line; no size truncates.
  Every row's right-click menu has Restore Original, which does the same as History's Restore;
  VoiceOver lists it in the row's actions. History… opens the full list.
- **Selection.** The highlighted row has an opaque tint fill with `.labelOnTint` text, in place of
  the system menu selection colors (#173).

### Shrink with Scrunch (#107)

A Service, "Shrink with Scrunch", for PNG and JPEG files. macOS shows it in Finder's right-click
menu, under Quick Actions or Services, and in the Services menu, only when the selection holds at
least one such file. It shrinks the selected files in place, as a drop on the menu bar icon does:
same queue, backups, output and capsule. Scrunch need not be in front; macOS launches it when it
is not running. In the Debug build it is "Shrink with Scrunch Debug" (#7).

- **Shortcut: ⌘⇧J.** Finder and macOS do not use ⌘⇧J. Users change it in System Settings >
  Keyboard > Keyboard Shortcuts > Services. An app's own menu shortcut wins over it in that app.
- **Off.** With Settings > General > "Shrink with Scrunch in Finder" off, macOS still lists the
  item (a Service is declared in Info.plist), but it shrinks nothing, and macOS gets the reason:
  "Shrink with Scrunch is off in Settings." The app cannot hide the item itself, so the
  switch's caption tells people where they can: System Settings > Keyboard > Keyboard
  Shortcuts > Services. The maintainer decided (2026-12-05) to keep the switch, because it
  blocks the action.

### Result capsule

After each shrink, automatic, from the hotkey, from files dropped on the icon (#103) or from Shrink
with Scrunch (#107), a capsule
drops from under the menu bar icon. It stays about 2 seconds, then fades. While the pointer is on
it, it stays. Settings > General can turn off the capsules for shrink results ("Show result
capsule"). That setting does not cover Restored (#87).

- **Shrinking (#64).** When a run is still going after 150 ms (the first-result budget,
  [ADR-0002](../adr/0002-performance-and-configurability.md)), a capsule drops with a system
  `ProgressView` and "Shrinking…", then Cancel (#172). It is as tall as Shrunk, so the button
  fits. When the run ends, the same capsule turns into the result, with no second drop. A run that
  ends within 150 ms shows only its result. A cancelled run or a quiet skip takes the Shrinking
  capsule away. "Show result capsule" off turns it off too.
- **Cancel (#172).** The full search has no time limit, so a large image can take minutes.
  Cancel, in the Shrinking capsule or the menu, stops the run, and the capsule and the glyph go
  back to idle. What is on the clipboard stays: the original, or the fast result. When the fast
  result is on the clipboard, the run ends with it, as when the full search finds nothing
  smaller: the capsule, Recent, History and the totals show it, and Undo works. For dropped
  files, the file in progress is not written, and the files after it, queued drops included,
  are not shrunk. A file whose write already started is written whole first. Files already
  written stay written, with their backups, and the capsule shows them. A new copy still cancels
  a run too. When the run wrote nothing, the menu's status line says "Cancelled; clipboard left
  as is", or, for files the user sent (a drop, a watched folder, Shrink with Scrunch),
  "Cancelled; files left as they were" (#175).
- **Shrunk.** "2.4 MB → **380 KB** −84%", then Undo and Compare. Undo puts the original back on the
  clipboard. An HDR image that gets smaller and stays HDR (#171) shows Shrunk too, without Compare.
  A result in its own format shows the minus button "−" before Undo, as below.
- **Downscale (#116).** The minus button is a capsule button like Undo, with a true minus sign
  ("−"); VoiceOver reads "Make Smaller". Each press makes the result smaller in pixels, from the
  original, not from the last result: 75% of the original's width and height, then 50%, then 10
  points less each press (40%, 30%, 20%, 10%). At 10% the button is off. The image is optimized at
  the run's preset, in its format, and keeps its color profile and orientation. It goes where the
  result went: on the clipboard, or into the dropped file (in place or in the output folder). The
  same capsule shows the new size and the pixel size, "2.4 MB → **152 KB** −94% 1512 × 982", with
  no second drop, and its 2 seconds start again, so the user can press again. The button is off
  while a press runs. Undo puts the original back, after any number of presses; Recent, History
  and Compare show the new result. The button shows only for one result: not for copied files,
  several files, an HDR image or a GIF (#131), which stays a GIF with every frame: the capsule of a
  GIF has no minus button, Crop, Convert or Fit under, and no Compare. A file saved in another
  format (#159) keeps that format, as after Convert.
- **Downscale keys (#117).** While the pointer is over a capsule whose minus button is on, keys 1
  to 9, on the number row or the keypad, downscale the result to 10% to 90% of the original's
  width and height (1 is 10%, 5 is 50%, 9 is 90%), by the minus button's path, at the run's
  preset. A key is read by its place on the keyboard, not by the character it types, so the keys
  work on AZERTY and other layouts. With Command, Control or Option, or while the minus button is
  off (a press runs, or after the last step), they do nothing. The next press goes on from the
  key's size (after 5, "−" gives 40%). Undo puts the original back. The capsule's panel becomes
  key only while the pointer is over a capsule with the minus button, without bringing Scrunch to
  the front, and gives the keyboard back to the app the user is in when the pointer leaves. With
  the pointer elsewhere, every key goes to that app. No permission is asked and no global shortcut
  is registered.
- **Trade-off of the downscale keys (#117).** While the pointer is over a capsule with the minus
  button, every other key the user types is swallowed, with no beep: it does not reach the app the
  user is in, and Scrunch cannot pass it on without the Accessibility permission. Moving the
  pointer over the capsule can also close a popover or an autocomplete list in that app, because
  that app loses the keyboard. The capsule sits at the edge of the screen, under the menu bar, so
  typing with the pointer over it is rare.
- **Fit under (#121).** Fit under shows where the minus button shows, after Undo and Compare:
  "Fit under", a capsule button that opens a menu of 1 MB, 8 MB, 10 MB and 25 MB, in the units
  the capsule shows sizes in (1 MB is 1,000,000 bytes). While the menu is open, the capsule
  stays. Picking a size shrinks the original again, in its format, as a run: Shrinking shows
  after 150 ms, and Cancel stops it. The image first gets a lower quality, from the run's
  preset down; only when the lowest quality is still too large does it get smaller, in steps.
  The result goes where the run's result went: on the clipboard, in the paste target formats
  as any result, or into the dropped file (in place or in the output folder). History's entry
  shows it, and the totals count the image once. Undo puts the original back, as after any
  shrink. The capsule shows Shrunk's sizes from the original, then "under 1 MB", or "under 1 MB,
  downscaled", then Undo and Fit under, for another size; no minus button and no Compare. Each
  size starts again from the run's own result: after 1 MB, 8 MB gives the quality back. When
  the run's result is already at or under the size and nothing changed it, nothing is written,
  and a quiet capsule with a check symbol says "Already under 8 MB". When nothing fits, or the
  engine fails, the result stays as it is, and a quiet capsule with a warning symbol says
  "Could not fit under 1 MB". When nothing was fitted
  for another reason (the clipboard changed, or a step was already running), the capsule stays
  as it was, with its buttons.
  A PDF the drop shrank (#136) shows Fit under after Undo, with the same sizes, and no minus
  button, Crop or Convert; a PDF it left as it is shows it on Already optimal. Its images get a
  lower quality first, then a lower resolution (300 down to 72 dpi, "downscaled" below the
  preset's own); text and vectors stay text and vectors. A signed PDF shows it only after Shrink
  anyway.
- **Crop (#118).** Crop shows with the minus button, after Fit under: "Crop", a capsule button
  styled as Fit under, that opens a menu of 16:9, 4:3, 1:1 and 9:16. While the menu is open, the
  capsule stays. Picking a ratio keeps the largest centred part of the original with that
  ratio, as the image shows, and optimizes it at the run's preset, in its format, as a press of
  the minus button does: the same capsule shows the new size and the pixel size, with no second
  drop, and the result goes where the run's result went. A 1920 × 1200 image cropped to 16:9 is
  1920 × 1080, with 60 pixels gone from the top and from the bottom. Crop and the minus button
  combine: a press after a crop keeps the ratio, and a crop after a press keeps the press's share
  of the size. Each ratio starts again from the original, so another ratio replaces the last
  crop. The ratio the result has already (the original's, before any crop, or the last crop's)
  changes nothing. The minus button and Crop are off while a crop runs. Undo puts the original
  back, as after a press. No crop window: the crop is always centred. The Fitted capsule has no
  Crop, as it has no minus button. Fit under after a crop shrinks the run's original, uncropped,
  as it ignores the minus button's steps.
- **Convert (#122).** Convert shows with the minus button, after Crop: "Convert", a capsule
  button styled as Fit under, that opens a menu of WebP, AVIF, JPEG and PNG, without the
  result's own format. While the menu is open, the capsule stays. Picking a format converts the
  original, not the shrunk result, to that format at the run's preset, with the conversion a
  file saved in another format gets (#159), as a run: Shrinking shows after 150 ms, and Cancel
  stops it. It keeps the minus button's share of the size and the last crop. The result goes
  where the run's result went, even when it is larger: on the clipboard, in the new format; in
  place, beside its original under the new extension, with the original in its backup, as for
  #159; in the output folder, as a new file with the new extension, and the run's new file
  goes. Undo, and History's Restore, put the original back and remove the new file. The capsule
  shows the new size, with the formats, "2.4 MB → **610 KB** −75% PNG → WebP", or "+35%" when
  the result is larger, then the minus button, Undo, Fit under, Crop and Convert for another
  format; no Compare. After a conversion, the minus button, Crop and Fit under keep the new
  format: the original is downscaled or converted at the highest quality first, a JPEG as a PNG
  without loss; Fit under fits a WebP or AVIF result of a PNG or JPEG original in that format,
  from the original's pixels (#246). A file saved in another format (#159) has Convert too, from
  its original, and the menu leaves out the format it was saved in. Back in the original's
  format, the file goes back under the original's name. When the format cannot take the image,
  the result stays as it is, and a Skipped capsule says why: "Skipped: HDR image" (an HDR image
  the format would flatten), "Skipped: animated image", "Skipped: multi-page image", "Skipped:
  has transparency" (JPEG), "Skipped: lossy format at Lossless" (JPEG or AVIF at Lossless), or
  "Skipped: could not convert" when the engine fails. When nothing was converted for another
  reason (the clipboard or the file changed), the capsule stays as it was. The Fitted capsule
  has no Convert.
- **Convert to GIF (#126).** An MP4 or MOV of at most 60 s, dropped or sent as a file, shows
  Convert, a menu with GIF and "WebM (AV1)" (below): after Undo when it was shrunk, and also on
  Already optimal and on "Skipped: HDR image" when it was left as it is. No Fit under or Compare
  (the minus button and Crop are #129's, below); no GIF in Settings > Formats. A longer video has
  no GIF. Picking
  GIF turns the original video into an animated GIF that loops forever, at the source frame rate
  up to 15 frames a second and at most 800 pixels on its longest side, never upscaled, without its
  sound, at the run's preset, as a run: Shrinking shows after 150 ms, and Cancel stops it and
  leaves no GIF. The GIF is saved as Convert saves a file: in place, beside the original under the
  .gif extension, with the original in its backup; in the output folder, in place of the run's new
  file. The capsule shows "10 MB → **4 MB** −60% MOV → GIF", then Undo, which puts the original
  video back and removes the GIF, as History's Restore does. An HDR video's frames are tone-mapped
  to SDR, and the capsule shows "HDR MOV → SDR GIF". The GIF has no Convert. When the helper
  fails, "Skipped: could not convert".
- **Convert to WebM (#130).** An MP4 or MOV dropped or sent as a file, of any length, shows
  Convert with one more item, "WebM (AV1)", after GIF; a video longer than 60 s shows Convert with
  it alone. A copied video has no Convert. Nothing converts on its own: only picking the item
  does. It turns the original video into a WebM of AV1 video, every frame at its size, and Opus
  sound (none when the video has none), at the run's preset, as a run: Shrinking shows, and
  Cancel stops it and leaves no WebM. The encode can take minutes for a long video. The WebM is
  saved as the GIF is, under the .webm extension, and the capsule shows "10 MB → **4 MB** −60%
  MOV → WebM", then Undo, which puts the original video back and removes the WebM, as History's
  Restore does. An HDR video's frames are tone-mapped to SDR ("HDR MOV → SDR WebM"). The WebM
  has no Convert. When the helper fails, "Skipped: could not convert".
- **Remove audio (#127).** An MP4 or MOV with sound, dropped, sent as a file or copied, shows
  "Remove audio", a capsule button after Convert: after Undo when it was shrunk, and also on
  Already optimal and on "Skipped: HDR image" when it was left as it is. A video with no sound
  has no Remove audio. Pressing it writes the video again without its sound, the picture
  copied as it is, as a run: Shrinking shows, and Cancel stops it. The new file takes the
  result's place: over the user file, the run's new file in the output folder, or a new copy
  on the clipboard. The capsule shows "10 MB → **4 MB** −60%", then Undo, which puts the
  original back. When the helper fails, or the new file cannot take the result's place,
  "Skipped: could not remove the audio".
- **Video downscale and crop (#129).** An MP4 or MOV that is not HDR, dropped, sent as a file
  or copied, shows the minus button and Crop as an image does: after Undo when it was shrunk,
  and also on Already optimal, after the text, when it was left as it is. Each press, number key
  or crop encodes the run's original video again, at the run's preset, with the same steps,
  ratios and centred crop as an image's, the two combined in the same way; each side is rounded
  down to an even number for the encoder (1920 × 1080 gives 1440 × 810, then 960 × 540; a 1:1
  crop gives 1080 × 1080). The sound and the length stay. It runs as a run: Shrinking shows,
  and Cancel stops it and leaves the last result. The new file takes the last one's place, as
  Remove audio's does. The capsule shows "10 MB → **4 MB** −60% 1440 × 810", then the minus
  button, Undo and Crop; no Convert or Remove audio, which start from the run's video. Undo puts
  the original back. When the helper fails, the last result stays.
- **Already optimal.** Check symbol, "**Already optimal**", "512 KB, no change". No buttons,
  but a video's minus button and Crop (#129), Convert to GIF (#126) and Remove audio (#127), as
  their entries above say.
- **Skipped.** Smaller and quieter, with the reason: "Skipped: password manager". Other reasons use the same form: "Skipped: Figma rule", "Skipped: copied file", "Skipped: HDR image".
  An animated image (a HEIC, WebP or AVIF) shows "Skipped: animated image", and a TIFF with more
  than one page "Skipped: multi-page image" (#164): Scrunch keeps no single frame or page.
  A PDF with attachments while Remove location is on shows "Skipped: has attachments; turn off
  Remove location to shrink" (#134): a shrink would drop the attachments.
  A digitally signed PDF shows "Skipped: signed PDF" and stays byte for byte as it was (#135):
  a shrink would make the signature invalid. Its capsule offers Shrink anyway, whose help says
  the signature becomes invalid; it shrinks the PDF as any PDF, with Undo. A PDF with an empty
  signature field is not signed. A watched folder skips a signed PDF with no capsule; History
  lists the skip, with no Restore, Copy or Compare.
  A file to save in another format (#159) is skipped with "Skipped: has transparency" (JPEG
  output of an image with transparency), "Skipped: new file not written" (the file in the new
  format could not be written beside its original) or "Skipped: lossy format at Lossless" (JPEG
  or AVIF output at Lossless, which would lose detail).
- **Sound files (#139).** A WAV, AIFF or FLAC file, dropped, copied, sent with Shrink with Scrunch
  or in a watched folder, is shrunk into another format whatever Settings > Formats chooses: a WAV
  into an MP3 (LAME, VBR about V2 at Balanced and V5 at Smallest), an AIFF or a FLAC into an AAC
  file in M4A (256 kbps at Balanced, 160 kbps at Smallest). It is saved like any file in another
  format (#159), only when it is smaller, with its **Sound tags** and its cover art shrunk at the
  preset. At Lossless it shows "Skipped: lossless preset" and stays as it is. Its capsule has no
  minus button, Crop, Convert, Fit under or Compare; Undo and Restore put the original back.
- **Copied image (#114).** A PNG, JPEG, HEIC or AVIF image copied in an app (Preview, Photos, a
  browser) is shrunk on the clipboard and stays in its format. Apps that ask for PNG or JPEG still
  get one, made from the original. When an app copies a HEIC with a PNG or JPEG of the same
  image, Scrunch shrinks the PNG or JPEG. An HDR HEIC or AVIF shows "Skipped: HDR image".
- **Copied file (#65).** A PNG, JPEG, HEIC, WebP, AVIF, TIFF or GIF file copied in Finder is shrunk
  into a new copy, in a Scrunch folder in the app's caches. The clipboard gets one item: a file URL
  to the copy, with the original file name, the image data and Scrunch's marker. Pasting into Finder
  makes a file; pasting into an image target gives the image. The original file never changes. The
  capsule, Recent, History and the totals show the result as for a copied image, and Undo puts the
  file URL to the original back. An already optimal file shows "Already optimal" and leaves the
  clipboard as it is. A copy is deleted once the clipboard changes to something that does not refer
  to it, and at launch; copies are not deleted by age. These copied files are skipped, each with its
  reason: "Skipped: folder", "Skipped: not an image", "Skipped: unsupported format" for an image
  that is not a PNG, JPEG, HEIC, WebP, AVIF, TIFF or GIF, and "Skipped: file not available" for a
  file Scrunch cannot read (an iCloud file that is not downloaded, no permission, a symbolic link,
  or a file too large to be an image Scrunch takes). With "Shrink copied image files" off, a copied
  file shows "Skipped: copied file", as before.
- **Several copied files (#73).** Each PNG, JPEG, HEIC, WebP, AVIF, TIFF or GIF file is shrunk into
  a new copy, one after another, each with its own full search. The clipboard keeps one item per
  file, in the same order: a shrunk file's item holds its copy as above, and every other file (a
  PDF, which shrinks only when dropped, sent or watched (#134), a folder, an unsupported image, a
  file Scrunch cannot read) keeps its item as it was. The
  capsule shows the total: "Shrunk 3 of 5", "**3.7 MB** saved", then Undo. No Compare; each shrunk
  file is its own entry in Recent and History, and each counts in the totals. Undo puts every
  original file URL back. A file that does not get smaller, an HDR image whose metadata would be
  removed included, keeps its item as it was and counts nowhere. An HDR image that gets smaller
  (#171) is shrunk as any other file. When no file gets smaller, the capsule shows "Already optimal"
  with the files' total size (or "Skipped: HDR image" when they are HDR images) and the clipboard
  stays as it is. When no file is a PNG or a JPEG, the copy is skipped with the reason the files
  share, or "Skipped: no PNG or JPEG files" when their reasons differ. A new copy during the run
  stops it.
- **Dropped files (#103).** Files dropped on the menu bar icon are shrunk in place: each PNG, JPEG,
  HEIC, WebP, AVIF, TIFF or GIF file gets the same decision and the same two tiers as a copied file,
  and every other item is skipped with its reason, as above. A file is written once, with only the
  smaller final result; there is no first-result write. A file that does not get smaller stays as it
  is, with its modification date. An HDR image is written only when it gets smaller. Before Scrunch
  writes a file, it keeps a backup of the original (#105). For one file, the capsule is Shrunk, with
  Undo and Compare. For several, it shows the total, as for several copied files: "Shrunk 3 of 5",
  "**3.7 MB** saved", then Undo; no Compare. Undo puts every original back in its file. The
  originals it cannot put back go on the clipboard together, as new files, and the capsule says how
  many went each way: "3 restored, 2 on the clipboard". An original whose backup is gone, or that
  the clipboard did not take because it changed during the write, could not be restored (#169): "2
  restored, 1 could not be restored", or "3 restored, 2 on the clipboard, 1 could not be restored",
  with a warning symbol. A count of 0 is left out; when no file is back in place and none is lost,
  "2 originals on the clipboard as new files". When every file is lost, the capsule is the one for
  one file. A drop during another drop waits for it; paused automatic mode does not stop a drop,
  because it is the user's own action.
- **Restored (#79).** Restore Original, from the menu, Undo, History, Recent or Compare, says
  what it did, in the same form as Skipped: a check symbol and "Original on the clipboard". When
  a History entry's original is gone, a warning symbol and "Original is gone: nothing copied";
  nothing goes on the clipboard then. No buttons. A restore is the user's own action, so this
  capsule shows even with "Show result capsule" off (#87).
  For a user file Scrunch wrote over (#105), the same form says "Original restored", or, when the
  file was moved or deleted, "Original on the clipboard as a new file", or, when the file changed
  since Scrunch wrote it, "File changed since: original on the clipboard", or, when the backup is
  gone, "Backup is gone: original on the clipboard". When writing the file fails, a warning
  symbol and "Could not restore the file: original on the clipboard".
  For a shrunk file Scrunch wrote in the output folder (#109), Restore deletes that file, while it
  is unchanged, and says "Original restored": the original was never changed. When the user
  edited, renamed or moved that file since, it stays, and the capsule says "Original restored: the
  shrunk file was kept". When deleting it fails, a warning symbol and "Could not delete the shrunk
  file". When Undo of several files cannot delete some of them, a warning symbol and how many:
  "Original restored; 1 shrunk file could not be deleted".
- **HDR lost.** The same form as Skipped, with a warning symbol: "HDR image: metadata removed, HDR
  lost", then Undo. Removing the metadata also removed what makes the image HDR (#10). Undo is the
  same action as in Shrunk: the original, with its HDR, goes back on the clipboard (#13). The
  capsule is as tall as Shrunk, so the button fits. No Compare. An HDR image that keeps its HDR at
  the same size shows no capsule; one that gets smaller shows Shrunk (#171).

When the menu bar icon is hidden (#23), the capsule shows at the top-right of the screen with the
menu bar, just below the menu bar, where the icon would be. The "Show result capsule" setting still
turns off the capsules for shrink results.

### Drop zone (#104)

While the user drags files Scrunch can shrink, shaking the pointer shows a small glass target near
it, a short distance below and to the right, so it does not cover the drop point. A drag alone shows
nothing. A shake is three quick left-right turns of the pointer, each at least 30 pt, within half a
second; a normal drag, a slow wiggle and small jitter do not count. The zone stays where it showed.
A drop on it does what a drop on the menu bar icon does (#103). It goes away when the drag ends,
dropped on it or not.

- Only a drag whose files include a file Scrunch can shrink counts: an image, a video, a sound or
  a PDF (#134), as `ClipboardPolicy.decideFile` decides, so the list grows with the formats. The
  type comes from each dragged URL's extension, and a URL that ends in a slash is a folder; no
  file is read. A drag of documents, folders, other images, text or a window shows nothing on a
  shake or on Option, and the menu bar icon does not highlight for it.
- Native interactive glass (`.glassEffect(.regular.interactive())`), corner radius 20, 132 × 96:
  the Scrunch glyph in the Scrunch tint and one label, "Drop to shrink", which changes only while
  ⌘ is held (below). No buttons.
- Motion is Apple's Liquid Glass, with no curve or duration of our own. The glass sits in a
  `GlassEffectContainer` and appears and goes with `glassEffectTransition(.materialize)`, animated
  with the system spring (`Animation.smooth`). The panel shows first and the glass then
  materializes in it; on hide the glass goes first, and the panel is ordered out when the
  removal is over. Moving the zone to the pointer on Option uses the same spring
  (`NSAnimationContext.animate(_:changes:completion:)` with `Animation.smooth`).
- Hover: while the dragged files are over the zone, the glass takes the Scrunch tint
  (`Glass.tint(_:)`), grows by 6%, and the glyph turns the primary label color so it stands out
  on the tint. It springs back when the drag leaves.
- Reduce Motion: no materialize, no growth and no move. The glass appears and goes with
  `glassEffectTransition(.identity)` and the content's plain fade, and the Option move is
  instant. The hover tint stays.
- Option during such a drag shows the zone at the pointer, or moves it there, with "Shake while
  dragging to show drop zone" on or off. With that setting off, a shake does nothing. With "Option
  shows the drop zone while dragging" off, Option does nothing.
- ⌘ held at the drop (#209), on the zone or the menu bar icon, saves to the other destination of
  Save shrunk files for that drop only: in place when the setting is the output folder (original
  to the backup; Undo and Restore as for any in-place shrink), the output folder when it is in
  place. ⌘ is read from the current modifier flags when the drop comes, not from the drag
  operation, where Finder takes it for a move. With no output folder chosen, or one that cannot be
  found, ⌘ changes nothing for a setting in place, and nothing is asked. The setting never
  changes. Shrink with Scrunch and watched folders do not read ⌘.
- While ⌘ is held, the zone's label names the destination the drop will use: "Shrink in place"
  or "Save to output folder". When ⌘ changes nothing, the label stays "Drop to shrink".
- With "Shrink files dropped on the menu bar icon" off, the icon takes no drop and does not
  highlight. The drop zone still works. Each of the three settings applies at once, with no
  relaunch.
- It works with the menu bar icon hidden (#23).
- No permission prompt: mouse-drag monitors (global, and local for Scrunch's own windows) and
  the drag pasteboard's change count find a drag, and Option is read from the current modifier
  flags. No key-event monitor. Nothing polls while no mouse button is down. A press's first drag
  event starts a poll of the change count every 50 ms on the pasteboard's queue, never the main
  thread, until a drag starts in the press or the button goes up: once another app's drag session
  starts, the monitor may get no more of its events. That session can also swallow the button
  going up, so the button going down ends the last press too; presses are not told apart by event
  number. The poll also decides there whether the drag
  is eligible, and reads the dragged URLs once per poll. With both "Shake while dragging to show
  drop zone" and "Option shows the drop zone while dragging" off, no press polls. During an
  eligible drag only, a timer samples the pointer about every 16 ms for a shake, and checks Option
  and the button.
- The menu bar icon's highlight uses the eligibility the poll decided. Only for a drag no poll
  saw start does it read the dragged URLs when the drag enters the icon, on the main thread
  (ADR-0002, the exception for drag-destination callbacks).

### Compare

A window with the original and the optimized image in one frame and a divider at 50%. Tags in the
top corners: "Original 2.4 MB" and "Optimized 380 KB". A popup selects "Actual Size". The footer
says "Looks nearly the same (score 84)" and "Balanced preset, PNG, 2560 × 1600", with Restore
Original and Done (default). Restore Original is the same action as Undo. The user can drag the
divider, or focus it and use the arrow keys.

The first line comes from the result's quality score (#153): the engine's SSIMULACRA2 score of the
optimized image against the original, kept with the History entry and rounded to a whole number.
The words follow the engine's scale (85 shows no visible difference, 80 is Balanced's target, 70
Smallest's):

| Score | Line |
|---|---|
| 100 (identical pixels) | "Every pixel is the same", with no score |
| 85 to 99 | "Looks the same (score 92)" |
| 80 to 84 | "Looks nearly the same (score 84)" |
| 70 to 79 | "Small changes if you zoom in (score 74)" |
| below 70 | "Visible changes (score 65)" |

A result with no score shows the preset's verdict ("Looks nearly the same" for Balanced): an entry
made before #153, a HEIC, WebP, AVIF or TIFF, a file converted to another format, and a
downscaled result, for which the engine does not report a score. A smaller HDR image shows the
score of its primary image.

### History (#24)

A window that lists past results, newest first. Open it from the menu ("History…", ⌘Y) and from Settings. It extends Recent.

- Each row: thumbnail, "2.4 MB → **380 KB**", "−84%", format (for example "PNG"), time. No app name, file name or path.
- An HDR image with its metadata removed is also an entry, the same size on both sides (#13). Its
  row shows the sizes and, in place of the percent change, "HDR kept, metadata removed" or "HDR
  lost". VoiceOver reads the sizes as "2.4 megabytes, same size". An HDR image that got smaller
  (#171) shows the sizes and the percent change, as any entry, and "HDR kept". Recent rows follow
  the same rules.
- Row actions: Restore (original to the clipboard), Compare, Copy Again (optimized to the
  clipboard), Delete. An HDR entry has no Compare: Compare cannot show HDR.
- Restore of an entry from a copied image file puts the original file's URL back while Scrunch
  runs, so pasting into Finder makes the file (#79). The path is kept in memory only, never in
  History on disk. After a relaunch, or when the file was moved or deleted, Restore writes
  History's copy of the original to a new file with a generic name, "Original.png" (the
  extension of the original's format), and puts that file on the clipboard, with Scrunch's
  marker; the capsule says "Original on the clipboard as a new file" (#88). The new file is kept
  with the shrunk copies, and is deleted as they are: when the clipboard no longer refers to it,
  and at launch. An entry from a copied image, not a file, restores its image.
- Restore of an entry from a user file Scrunch wrote over (a drop, a watched folder or an output
  folder) writes the original back into that file, which keeps its name and place; the capsule
  says "Original restored". When the file was moved or deleted, the original goes on the
  clipboard as a new file, "Original.png", and the capsule says "Original on the clipboard as a
  new file" (#105). When the file changed since Scrunch wrote it, Restore leaves it as it is and
  puts the original on the clipboard as a new file too; the same when writing the file fails,
  and when the backup is gone (History's copy of the original goes then).
  The file's backup and bookmark go when the entry goes: Keep history and Maximum stored prune
  them with it, and the backup counts toward Maximum stored. With Keep history Off, the backup
  lasts until the next shrink or until Scrunch quits, so the capsule's Undo still works.
- Restore of an entry from the **scrunch command** (#256) changes nothing: its backup is the
  command's, which the app cannot reach. An alert, "Restore with the scrunch command", shows the
  command to run, `scrunch restore '<path>'`, with Copy Command, which puts it on the clipboard as
  text, and Close. Recent's Restore and Restore Original do the same.
- "Clear History…" removes all entries. Ask for confirmation first.
- Empty state: one line, for example "Images you shrink show here."
- With Keep history set to Off, the window says that history is off and links to Settings > Advanced.
- Use the same row layout as Recent: thumbnail 34 × 25, bold new size with tabular digits.

### Settings

A macOS 26 settings window: glass sidebar, pane title in the toolbar, grouped rows. Six panes in
this order: General, Quality, Formats, Apps, Advanced, About. Presets come first. The switches in
General say when and where Scrunch works, and Watched folders keeps each folder's preset and
output format in its row (#108, #144); every other behavior is a setting in Advanced
([ADR-0002](../adr/0002-performance-and-configurability.md), #17).

- **General.** Launch at login (on). Automatic mode (on). Optimize Clipboard hotkey recorder (⌃⇧C)
  with Restore Default. Shrink copied image files (on). Shrink files dropped on the menu bar icon
  (on, #103, #104): "Image files dropped on the icon shrink." Shake while dragging to show drop
  zone (on, #104): "Drop images on it to shrink them, as on the menu bar icon." Option shows the
  drop zone while dragging (on, #104): "Press Option while dragging images to show the drop zone
  at the pointer." Shrink with Scrunch in Finder (on, #107): "Right-click PNG, JPEG, HEIC, WebP,
  AVIF, TIFF or GIF files, or press ⌘⇧J, to shrink them. Change the shortcut, or hide the menu item,
  in System Settings > Keyboard > Keyboard Shortcuts > Services." In the Debug build the label says
  "Shrink with Scrunch Debug in Finder". Save shrunk files (#109): "In place (original backed up)"
  (default) or "In a folder you choose…", which opens a folder picker; the folder's name shows below
  the choice with "Change…". The Folder row shows with either choice (#209): Scrunch remembers the
  last chosen folder while saving in place, for ⌘ while dropping, and "Choose…" or "Change…" there
  picks it without changing the choice. With no folder chosen the button reads "Choose…". When the
  folder cannot be found, or is in the Trash, a warning row "Output folder not found" says files
  are skipped, and the button reads "Choose…"; a drop or the Service then shows "Skipped: output
  folder not found". Saving in place, the warning says "Holding ⌘ while dropping shrinks in place.
  Choose the folder again." Watched folders (#108): "New PNG, JPEG,
  HEIC, WebP, AVIF, TIFF and GIF images, PDF files, WAV, AIFF and FLAC sounds, and MOV videos in
  these folders shrink in place, like a drop. Pause Automatic Mode pauses them.", with "Watch
  Screenshots Folder…" (#124) and "Add…". Both open a folder picker at the Desktop, where
  screenshots and screen recordings go unless the user moved them; "Add…"'s message names the same
  files, and the first one's message asks for the folder they are saved in, so the user only
  confirms it. Scrunch does not read where
  screenshots are saved. The list is
  empty by default, and the screenshot folder is watched only if the user adds it. Each folder is a
  row with its name, a preset popup (Default, Lossless, Balanced, Smallest), an output format popup
  (Default, Same as original, WebP, AVIF, JPEG, PNG) and "Remove" (#144). "Default" follows Quality
  and Formats, and is what a folder gets when it is added, also after it was removed. A folder with
  a preset and the Default format takes that preset's format in Formats. When a folder cannot be
  found, its row is the warning row "Folder not found": "New images in it are not shrunk. Remove
  it, or add the folder again." A new image in a watched folder takes the drop's path and capsule
  once it has settled, at the folder's preset, and is saved in the folder's output format when one
  is set (as #159: the new extension, the original to the backup); a file Scrunch already shrank is
  skipped with no
  capsule. So is a file Scrunch converted to another format (#159), and the original that Restore
  puts back beside it, until the user changes that original. Show result capsule (on), for shrink
  results only: "Shows the result of each shrink. Restore Original always says what it did." Show in
  menu bar (on). Show in Dock (off). Totals "Since you installed Scrunch" with Reset. Quit Scrunch,
  last, so a user whose menu bar panel does not open can still quit (#77).
  - Next to Show in menu bar, say how to get back: "When the icon is hidden, open Scrunch again to
    see Settings." Opening the app again (Finder, Spotlight, Launchpad, `open -a`) opens Settings
    with any icons, menu bar only too, so a user whose panel does not open can still get in (#23,
    #77). While onboarding is open, it comes to the front instead. A launch at login opens nothing.
  - When both are off, show a one-line confirmation that explains how to get back.
  - With Show in Dock off, the Dock icon shows only while onboarding or Settings is open.
- **Quality.** Three preset cards: Lossless, Balanced (selected), Smallest. Each shows its result
  for the same screenshot, measured on the `dark@2x.png` fixture (291 KB as drawn): Lossless 181 KB,
  Balanced 71 KB, Smallest 66 KB (#29, with libimagequant since #31; Balanced at its current
  threshold of 80 since #92, see [the calibration
  benchmark](../benchmarks/2026-11-29-balanced-calibration.md)). The selected card has a tint
  ring and a light tint fill. Below: "How Scrunch picks the size" in plain words, the "Text in
  screenshots stays sharp" switch, and Open Advanced.
- **Formats.** "When you shrink files" (#159): an output format popup per preset (Lossless,
  Balanced, Smallest): "Same as original" (the default), WebP, AVIF, JPEG or PNG. It applies to
  dropped files, Shrink with Scrunch and watched folders, never to the clipboard. History, Recent
  and the capsule show a converted file's two formats: "PNG → WebP". A caption under the popups
  says "At Lossless, JPEG and AVIF leave files as they are.": a lossy format at Lossless skips
  the file with "Skipped: lossy format at Lossless". "When you copy": a format
  popup per kind of image. "When you paste": "Give each app the best format it accepts" and the
  format per app.
  - Scrunch puts a promise on the clipboard for every image type, the copied type too. It makes the image when an app pastes. This has limits that the UI must not hide (#33):
    - A crash or a force-quit before the first paste loses the image types. The text and other types stay. A normal quit puts the images on the clipboard first.
    - A clipboard manager that reads the clipboard right after the copy gets the formats for the app that is in front at that time. macOS keeps those bytes, so later pastes get the same format.
    - Each image type that is not ready yet can make a reading app wait up to 300 ms. Scrunch starts the likely formats before it writes the clipboard, so most reads do not wait.
- **Apps.** One Rules list of app rules (#21). Each row shows the app's name, its kind ("Copied
  from" or "Pasted into") and an action popup: Optimize, Skip or a preset for "Copied from", a
  preset only for "Pasted into". An app has at most one rule of each kind. "Add App" has a submenu
  per kind; a new "Copied from" rule starts at Skip, a new "Pasted into" rule at the preset in
  Quality. Remove buttons. Under each "Pasted into" row, a switch "Halve Retina screenshots"
  (off), with the caption "Pastes Retina screenshots at half their pixel size." (#120); "Copied
  from" rows have none. Note: a process that reads every clipboard type right after the copy (a
  clipboard manager, the iOS Simulator) can get the full-size image until Scrunch's final write,
  a few seconds later; a paste after that is halved (#337). A caption says that the first paste
  of a copy decides its image. With
  "Give each app the best format it accepts" off, one line says "Pasted into" rules need it, with
  Open Formats. Note: "Password managers and content marked private are always skipped."
- **Advanced.** Visual target (80), Maximum size (Off), Remove location (on), Keep other
  metadata (off), Shrink HDR images (on), Pure-Rust JPEG encoder (off), Pure-Rust PNG
  compression (off), Own PNG quantizer (off), Pure-Rust WebP encoder (off), Keep file dates and
  tags (on), Skip files Scrunch already shrank (on), Keep history, Maximum stored, Allow the
  scrunch command (off), Allow AI agents (MCP) (off), scrunch command, Check for updates (off),
  Export Settings… and Import Settings…. Technical names, such as SSIMULACRA2, appear only here.
  - Maximum size (#119), in its own Size section, first: a popup with Off (the default), 1280 px,
    1920 px, 2560 px and 3840 px, and the caption "Resizes larger images so their longest side
    fits, keeping their shape." An image Scrunch shrinks (a copy, a copied file, a drop, Shrink
    with Scrunch, a watched folder) whose longest side, upright, is over it, is resized so its
    longest side is the limit, then optimized at the preset. It gets no first result: the
    clipboard never holds it over the limit. The capped image replaces the original even when it
    is not smaller in bytes. An image at or under the limit keeps its size. The exceptions, which
    the engine does not resize and which keep their size over the limit, are HDR, animated,
    multi-page and CMYK images. The capsule's minus button, Crop and Fit under start from the
    capped result.
  - The encoder test switches (#211): Pure-Rust JPEG encoder, Pure-Rust PNG compression and
    Pure-Rust WebP encoder show only in a Debug build, so benchmarks and tests reach them. Each
    stays hidden in Release until its encoder is at parity or better than the default on both
    size and time. A Release build gives the engine the default for each, whatever the stored
    setting says, and has no JPEG or WebP section. Own PNG quantizer shows in every build: its
    output is 7–8% smaller and its search 0.81–0.95 times as long as libimagequant's.
  - Shrink HDR images, in its own HDR section after Metadata: it is not about metadata. An HDR
    image gets smaller and stays HDR (#171). Off, it behaves as before
    #171: its metadata is blanked in place, at the same size, and a copied or dropped HDR file is
    left as it is.
  - Pure-Rust JPEG encoder (#186), in its own JPEG section after HDR: every JPEG Scrunch
    encodes, an HDR JPEG's images and conversions to JPEG included, comes from zenjpeg, a
    pure-Rust encoder, instead of jpegli and mozjpeg. The lossless JPEG rewrite stays with
    mozjpeg either way. Off by default until a later issue turns it on
    ([benchmark](../benchmarks/2026-12-05-pure-rust-jpeg.md)).
  - Pure-Rust PNG compression, in its own PNG section after JPEG (#183). On, every PNG Scrunch
    writes is compressed by zenflate, in Rust, in place of the C library libdeflate. The PNG is
    byte-identical; the final result can take a little longer. Off by default until a later issue
    turns it on.
  - Own PNG quantizer, in the PNG section after Pure-Rust PNG compression. On, lossy PNG
    palettes come from Scrunch's own quantizer instead of libimagequant (#184). Off by default; a
    later change turns it on and removes libimagequant
    ([benchmark](../benchmarks/2026-12-05-own-quantizer.md)).
  - Pure-Rust WebP encoder (#185), in its own WebP section after PNG: photos converted to WebP
    are encoded by zenwebp, a pure-Rust encoder, instead of libwebp. Graphics stay lossless WebP
    from libwebp either way. Off by default until a later issue turns it on.
  - Keep file dates and tags, in its own Files section after WebP: a **User file** Scrunch writes
    keeps its Finder **Tags**, its created and modified dates and its Date Added (#110). These
    are file system attributes, not **Metadata**: the **Metadata policy** does not decide them.
    Off, the file gets the write's time as its modification date. Restore puts the original's
    modification date back. A new file in the **Output folder** (#109) gets its original's Tags,
    created date and modified date; its Date Added is its own.
  - Skip files Scrunch already shrank (#115), in the Files section after Keep file dates and
    tags, on by default. Each file Scrunch writes, a **User file** in place, a new file in
    the **Output folder** or the shrunk copy of a copied file, gets the **Shrunk mark**. A dropped
    or copied file with a mark that still matches is skipped: "Skipped: already shrunk". Off, such
    a file shrinks again. Restore removes the mark.
  - Keep history: 1 day, 7 days (default), 30 days, Until I clear it, Off. One control for History and Restore (#24).
  - Maximum stored: 100 MB, 500 MB (default), 1 GB, 5 GB. The oldest entries go first.
  - Command line (#141), its own section after History. "Allow the scrunch command" (off), with
    the caption "Shrinks files from Terminal with Scrunch. While on, Scrunch shows in Login
    Items." On registers the broker's launch agent (`SMAppService.agent`), which macOS lists in
    System Settings > General > Login Items; off unregisters it. So a user who never turns it on
    gets no Login Items entry and no Background Items notification. The choice stays on this Mac:
    Export Settings leaves it out. While Scrunch is off in Login Items, the caption reads "Allow
    Scrunch in System Settings > General > Login Items, so the command can reach it."; when macOS
    refuses the change, the switch goes back and reads "macOS didn't allow it. Try again, or
    check System Settings > General > Login Items." While the switch is off, the command prints
    an error that says to turn it on. Below it, "Allow AI agents (MCP)" (#146, off), with the
    caption "Lets AI agents shrink, convert and resize files and read these settings, through
    scrunch mcp. Needs the scrunch command. No network." It is dimmed while the scrunch command
    is off. While it is off, each tool call of the **MCP server** is an error that names it. The
    choice stays on this Mac. Below it, scrunch command: the path of the **scrunch command** in
    the app's bundle, which the user can select, and Show in Finder.
  - Export and Import (#148), last: "All settings", with Export Settings… and Import
    Settings…: "One file, to move your settings to another Mac. History, backups and totals stay
    here." Export opens a save panel and writes one `.scrunchsettings` file: JSON with a format
    version, and every setting in General, Quality, Formats, Apps and Advanced, except Launch at
    login and Check for updates. History, backups, the totals, onboarding and update-check state
    stay on this Mac. The output folder and watched folders are kept by path, never as
    bookmarks, each watched folder with its preset and output format (#144). Import opens an
    open panel, then a confirmation, "Import these settings?", that names each setting that
    changes, with Import and Cancel. On Import, each folder that exists
    on this Mac opens a folder picker at it, prompt "Allow", as the sandbox needs; a folder that
    does not exist, or that the user does not allow, is skipped, and an alert names it. A
    skipped output folder saves in place. A file from a newer Scrunch, or a broken file, is
    refused with a plain alert, and nothing changes. Settings that match change nothing:
    "Nothing to import".
- **About.** Icon, name with the Beta badge after it, version, the privacy promise in two rows,
  Acknowledgements and Website.
  - Acknowledgements shows [`ACKNOWLEDGEMENTS.md`](../../ACKNOWLEDGEMENTS.md): every bundled third-party component and its license. It includes the line "This software is based in part on the work of the Independent JPEG Group", which the mozjpeg license requires in every binary that Scrunch distributes.

### Onboarding

One glass window, three steps and a finish screen, with page dots. It opens once, on first launch. If the user closes it early, the defaults stay: Balanced, ⌃⇧C, open at login. Update checks stay off; if the window closes before step 2, an alert asks about them once.

1. **What Scrunch does.** Icon, the Beta badge under it, "Scrunch shrinks the images you copy", the
   2.4 MB → **380 KB** example. Continue only.
2. **Privacy promise.** "Your images stay on your Mac": Sandboxed, No uploads, No telemetry. "No uploads" says Scrunch goes online only to check for updates, if the user lets it. Below them, "Check for updates automatically" (unchecked, #4). Back and Continue.
3. **Preset and hotkey.** "Choose how small": the three presets (Balanced selected), the hotkey recorder, "Open Scrunch at login" (checked).
   Above the checkbox, a Screenshots row with "Watch Screenshots Folder…" (#124), which opens the
   folder picker at the Desktop, as in Settings. Once the folder picked there, or the Desktop, is
   watched, the row says "Watching" and the folder's name instead; another watched folder does not
   count.
4. **Finish.** "Copy an image to try it". Shows the menu bar glyph and a capsule preview. Done.

The finish screen tells the user about the paste permission (#22). Use: "If macOS asks whether Scrunch may read the clipboard, choose Always Allow. Otherwise macOS asks each time you copy." This replaces the "choose Allow" line in the mockups.

### Beta badge (#80)

A small "Beta" label that says Scrunch is still in beta. It shows in three places: the menu bar
panel, Settings > About and the onboarding welcome step. All three use one view, `BetaBadge`.

- It shows while the app version (`CFBundleShortVersionString`) is below 1.0, and goes away by
  itself from 1.0 (`Beta.isBeta(version:)` in ScrunchCore). A version that it cannot read shows no
  badge. There is no setting and no release-script step.
- It is quiet: "Beta" in caption 2 semibold, tint text on a light tint capsule
  (`.tint.quinary`), padding 6 × 1. It is not glass and not a button. It links nowhere.
- With Increase Contrast it gets a 1 pt tint outline. The tint has a shade for each mode, so light
  and dark mode both work.
- In the menu and About, VoiceOver reads it with the name: "Scrunch, Beta".

## Where the mockups differ

The approved mockups came before these changes. Build from this note, not from the mock, in these places:

- **Menu.** Add "History…" (⌘Y) after Recent (#24). Add "Check for Updates…" before "Settings…" (#4).
- **Beta badge.** The mockups have none. Add it to the menu bar panel, About and the onboarding
  welcome step while the version is below 1.0 (#80).
- **Onboarding privacy step.** "No network" is now "No uploads", with the "Check for updates automatically" checkbox (#4).
- **Settings > General.** Add "Show in menu bar" (on) and "Show in Dock" (off), with the line about how to get back (#23).
- **Settings > Advanced.** "Keep originals for: 7 days" is replaced by "Keep history" and "Maximum stored" (#24).
- **Onboarding finish.** Tell the user to choose "Always Allow", not "Allow" (#22).
- **History rows** show the format; the mock's Recent rows do not.
- **Color.** The mockups use the system blue. The app uses the marigold tint instead (#173): see
  Color. Recent rows have Copy, and Restore before it only for a file Scrunch wrote (#178);
  Restore Original is also in every row's right-click menu.
- **Settings > Quality cards.** The mock's cards still show the old synthetic sizes. The measured sizes in the Quality section of this note win.

## Copy rules

- Use plain words from the user's side: copy, paste, shrink, smaller, clipboard, original. Do not use engine words (quantize, encode, SSIM) outside Advanced.
- Use short sentences and active voice: "Another app uses this shortcut." Not "The shortcut could not be registered."
- Menu items and buttons use title case: "Optimize Clipboard", "Pause Automatic Mode", "Restore Original". Descriptions use sentence case.
- Add "…" when an item opens more UI: "Settings…", "Choose Another Hotkey…", "Edit…".
- Sizes: "2.4 MB → 380 KB". Use `FileSize.string` (`ByteCountFormatter`, `.file` style), which writes "KB" as in these examples. Percent change uses a true minus: "−84%".
- Times in Recent: "just now", "12 min ago", "1 hr ago".
- Skip reasons: "Skipped: <reason>", for example "Skipped: password manager".
- An error names the problem first, then the fix.

## Icon rules

- **App icon (B1).** A frosted glass pane pinched at the sides, with a faint dashed outline of its original size, on a marigold-to-tangerine tile.
- One 1024 × 1024 master on the macOS 26 grid: an 824 × 824 tile at offset 100, corner radius 185. Scale it down; do not redraw it for small sizes.
- The pinch must read at 32 px. At 16 px only the tile and the pane outline show. That is expected.
- The icon is provisional until the branding pass at the end of the roadmap.
- **Menu bar glyph.** The pinched-rectangle outline from `icon/menubar-glyph.svg`. It is a template image (`isTemplate = true`, or "Render As: Template Image" in the asset catalog). macOS colors it. Do not add color.
- An 18 pt canvas. The SVG draws the pane on a 36-unit grid with a 2.8-unit stroke (1.4 pt at 18 pt). The app scales the pane to 14 pt across, stroke included, the optical size of the system menu bar symbols. It redraws the glyph for each backing scale and snaps the stroke and the straight edges to whole pixels: 1 px at 1x, 3 px at 2x. A 1.4 pt stroke falls between pixels and blurs at 1x; 2 px at 1x is too heavy and closes the pinch.
- States: normal; highlighted while the menu is open (system draws this); dimmed when automatic mode
  is paused; working, which fills from the bottom, during a run (#64, #72); full while a drag of
  files Scrunch can shrink is over the icon (#104). The drag-over highlight crossfades in and out
  with system motion: a Core Animation fade on the icon's window at the default duration. With
  Reduce Motion it changes at once. While such a drag is over the icon, the highlight replaces a
  running run's fill progress; the progress shows again when the drag leaves. A drag with no
  file Scrunch can shrink (text, a folder) leaves the glyph as it is. `MenuBarExtra` gives
  no status bar button, so `appearsDisabled` is not available: the glyph is drawn at 50% opacity,
  or 70% with Increase Contrast, and redrawn when that setting changes. The fill is drawn into the
  image, clipped to the pane's outline, in whole pixel rows inside the stroke. The run's fill
  is a state the glyph is drawn in, not an animation: the label's image is drawn again only
  when the next row is due, about every 45 ms at 2x. The glyph stays normal when the hotkey is
  unavailable.

## Accessibility

- **Reduce Motion.** The capsule fades in place. It does not drop. The drop zone appears and goes
  without the materialize effect, does not grow on hover, and moves at once (#104). System
  animations follow the setting by themselves; do not override them. The working glyph is half
  filled for the whole run and does not fill as time passes (#72).
- **Reduce Transparency and Increase Contrast.** Native glass adapts. Do not hard-code opacity or borders that break this. Check both settings on every screen.
- **VoiceOver.** Give each size number a full label. Read "2.4 MB → 380 KB (−84%)" as "Shrunk from 2.4 megabytes to 380 kilobytes, 84 percent smaller". Do not let VoiceOver read the arrow or the minus sign.
- When the capsule shows, post an announcement with the same label. While VoiceOver focus is on the capsule, keep it open, as with hover.
- The Compare divider is an adjustable element. The arrow keys move it.
- Do not use color as the only signal. The paused state also changes the status line text. Warnings have a symbol and text.
- Everything works with the keyboard: menu, capsule buttons, Settings, onboarding.
