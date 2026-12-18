# Releasing

Bump `MARKETING_VERSION` in `app/project.yml`, commit and push, then run:

```sh
scripts/release.sh 0.1.0
```

It builds the Release app, signs it and its decoder helper with the Developer ID Application
certificate in the login keychain, notarizes and staples it, then does the same for
`Scrunch-0.1.0.dmg`, and checks both with `spctl` and `stapler validate`. It needs the notarytool
keychain profile `scrunch-notary`. Outputs go to `release` under the build root,
`~/Library/Developer/Xcode/DerivedData/scrunch-<checkout>-<hash>` (`scripts/build-dir.sh`).

It then signs the DMG with the Sparkle EdDSA key in the login keychain (account `barista`) and
writes `release/appcast.xml` under the build root, with the signature of the DMG and a signature of
the feed itself. Before it builds, it checks that `SPARKLE_PUBLIC_ED_KEY` in `app/project.yml` is
set; after the build, it checks that the key in the keychain matches it.

It then creates a draft GitHub release `v0.1.0` with the DMG and opens a PR on
`pedrosousa13/homebrew-tap` with `Casks/scrunch.rb`. The cask says `auto_updates true`, because
Sparkle updates the app. Nothing is published: the maintainer publishes the draft release, then
merges the cask PR. Publishing the release deploys its `appcast.xml` to
https://scrunch.pedrosousa.me/appcast.xml (`.github/workflows/appcast.yml`), and installed copies
with update checks on then see the new version.

Scrunch shares its Sparkle key with the maintainer's barista app. The private key stays in the login
keychain under account `barista`; `SPARKLE_PUBLIC_ED_KEY` holds its public half, which
`generate_keys --account barista -p` prints (after any app build, Sparkle's tools are in
`DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin` under the build root).
`scripts/release.sh` names that account once (`sparkle_account`) and passes it to
`scripts/release/sparkle.sh`, through which every Sparkle call in the release goes. The offline
backup, a lost or leaked key, and the cost of the shared key are in
[docs/security/sparkle-key.md](security/sparkle-key.md).

`scripts/release.sh 0.1.0 --local` stops after the verified DMG, with no draft release and no PR.

If the draft release is created but the cask PR fails, the script says how to recover: open the PR
by hand (from the pushed `scrunch-0.1.0` branch on the tap, or from `release/scrunch.rb` under the
build root), or delete that branch with `gh api -X DELETE
repos/pedrosousa13/homebrew-tap/git/refs/heads/scrunch-0.1.0` if it was pushed, delete the draft
with `gh release delete v0.1.0 --yes`, and run it again.
