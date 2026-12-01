#!/usr/bin/env bash
# Prints the Homebrew cask for a Scrunch release, for pedrosousa13/homebrew-tap's
# Casks/scrunch.rb.
# Usage: render-cask.sh <version> <sha256 of Scrunch-<version>.dmg>
# The version is release.sh's, which has already checked it.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <version> <sha256>" >&2
  exit 2
fi
version="$1"
sha256="$2"
if ! [[ "$sha256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "render-cask.sh: sha256 must be 64 lowercase hex digits, got: $sha256" >&2
  exit 2
fi

# The app is sandboxed, so everything it and its decoder helper write is in their containers.
cat <<CASK
cask "scrunch" do
  version "$version"
  sha256 "$sha256"

  url "https://github.com/pedrosousa13/scrunch/releases/download/v#{version}/Scrunch-#{version}.dmg"
  name "Scrunch"
  desc "Image optimizer"
  homepage "https://github.com/pedrosousa13/scrunch"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  # Sparkle updates the app in place (#4), so brew upgrade leaves it alone.
  auto_updates true

  app "Scrunch.app"

  uninstall quit: "me.pedrosousa.scrunch"

  zap trash: [
    "~/Library/Application Scripts/me.pedrosousa.scrunch",
    "~/Library/Application Scripts/me.pedrosousa.scrunch.decoder",
    "~/Library/Containers/me.pedrosousa.scrunch",
    "~/Library/Containers/me.pedrosousa.scrunch.decoder",
  ]
end
CASK
