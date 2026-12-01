# The Sparkle update key

Every Scrunch update is signed with one Sparkle EdDSA key. The app checks each update and the
appcast against the public half, `SUPublicEDKey`, which comes from `SPARKLE_PUBLIC_ED_KEY` in
`app/project.yml`. An update that does not verify is not installed (#4, #26).

## Where the key lives

- **Private key:** the maintainer's login keychain, under the Sparkle account `barista`. Only
  the maintainer's macOS user can read it, and the keychain may ask for permission on first
  use. It is never written to the repo, a log or any file, and no agent reads or exports it.
- **Public key:** `SPARKLE_PUBLIC_ED_KEY` in `app/project.yml`,
  `wPsYoF0DxVJl6bs638rnenLadUVrd2VvrEi6v9gizrA=`. Print it from the keychain with
  `generate_keys --account barista -p`. That command only reads; `generate_keys` without `-p`
  makes a new key, so never run it to "check" the key.
- **Who uses it:** `scripts/release.sh`, through `scripts/release/sparkle.sh`, which passes
  `--account barista` to every `generate_keys` and `sign_update` call. Before it signs, the
  release checks that the keychain key, the project and the built app hold the same public key.

Sparkle's tools are in `build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin` after
any app build.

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

No backup and no keychain copy means nothing can sign an update that installed copies accept.

1. Make a new key under a new account and set its public half in `SPARKLE_PUBLIC_ED_KEY`.
2. If the old key is still reachable anywhere, sign the release that carries the new public
   key with the old key (the bridge), then sign later releases with the new key.
3. If the old key is gone, there is no bridge: publish the new release, and tell users on the
   site and in the release notes to download and install it by hand. Barista needs the same.

## Leaked key

Treat the key as compromised for both apps.

1. Remove (yank) any appcast entry that was not made by `scripts/release.sh`.
2. Make a new key under a new account.
3. Ship a release that carries the new `SUPublicEDKey`, signed with the old key while installed
   copies still trust only it. Do the same for barista.
4. Sign every later release with the new key only, then retire the old key: delete it from the
   keychain and destroy its backup.

Until users install the bridging release, the leaked key can still sign updates they accept.
Ship the bridge quickly.
