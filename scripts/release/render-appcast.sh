#!/usr/bin/env bash
# Prints the Sparkle appcast for a Scrunch release, for https://scrunch.pedrosousa.me/appcast.xml
# (#4). It lists the newest release only: Sparkle needs nothing older.
# Usage: render-appcast.sh <version> <EdDSA signature of the DMG> <DMG length in bytes> <pubDate>
# The version is release.sh's, which has already checked it. CFBundleVersion is the version too
# (app/project.yml), so it is both sparkle:version and sparkle:shortVersionString. release.sh
# then signs the whole feed with sign_update, as the app requires a signed feed. The channel names
# the app's bundle identifier, as the app sets SURequireFeedBundleIdentifier (#271).
set -euo pipefail

if [[ $# -ne 4 ]]; then
  echo "Usage: $0 <version> <signature> <length> <pubDate>" >&2
  exit 2
fi
version="$1"
signature="$2"
length="$3"
pub_date="$4"
if ! [[ "$signature" =~ ^[A-Za-z0-9+/]{86}==$ ]]; then
  echo "render-appcast.sh: the signature must be a base64 EdDSA signature (88 characters), got: $signature" >&2
  exit 2
fi
if ! [[ "$length" =~ ^[1-9][0-9]*$ ]]; then
  echo "render-appcast.sh: the length must be a number of bytes, got: $length" >&2
  exit 2
fi

cat <<APPCAST
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Scrunch</title>
    <link>https://scrunch.pedrosousa.me/appcast.xml</link>
    <description>Scrunch updates</description>
    <language>en</language>
    <sparkle:bundleIdentifier>me.pedrosousa.scrunch</sparkle:bundleIdentifier>
    <item>
      <title>Scrunch $version</title>
      <link>https://github.com/pedrosousa13/scrunch/releases/tag/v$version</link>
      <sparkle:version>$version</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <pubDate>$pub_date</pubDate>
      <enclosure url="https://github.com/pedrosousa13/scrunch/releases/download/v$version/Scrunch-$version.dmg" length="$length" type="application/x-apple-diskimage" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
APPCAST
