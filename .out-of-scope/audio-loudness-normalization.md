# Audio loudness normalization

Scrunch does not normalize audio loudness (for example to -14 or -16 LUFS for streaming).

## Why this is out of scope

Loudness normalization changes how audio sounds; it does not make the file smaller. It needs a
target to choose and is an audio-production task. The product bar is to stay as simple as
competitors (#211): Scrunch's audio work is about shrinking and converting files, with no extra
controls that only a few users need.

## Prior requests

- #140: "Normalize audio loudness for streaming"
