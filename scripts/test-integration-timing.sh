#!/usr/bin/env bash
# Tests the command the Timing step of scripts/test.sh gives scripts/timing-step.sh for the
# integration timing suites (#195): with a build root that has a space in its path, the command
# deletes only the old result bundle and passes xcodebuild the whole paths. xcodebuild is a stub
# that records its arguments; nothing here builds.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
root="$tmp/with space/root"
mkdir -p "$root/IntegrationTimingTests.xcresult" "$tmp/with/keep" "$tmp/bin"
# A root with an unquoted space would split into "$tmp/with" and "space/root".
cat >"$tmp/bin/xcodebuild" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$tmp/args"
STUB
chmod +x "$tmp/bin/xcodebuild"

# The same command scripts/test.sh builds, run the way scripts/timing-step.sh runs it.
printf -v command '%q ' scripts/integration-timing-tests.sh ATimingTests BTimingTests
if out="$(PATH="$tmp/bin:$PATH" SCRUNCH_BUILD_ROOT="$root" bash -c "$command" 2>&1)"; then
  pass "the integration timing command runs"
else
  flunk "the integration timing command failed: $out"
fi
if [[ -d "$tmp/with/keep" && ! -e "$root/IntegrationTimingTests.xcresult" ]]; then
  pass "it deletes the old result bundle in a root with a space, and nothing else"
else
  flunk "with the root '$root', it deleted the wrong folder"
fi
if grep -qxF -- "$root/DerivedDataTests" "$tmp/args" 2>/dev/null \
  && grep -qxF -- "$root/IntegrationTimingTests.xcresult" "$tmp/args" \
  && grep -qxF -- "-only-testing:ScrunchIntegrationTests/BTimingTests" "$tmp/args"; then
  pass "xcodebuild gets the whole paths and every suite"
else
  flunk "xcodebuild got: $(cat "$tmp/args" 2>/dev/null)"
fi

exit "$fail"
