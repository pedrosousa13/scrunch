#!/usr/bin/env bash
# Checks a Sparkle appcast before it is deployed: the file is well-formed XML, it has at least
# one enclosure, and every enclosure carries a non-empty sparkle:edSignature. Run by
# .github/workflows/appcast.yml on the appcast attached to a published release.
#
# Usage: scripts/release/check-appcast.sh <appcast.xml>
set -euo pipefail

die() {
  echo "check-appcast.sh: $*" >&2
  exit 1
}
[[ $# -eq 1 && -n "$1" ]] || { echo "Usage: scripts/release/check-appcast.sh <appcast.xml>" >&2; exit 2; }
file="$1"
[[ -f "$file" ]] || die "no such file: $file"
command -v xmllint >/dev/null || die "xmllint is missing"

xmllint --noout "$file" 2>/dev/null || die "$file is not well-formed XML"

sparkle_ns=http://www.andymatuschak.org/xml-namespaces/sparkle
enclosures="//*[local-name()='enclosure']"
signature="@*[local-name()='edSignature' and namespace-uri()='$sparkle_ns' and normalize-space(.) != '']"
count() { xmllint --xpath "count($1)" "$file"; }
[[ "$(count "$enclosures")" -gt 0 ]] || die "$file has no enclosure, so no sparkle:edSignature"
unsigned="$(count "${enclosures}[not(${signature})]")"
[[ "$unsigned" -eq 0 ]] || die "$file has $unsigned enclosure(s) with no sparkle:edSignature"
echo "ok: $file is well-formed and every enclosure carries a sparkle:edSignature"
