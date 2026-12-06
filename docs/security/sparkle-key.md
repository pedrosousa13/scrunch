# The Sparkle update key

Every Scrunch update is signed with one Sparkle EdDSA key. The app checks each update and the
appcast against the public half, `SUPublicEDKey`, which comes from `SPARKLE_PUBLIC_ED_KEY` in
`app/project.yml`. An update that does not verify is not installed (#4, #26).

## Where the key lives

- **Private key:** the maintainer's login keychain, under the Sparkle account `barista`. Only
  the maintainer's macOS user can read it, and the keychain may ask for permission on first
  use. It is never written to the repo, a log or any file, and no agent reads or exports it.
- **Public key:** `SPARKLE_PUBLIC_ED_KEY` in `app/project.yml`, the one place it is written
  down. Print it from the keychain with
  `generate_keys --account barista -p`. That command only reads; `generate_keys` without `-p`
  makes a new key, so never run it to "check" the key.
- **Who uses it:** `scripts/release.sh`, which names the account once (`sparkle_account=barista`)
  and gives it to `scripts/release/sparkle.sh`
  (`sparkle.sh <Sparkle bin folder> <account> <action> <argument>`). That script passes
  `--account` with the account to every `generate_keys` and `sign_update` call. Before it
  signs, the release checks that the keychain key, the project and the built app hold the same public key.

Sparkle's tools are in `DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin` under the
build root (`$SCRUNCH_BUILD_ROOT`, see `scripts/build-dir.sh`) after any app build.

## Shared with barista

The maintainer decided that Scrunch reuses the key of their barista app instead of a key of its
own. The tradeoff:

- **A leak compromises both apps.** Anyone with the private key can sign an update that
  installed copies of barista and of Scrunch accept.
- **A loss breaks both apps.** Neither app can ship a signed update again.
- **Rotation is coordinated.** Rotating the key for one app leaves the other on a key that
  must also be retired after a leak, so both apps need a bridging release (below).

A dedicated Scrunch key would remove that coupling, but it costs one bridging release: the
first release that carries the new `SUPublicEDKey` must be signed with the old key, because
installed copies trust only the old key. If that bridge is skipped, every user on an older
build must download and install the new version by hand.

## Backup (maintainer only)

The maintainer makes the backup by hand, outside any agent session:

```sh
generate_keys --account barista -x <file>
```

The file holds the private key. Keep it offline (for example on encrypted removable media),
never in the repo, a cloud folder or a password-less location. No agent makes, reads or moves
this file. To restore the key to a new Mac's login keychain:

```sh
generate_keys --account barista -f <file>
```

## Lost key

The key is lost when there is no backup and no keychain copy. Then nothing can sign an update
that installed copies accept, and there is no bridge. (If the keychain copy is gone but the
backup is not, the key is not lost: restore it as in Backup.)

1. Make a new key under a new account, set its public half in `SPARKLE_PUBLIC_ED_KEY`, and
   set `sparkle_account` in `scripts/release.sh` to the new account.
2. Publish the release that carries the new public key. Tell users on the site and in the
   release notes to download and install it by hand. Barista needs the same.
3. Sign every later release with the new key.

## Leaked key

Treat the key as compromised for both apps.

1. Replace the hosted appcast with a known-good one that `scripts/release.sh` builds again.
   Once the key leaked, a forged entry and a real one look the same, so do not try to pick out
   the bad entries.
2. Make a new key under a new account, and set `sparkle_account` in `scripts/release.sh` to
   it when the release signs with the new key.
3. Ship a release that carries the new `SUPublicEDKey`, signed with the old key while installed
   copies still trust only it. Do the same for barista.
4. Sign every later release with the new key only, then retire the old key: delete it from the
   keychain and destroy its backup.

Until users install the bridging release, the leaked key can still sign updates they accept.
Ship the bridge quickly.
