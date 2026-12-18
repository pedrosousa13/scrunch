# Scrunch

Scrunch makes images and videos (MP4 and MOV) on the clipboard smaller, keeping how they look and
removing metadata that the user did not choose to keep.

## Language

### Metadata

**Metadata**:
Data in an image or video file that is not its pixels, its video and audio samples, its **Color
profile** or a video's **Preferred transform**, such as EXIF, XMP, IPTC, comments, content
credentials and a movie's metadata items.
_Avoid_: Tags (those are Finder **Tags**), properties

**Location**:
The **Metadata** that tells where an image or a video was made: GPS data, in EXIF, XMP or any
other block, and a video's location items: the QuickTime metadata location keys, the user data
location ("©xyz"), the 3GPP location and the common location key (#125). In a sound file (#139),
the LOCATION tag: a FLAC's Vorbis comment, or an ID3 user text tag of that name.
_Avoid_: GPS, geotag, position

**Orientation**:
The EXIF value that tells how to turn the stored pixels to show the image upright. It is always kept, whatever the **Metadata policy**.
_Avoid_: Rotation

**Preferred transform**:
The transform a video track stores (AVFoundation's `preferredTransform`) that tells how to turn
the stored frames to show the video upright. It is the video's own, not the EXIF **Orientation**,
and not **Metadata**: Scrunch always keeps it (#125).
_Avoid_: Rotation, orientation (for a video)

**Metadata policy**:
The two settings that decide which **Metadata** an output keeps: **Remove location** and **Keep other metadata**.
_Avoid_: Privacy settings, strip mode

**Remove location**:
The **Metadata policy** setting that removes the **Location**. On by default. When on, a block that may hold a **Location** goes too. A block that Scrunch does not read, such as C2PA content credentials or a PNG chunk it does not know, counts as such a block. A JPEG comment or a PNG text chunk counts as such a block only when its text contains "GPS".
_Avoid_: Strip GPS

**Keep other metadata**:
The **Metadata policy** setting that keeps all **Metadata** except the **Location** and the **Orientation**, which follow their own rules. Off by default. One exception: the XMP of an **HDR image** JPEG keeps all but its **Location** even when this setting is off, because the gain map's own settings are in the XMP. For the same reason, the EXIF maker note of an **HDR image** JPEG with an Apple gain map is kept too: it holds the gain map's headroom.
A PDF (#134) keeps less even with this setting on: only the title, author, subject, keywords and
creator of its document information. Ghostscript drops the PDF's XMP and its other document
information keys, writing new XMP from those five.
_Avoid_: Keep EXIF, keep all

**Sound tags**:
The **Metadata** of a WAV, AIFF or FLAC file (#139): its title, artist, album, track number and
cover art, which a shrunk sound always keeps, and its date, genre and comment, which follow **Keep
other metadata**. Its **Location** follows **Remove location**. The cover art is shrunk at the run's
preset.
_Avoid_: ID3 (one of the ways a file stores them), Finder **Tags**

### Color

**Color profile**:
The data that tells what colors the pixel values stand for: an ICC profile, or the PNG color chunks. It is not **Metadata** and is always kept.
_Avoid_: Color space, ICC

**HDR image**:
An image with more brightness range than SDR: a JPEG with a gain map, or a PNG whose **Color
profile** has a PQ or HLG transfer or states its light levels. Scrunch never flattens one to SDR
without saying so. The final result of an HDR JPEG re-encodes its base image and its gain map
separately and puts them back together with their gain map settings, so it is smaller and still HDR
(#171). The first result, and a final result that cannot be made that way or is not smaller, keeps
the JPEG's size and every byte of its images: the **Metadata** that the **Metadata policy** removes
is overwritten with zeros or spaces where it is. When that **Metadata** takes the gain map or its
settings with it, Scrunch reports that the image lost its HDR. An HDR HEIC or AVIF (a gain map, or a
PQ or HLG profile) stays as it is, "Skipped: HDR image": Scrunch cannot encode it again and keep its
HDR (#161, #163). So does a TIFF with a gain map or a PQ or HLG profile (#164).
_Avoid_: Wide-range image

### Files

**User file**:
A file of the user's that Scrunch writes a shrunk image or video over, in place: from a drop,
Shrink with Scrunch (the Finder Service) or a watched folder, with "Save shrunk files" in place, or
from the **scrunch command** with no `--output`. A file saved in another format (#159) is a new
file beside it, from the scrunch command too (#256). A shrunk video keeps its container: a .mov
stays a .mov, an .mp4 an .mp4 (#125). A file copied to the clipboard is not a user file: Scrunch
never writes over it.
_Avoid_: Source file, input file

**Shrink with Scrunch**:
The Finder Service that shrinks the selected PNG, JPEG, HEIC, WebP, AVIF, TIFF and GIF files, MP4
and MOV videos (#125), WAV, AIFF and FLAC sounds and PDF files (#134), as a drop on the menu bar
icon does, in place or into the output folder, from Finder's right-click menu, the Services menu
or ⌘⇧J. Settings > General can turn it off; macOS still lists it then, and it shrinks nothing.
"Shrink with Scrunch Debug" in the Debug build.
_Avoid_: Quick Action, Finder extension

**Backup**:
The original bytes of a **User file**, saved in the app's container before Scrunch writes over the
file, with a bookmark to the file and its size, modification date and a hash of its bytes as
Scrunch left it (#110). Restore writes the original back into the file only while the file is
unchanged; otherwise it puts the original on the clipboard as a new file. A backup goes with its
History entry. A file saved in place in another format (#159) is a new file beside its original,
under the same name with the new extension; the original goes to the backup and is removed. Its
backup keeps the original's name, and Restore puts the original back under it and removes the
new file. A file the **scrunch command** shrinks in place has a backup of the command's own (#256),
in `~/Library/Application Support/Scrunch/CommandBackups/<application group>`, one folder per
build's application group, which the app cannot reach: History keeps only its id and the file's
path, its Restore shows `scrunch restore '<path>'`, and the command prunes the backups History no
longer uses.
_Avoid_: Undo copy, snapshot

**Downscale**:
What the result capsule's minus button, "Make Smaller", does (#116). Each press makes the last
result smaller in pixels, from its original: 75%, 50%, then 10 points less down to 10% of the
original's width and height. The image is optimized at the run's preset, in its format, and
replaces the result where it went: the clipboard, the **User file**, or the new file in the
**Output folder**. Undo puts the original back. Keys 1 to 9, while the pointer is over the
capsule, downscale the same way to 10% to 90% (#117). A video result that is not HDR, shrunk or
left as it is (#129), is downscaled the same way: the decoder helper encodes the original video
again at the run's preset, each side rounded down to an even number, with its sound and length.
_Avoid_: Scale down, downsample, shrink (a **Downscale** is a shrink in pixels, not in bytes)

**Crop**:
What the result capsule's "Crop" menu does (#118). The user picks a ratio (16:9, 4:3, 1:1 or
9:16), and the largest centred part of the original with that ratio, as the image shows, is kept
and optimized at the run's preset, in its format, at the share of the size a **Downscale**
reached. The result replaces the last one where it went: the clipboard, the **User file**, or the
new file in the **Output folder**. Undo puts the original back. A video result is cropped the
same way (#129), as a video **Downscale** is.
_Avoid_: Trim, aspect fit

**Fit under**:
What the result capsule's "Fit under" menu does (#121). The user picks a size (1 MB, 8 MB, 10 MB
or 25 MB), and the original is shrunk again, in its format, to at most that size: first at
lower quality, from the run's preset down, then, only when the lowest quality is still too
large, in a **Downscale**'s smaller sizes. Each size starts again from the run's own result.
The result replaces the last one where it went: the clipboard, the **User file**, or the new
file in the **Output folder**. Undo puts the original back. It also works on a WebP or AVIF
result of a PNG or JPEG original, after **Convert** or from Settings > Formats (#246): the result
as **Convert** makes it first, then lower WebP or AVIF quality, then smaller sizes, in that format.
A PDF the drop shrank, or left as it is as already optimal, gets the same menu (#136): its
original is shrunk again from the run's preset down, its images first at lower quality, then at
lower resolution (300 down to 72 dpi); text and vectors stay as they are. A signed PDF gets it
only when it was shrunk anyway.
_Avoid_: Target size, size cap, compress to size

**Convert**:
What the result capsule's "Convert" menu does (#122). The user picks a format (WebP, AVIF, JPEG
or PNG, not the result's own), and the original is converted to it at the run's preset, with
the conversion a file saved in another format in Settings > Formats gets (#159), at the share
of the size a **Downscale** reached and with the last **Crop**. The result replaces the last
one where it went: the clipboard, in the new format; the **User file**, under the new extension
beside its original, which goes to the **Backup**; or the new file in the **Output folder**,
under the new extension. Undo puts the original back. A **Downscale**, a **Crop** and **Fit
under** after it keep the new format. An MP4 or MOV dropped or sent as a file, shrunk or left
as it is, converts to GIF (#126), when it is at most 60 s, or to WebM (#130), however long.
For a GIF its original video becomes an animated GIF that loops forever, at most 15 frames a
second and 800 pixels on its longest side, never upscaled, with no sound, at the run's preset.
For a WebM it becomes AV1 video (rav1e) with every frame, at its size, and Opus sound (none
when the video has none), at the run's preset. An HDR video's GIF or WebM is SDR, and the
capsule says so. Either is saved as above; Undo puts the original video back and removes it.
_Avoid_: Export, save as, transcode

**Remove audio**:
What the result capsule's "Remove audio" button does (#127), for a video result that has at
least one audio track, shrunk or left as it is, dropped, sent or copied. The decoder helper
writes the result again in its container without its audio tracks, the video track's samples
copied as they are, with what the **Metadata policy** keeps. The new file replaces the result where
it went: the **User file**, the new file in the **Output folder**, or the copy on the clipboard.
A video left as it is gets a **Backup** of its own. Undo puts the original back.
_Avoid_: Mute, strip audio

**Maximum size**:
The setting in Settings > Advanced that caps the longest side of every image Scrunch shrinks
(#119): Off (the default), 1280, 1920, 2560 or 3840 pixels. An image whose longest side, as it
shows upright, is over it is resized so that side is the limit, its aspect ratio kept, then
optimized at the preset; it gets no first result, so the clipboard never holds it over the limit.
The capped image replaces the original even when it is not smaller in bytes. An image at or under
it is never upscaled. An HDR, animated, multi-page or CMYK image, which Scrunch does not resize,
keeps its size. A **Downscale**, a **Crop** and **Fit under** start from the capped result.
_Avoid_: Max dimension, resolution cap

**Output folder**:
The folder the user chooses in Settings > General > Save shrunk files (#109). A shrunk file is
written there as a new file under its original's name, with " 2", " 3" and so on when the name is
taken; the original is not touched, so it needs no **Backup**. Restore deletes the new file,
except when the user edited, renamed or moved it since: then it is the user's, and stays. A
folder in the Trash counts as not found. Scrunch remembers it while files are saved in place:
⌘ held at a drop saves there (#209).
_Avoid_: Destination folder, export folder

**Watched folder**:
A folder the user adds in Settings > General > Watched folders (#108). A new PNG, JPEG, HEIC, WebP,
AVIF, TIFF, GIF or PDF (#134) file, WAV, AIFF or FLAC sound (#139), or MOV video (#124), at its
top level (not hidden, not in a subfolder) shrinks in place like a drop, once it is complete: its
size has not changed for 1 s for an image or sound, or 5 s for a MOV, so a screen recording still
being written waits. A MOV must also start with a MOV's bytes; an MP4 or other video is left
alone. A MOV whose first bytes cannot be read yet is read again at each check; after a minute,
only once a minute, until they say what it is. "Watch Screenshots Folder…", in
Settings and onboarding, adds one with the picker at the Desktop (#124).
Files already there when Scrunch starts watching are left alone, and so are files that come while
automatic mode is paused. A file with a matching **Shrunk mark** is skipped with no capsule,
whatever "Skip files Scrunch already shrank" says. So is an original that Restore puts back beside
a converted file (#159), until the user changes that original. A digitally signed PDF is skipped
with no capsule, and History lists the skip (#135). Each folder can have its own preset
and output format (#144); at Default, the folder follows Settings.
_Avoid_: Hot folder, monitored folder, inbox

**Tags**:
The Finder labels of a file, such as Red or Work: file system attributes, not **Metadata**, and
not in the image's bytes. With "Keep file dates and tags" on, a **User file** Scrunch writes keeps
its Tags, its created and modified dates and its Date Added (#110); the **Metadata policy** does
not decide them. A new file in the **Output folder** gets its original's Tags and created and
modified dates; its Date Added is its own. Image keywords in EXIF, XMP or IPTC are **Metadata**,
not Tags.
_Avoid_: Labels, keywords, file metadata

**Shrunk mark**:
An extended attribute Scrunch puts on each file it writes (#115): a **User file** in place, a new
file in the **Output folder**, a file converted to another format beside its original (#159), or
the shrunk copy of a file copied to the clipboard. It records the
file's size and modification date right after the write, and nothing else: no name, path, app or
user data. A file whose mark still matches is skipped ("Skipped: already shrunk") unless "Skip
files Scrunch already shrank" is off. A file edited since no longer matches. Restore removes the
mark. An original that Restore puts back beside a converted file gets a separate restored
attribute with the same record, so a watched folder does not convert it again; a drop still
shrinks it. It is not **Metadata**.
_Avoid_: Tag, flag, optimized marker

### Clipboard

**App rule**:
A rule in Settings > Apps for one app, by bundle ID. "Copied from" matches the app in front at copy
time: Optimize, Skip or a preset. "Pasted into" matches the **Paste target**: a preset only, used
for that paste (#21). An app has at most one rule of each kind. A "Pasted into" rule can also
halve a Retina screenshot (a PNG at 144 dpi) when pasted (#120).
_Avoid_: Per-app setting, app profile

**Paste target**:
The app in front when an app reads Scrunch's promised image from the clipboard. macOS does not say
which app reads, so the frontmost app is taken. Kept in memory only, never stored, logged or shown.
_Avoid_: Destination app, receiving app

### Other processes

**Local interface**:
The one way another process of the user's shrinks files with the running app (#141): an XPC
interface reached through the broker, a launch agent in the app's bundle, registered only while the
user has "Allow the scrunch command" on in Settings > Advanced. The caller opens each
file and passes its handle, so the app gets no access to a path. A caller may also send a path for
History only (#256), which gives no access. The **scrunch command** and the **MCP server** use
it, and so can another app (`docs/local-interface.md`). **URL actions** do not.
_Avoid_: API, server, daemon

**scrunch command**:
The command-line tool in `Scrunch.app/Contents/Helpers` (#141): `scrunch [--preset <name>]
[--output <folder>] [--force] <file>...`. It shrinks each file through the **Local interface**, in
place or as a new file in the folder, and prints one JSON object. It skips a file with a matching
**Shrunk mark** unless `--force`. In place, it keeps a **Backup** of its own first, saves a file in
the preset's output format under the new extension, and keeps the file's dates when "Keep file
dates and tags" is on (#256). `scrunch restore <file>...` puts back the newest backup of each
file, without the app. Homebrew links it onto the PATH; Settings > Advanced shows where it is.
_Avoid_: CLI (in text for users), terminal tool

**MCP server**:
`scrunch mcp` (#146): the **scrunch command** run as a Model Context Protocol server for AI
agents, over its standard input and output only, with no network listener. Its tools `shrink`,
`convert` and `resize` take paths and the command's options and return the command's JSON, and
`get_settings` returns the settings that apply, read only. It goes through the **Local
interface**, as requests from an agent, which the app answers only while "Allow AI agents (MCP)"
is on in Settings > Advanced; off by default, and it needs "Allow the scrunch command".
_Avoid_: AI API, agent server, plugin

**Shortcuts actions**:
Shrink Files, Convert Files and Resize Images (#142): App Intents that the Shortcuts app and
Spotlight run in Scrunch, with no window. Each takes the images Shortcuts gives it and returns new
files: shrunk at Settings' preset or the one given, never larger; converted to WebP, AVIF, JPEG or
PNG at Settings' preset, even when larger; or resized to a longest side in pixels or a percentage
of the size, never larger. They shrink as a drop does, with the **Metadata policy**, and show in
History with no **Backup**. Nothing is written over a file. A file that Scrunch does not take, a
sound, a GIF to convert, an image already at or under the size asked or that the engine does not
resize, or a file not changed, comes back as it was and is listed as skipped. Not the **Local
interface**: they run in the app's own process.
_Avoid_: Intents (in text for users), automations, recipes

**URL actions**:
The `scrunch://` URLs another app or a script opens to drive Scrunch (#147), each run as the menu
runs it, with no prompt: `shrink-clipboard` (Optimize Clipboard, with Undo in the capsule), `pause`
and `resume` (automatic mode) and `settings`. A URL carries no file path: the sandboxed app has no
access to a path a URL names, so another app shrinks files through the **Local interface**. A URL
with anything after the action, such as a path, a query or a fragment, or with an unknown action,
does nothing and is logged. The Debug build's scheme is `scrunch-debug`. Not the **Local
interface**.
_Avoid_: Deep links, URL API, x-callback-url
