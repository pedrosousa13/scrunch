#!/usr/bin/env bash
# Makes the sound fixtures of #139 with ffmpeg and flac (brew install ffmpeg flac), in the folder
# given:
#   song.wav    1 s of a 440 Hz tone with pink noise, 44.1 kHz stereo, 16-bit, with RIFF INFO
#               tags (title, artist, album, track).
#   song.aiff   the same sound with an ID3 chunk: the same tags and a 256x256 JPEG cover.
#   song.flac   the same sound with Vorbis comments (the same tags and LOCATION=Lisbon) and the
#               cover as a FLAC picture.
#   silence.flac 1 s of silence with no tags and no padding: AAC cannot make it smaller.
# With a second folder, it also makes the seeds of the audio_input fuzz target there: tiny.wav,
# tiny.aiff and tiny.flac, 10 ms of the tone with the tags and a 16x16 JPEG cover.
# Usage: make-audio.sh <folder> [<corpus folder>]
set -euo pipefail
out="$1"
corpus="${2:-}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ff=(ffmpeg -hide_banner -loglevel error -y -fflags +bitexact)
tags=(-metadata title="Test Tone" -metadata artist="Scrunch" -metadata album="Fixtures" -metadata track="3")
"${ff[@]}" -f lavfi -i "sine=frequency=440:duration=1:sample_rate=44100" \
  -f lavfi -i "anoisesrc=d=1:c=pink:r=44100:a=0.1:seed=139" \
  -filter_complex "[0][1]amix=inputs=2,aformat=channel_layouts=stereo" \
  -c:a pcm_s16le -flags +bitexact "${tags[@]}" "$out/song.wav"
"${ff[@]}" -f lavfi -i "testsrc2=size=256x256:rate=1" -frames:v 1 -q:v 1 "$work/cover.jpg"
"${ff[@]}" -i "$out/song.wav" -i "$work/cover.jpg" -map 0:a -map 1 -c:a pcm_s16be -c:v copy \
  -disposition:v attached_pic -write_id3v2 1 "${tags[@]}" "$out/song.aiff"
"${ff[@]}" -i "$out/song.wav" -i "$work/cover.jpg" -map 0:a -map 1 -c:a flac -c:v copy \
  -disposition:v attached_pic "${tags[@]}" -metadata LOCATION="Lisbon" "$out/song.flac"
"${ff[@]}" -f lavfi -i "anullsrc=r=44100:cl=stereo" -t 1 -f s16le "$work/silence.raw"
flac --silent --force --best --no-padding --endian=little --sign=signed --channels=2 --bps=16 \
  --sample-rate=44100 -o "$out/silence.flac" "$work/silence.raw"

if [[ -n "$corpus" ]]; then
  "${ff[@]}" -f lavfi -i "testsrc2=size=16x16:rate=1" -frames:v 1 "$work/tiny.jpg"
  "${ff[@]}" -i "$out/song.wav" -t 0.01 -c:a pcm_s16le -flags +bitexact "${tags[@]}" "$corpus/tiny.wav"
  "${ff[@]}" -i "$out/song.wav" -i "$work/tiny.jpg" -t 0.01 -map 0:a -map 1 -c:a pcm_s16be -c:v copy \
    -disposition:v attached_pic -write_id3v2 1 "${tags[@]}" "$corpus/tiny.aiff"
  "${ff[@]}" -i "$out/song.wav" -i "$work/tiny.jpg" -t 0.01 -map 0:a -map 1 -c:a flac -c:v copy \
    -disposition:v attached_pic "${tags[@]}" -metadata LOCATION="Lisbon" "$corpus/tiny.flac"
fi
