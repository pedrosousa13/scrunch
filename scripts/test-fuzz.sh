#!/usr/bin/env bash
# Tests scripts/fuzz.sh (#249): it runs every fuzz target even when one fails, then exits
# non-zero and names the failed targets. cargo is a stub that records each target it is asked to
# fuzz and fails for the one in FAIL_TARGET; nothing here builds or fuzzes.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
# cargo +nightly fuzz run --target-dir <dir> <target> ...: the target is the sixth argument.
# Every other cargo command, such as the lockfile check's cargo metadata, passes.
cat >"$tmp/bin/cargo" <<STUB
#!/usr/bin/env bash
if [[ "\$2 \$3" == "fuzz run" ]]; then
  echo "\$6" >>"$tmp/ran"
  [[ "\$6" != "\${FAIL_TARGET:-}" ]]
fi
STUB
chmod +x "$tmp/bin/cargo"

# run_fuzz [FAIL_TARGET]: runs fuzz.sh with the stub; sets status and out.
run_fuzz() {
  rm -f "$tmp/ran"
  status=0
  out="$(PATH="$tmp/bin:$PATH" SCRUNCH_BUILD_ROOT="$tmp/root" FAIL_TARGET="${1:-}" \
    scripts/fuzz.sh 1 2>&1)" || status=$?
}

all="$(printf '%s\n' untrusted_input gif_input audio_input pdf_input)"

run_fuzz untrusted_input
if [[ "$(cat "$tmp/ran" 2>/dev/null)" == "$all" ]]; then
  pass "every target runs when untrusted_input fails"
else
  flunk "with untrusted_input failing, the targets that ran were: $(cat "$tmp/ran" 2>/dev/null)"
fi
if [[ "$status" -ne 0 ]]; then
  pass "fuzz.sh exits non-zero when a target fails"
else
  flunk "fuzz.sh exited 0 although untrusted_input failed"
fi
if grep -q 'untrusted_input' <<<"$(grep -i fail <<<"$out")"; then
  pass "the output names the failed target"
else
  flunk "the output does not name untrusted_input as failed: $out"
fi

run_fuzz
if [[ "$status" -eq 0 && "$(cat "$tmp/ran" 2>/dev/null)" == "$all" ]]; then
  pass "fuzz.sh runs every target and exits 0 when all pass"
else
  flunk "with every target passing, fuzz.sh exited $status: $out"
fi

exit "$fail"
