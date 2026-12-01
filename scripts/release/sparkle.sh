#!/usr/bin/env bash
# Every call release.sh makes to Sparkle's generate_keys and sign_update, in one place, so each
# one names the keychain account that holds the EdDSA key (#26). The key is shared with the
# maintainer's barista app and lives in the login keychain under account "barista"; a call
# without --account would use Sparkle's default account, which holds no key. See
# docs/security/sparkle-key.md. Nothing here reads, exports or writes the private key.
#
# Usage: scripts/release/sparkle.sh <Sparkle bin folder> <action> <argument>
#   check-key <public key>   the keychain key's public half equals <public key>
#   sign-update <file>       signs <file>, verifies the signature, prints it
#   sign-appcast <file>      embeds a signature in the appcast <file> and verifies it
set -euo pipefail

sparkle_account=barista

die() {
  echo "sparkle.sh: $*" >&2
  exit 1
}
usage() {
  echo "Usage: $0 <Sparkle bin folder> check-key|sign-update|sign-appcast <argument>" >&2
  exit 2
}

[[ $# -eq 3 ]] || usage
bin="$1" action="$2" target="$3"
generate_keys=("$bin/generate_keys" --account "$sparkle_account")
sign_update=("$bin/sign_update" --account "$sparkle_account")

case "$action" in
  check-key)
    # -p prints the public key of the existing key; it never makes one.
    keychain_key="$("${generate_keys[@]}" -p 2>/dev/null)" \
      || die "cannot read the Sparkle key in the login keychain under account $sparkle_account: the key is missing or keychain access was refused. If it is missing, restore it from the maintainer's offline backup with: $bin/generate_keys --account $sparkle_account -f <backup file> (docs/security/sparkle-key.md)"
    [[ "$keychain_key" == "$target" ]] \
      || die "the Sparkle key in the login keychain under account $sparkle_account (public key $keychain_key) is not SPARKLE_PUBLIC_ED_KEY $target; updates signed with it would be rejected"
    ;;
  sign-update)
    signature="$("${sign_update[@]}" -p "$target")" || die "sign_update failed on $target"
    "${sign_update[@]}" --verify "$target" "$signature" >/dev/null \
      || die "the EdDSA signature of $target does not verify"
    echo "$signature"
    ;;
  sign-appcast)
    # The app requires a signed feed (SURequireSignedFeed): sign_update embeds the signature.
    "${sign_update[@]}" "$target" || die "sign_update failed on the appcast"
    "${sign_update[@]}" --verify "$target" >/dev/null || die "the appcast signature does not verify"
    ;;
  *) echo "sparkle.sh: unknown action: $action" >&2; usage ;;
esac
