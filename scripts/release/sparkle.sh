#!/usr/bin/env bash
# Every call release.sh makes to Sparkle's generate_keys and sign_update, in one place, so each
# one names the keychain account that holds the EdDSA key (#26). release.sh names the account
# (sparkle_account) and passes it here; a call without --account would use Sparkle's default
# account, which holds no key. See docs/security/sparkle-key.md. Nothing here reads, exports or
# writes the private key.
#
# Usage: scripts/release/sparkle.sh <Sparkle bin folder> <keychain account> <action> <argument>
#   check-key <public key>   the keychain key's public half equals <public key>
#   sign-update <file>       signs <file>, verifies the signature, prints it
#   sign-appcast <file>      embeds a signature in the appcast <file> and verifies it
set -euo pipefail

die() {
  echo "sparkle.sh: $*" >&2
  exit 1
}
usage() {
  echo "Usage: $0 <Sparkle bin folder> <keychain account> check-key|sign-update|sign-appcast <argument>" >&2
  exit 2
}

[[ $# -eq 4 && -n "$2" ]] || usage
bin="$1" account="$2" action="$3" arg="$4"
generate_keys=("$bin/generate_keys" --account "$account")
sign_update=("$bin/sign_update" --account "$account")

case "$action" in
  check-key)
    expected_key="$arg"
    # -p prints the public key of the existing key; it never makes one. Its error text, if any,
    # goes into the message; on success the key is the last line it prints.
    output="$("${generate_keys[@]}" -p 2>&1)" \
      || die "cannot read the Sparkle key in the login keychain under account $account: the key is missing or keychain access was refused (generate_keys said: ${output:-nothing}). If it is missing, restore it from the maintainer's offline backup with: $bin/generate_keys --account $account -f <backup file> (docs/security/sparkle-key.md)"
    keychain_key="${output##*$'\n'}"
    [[ "$keychain_key" == "$expected_key" ]] \
      || die "the Sparkle key in the login keychain under account $account (public key $keychain_key) is not SPARKLE_PUBLIC_ED_KEY $expected_key; updates signed with it would be rejected"
    ;;
  sign-update)
    file="$arg"
    signature="$("${sign_update[@]}" -p "$file")" || die "sign_update failed on $file"
    "${sign_update[@]}" --verify "$file" "$signature" >/dev/null \
      || die "the EdDSA signature of $file does not verify"
    echo "$signature"
    ;;
  sign-appcast)
    file="$arg"
    # The app requires a signed feed (SURequireSignedFeed): sign_update embeds the signature.
    "${sign_update[@]}" "$file" || die "sign_update failed on the appcast"
    "${sign_update[@]}" --verify "$file" >/dev/null || die "the appcast signature does not verify"
    ;;
  *) echo "sparkle.sh: unknown action: $action" >&2; usage ;;
esac
