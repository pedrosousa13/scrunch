#!/usr/bin/env bash
# Fails when Swift code outside the decoder helper calls an API that parses image, PDF or video
# bytes (#156), so untrusted files decode only in the sandboxed helper. Each match is printed as
# file:line. Comment lines do not count. A line opts out only with a trailing comment that
# names the issue that allowed it, for example: // decode-allowed #123
# Test code is not checked: it never ships and decodes only its own fixtures.
# Usage: check-decode-sources.sh [repo root, default: this repo]
set -euo pipefail

root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"

# The calls that decode, as Perl regular expressions. This is the one list; add new ones here.
# $init matches what may sit between a type and its argument list: spaces, line breaks and .init,
# as in NSImage (data:, NSImage.init(data: or .map(NSImage.init(data:)).
init='\s*(?:\.\s*init)?\s*\(\s*'
calls=(
  "NSImage${init}(?:data|contentsOf)"
  "NSBitmapImageRep${init}data"
  'CGImageSourceCreate'
  "PDFDocument${init}"
  "AVURLAsset${init}"
  "AVAsset${init}url"
)
# The helper targets, where decoding belongs, and the test code (targets and fixture scripts).
excluded='^(app/(Decoder|Sources/ScrunchDecoderService|Tests|IntegrationTests)|engine/tests)/'
# Calls the check allows, as "<file> <text on the line>", each with the issue that allowed it.
# #156: AppIcon loads Scrunch's own bundled AppIcon.icns, never a user file.
allowed_calls=(
  'app/Sources/ScrunchCore/AppIcon.swift NSImage.init(contentsOf:)'
)

# Without this, a root that is not a git repo would list no files and pass.
git -C "$root" rev-parse --git-dir >/dev/null
# One Perl run over every Swift file outside the excluded targets. A match may span lines; it
# is reported at the line where it starts, and that line decides whether it is a comment or
# ends with an opt-out (a trailing comment, so one inside a string literal does not count).
# shellcheck disable=SC2016 # the Perl program is literal
hits="$(cd "$root" && git ls-files -z -- '*.swift' | tr '\0' '\n' | grep -vE "$excluded" \
  | tr '\n' '\0' | PATTERN="$(IFS='|'; echo "${calls[*]}")" xargs -0 perl -0777 -ne '
    while (/\b(?:$ENV{PATTERN})/g) {
      my $start = $-[0];
      my $line = 1 + (substr($_, 0, $start) =~ tr/\n//);
      my $from = rindex($_, "\n", $start - 1) + 1;
      my $to = index($_, "\n", $start);
      my $text = substr($_, $from, ($to < 0 ? length : $to) - $from);
      next if $text =~ m{^\s*//} || $text =~ m{//\s*decode-allowed #[0-9]+[^"]*$};
      print "$ARGV:$line: $text\n";
    }' || true)"

kept=""
while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  for entry in "${allowed_calls[@]}"; do
    [[ "$hit" == "${entry%% *}:"* && "$hit" == *"${entry#* }"* ]] && continue 2
  done
  kept+="$hit"$'\n'
done <<<"$hits"
hits="${kept%$'\n'}"

if [[ -n "$hits" ]]; then
  printf '%s\n' "$hits" | sed 's/^/FAIL: decoding outside the decoder helper: /'
  echo "Decode in the helper, or end the line with // decode-allowed #<issue>."
  exit 1
fi
echo "no decoding calls outside the helper: ok"
