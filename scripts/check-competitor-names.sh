#!/usr/bin/env bash
# Fails when a tracked file names a competing product, in any case (#89). Files say
# "competitors", or "competitor A" and "competitor B" where two must be told apart.
#
# The check does not spell the names out either. It lowercases every tracked text file, splits
# it into runs of the letters a to z, and compares the SHA-256 of each substring that is as long
# as a name with the stored hash of that name. So a name inside an identifier, a path or a URL
# is found too. File paths are checked the same way. Files are read as they are in the working
# tree; untracked files, and the contents of binary files (a NUL byte in the first 8000 bytes, as
# git decides), are not checked. Each match prints as file:line, or file (path) for a path.
#
# Usage: scripts/check-competitor-names.sh   (checks the repo that holds the current folder)
#
# COMPETITOR_NAME_HASHES replaces the stored hashes, for scripts/test-check-competitor-names.sh:
# space-separated <length>:<sha256 of the lowercased name> pairs.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

stored="4:846d16de412906a2f688acf49197125fe24ee4d37e36bd7199484dedd106c12f"
stored+=" 6:ac5135dc0e52a42ce16c2649f6201c7706022c958aa07b70d51fb1d971aeba95"
export COMPETITOR_NAME_HASHES="${COMPETITOR_NAME_HASHES:-$stored}"

if git ls-files -z | perl -e '
  use strict;
  use warnings;
  use Digest::SHA qw(sha256_hex);
  my (%hashes, %lengths, %named);
  for (split " ", $ENV{COMPETITOR_NAME_HASHES}) {
    my ($length, $hash) = split /:/;
    $hashes{lc $hash} = 1;
    $lengths{$length} = 1;
  }
  # has_name($word): whether a substring of $word has a stored hash.
  sub has_name {
    my $word = shift;
    for my $length (keys %lengths) {
      for my $i (0 .. length($word) - $length) {
        return 1 if $hashes{sha256_hex(substr($word, $i, $length))};
      }
    }
    return 0;
  }
  # named_text($text): whether a run of letters in $text has a name in it.
  sub named_text {
    for my $word (lc($_[0]) =~ /[a-z]+/g) {
      $named{$word} //= has_name($word);
      return 1 if $named{$word};
    }
    return 0;
  }
  my $found = 0;
  local $/ = "\0";
  while (my $file = <STDIN>) {
    chomp $file;
    if (named_text($file)) {
      print "$file (path)\n";
      $found = 1;
    }
    next if -l $file || !-f $file;
    open my $fh, "<", $file or die "$file: $!";
    my $text = do { local $/; <$fh> };
    close $fh;
    next if index(substr($text, 0, 8000), "\0") >= 0;
    my $line = 0;
    for (split /\n/, $text) {
      $line++;
      if (named_text($_)) {
        print "$file:$line\n";
        $found = 1;
      }
    }
  }
  exit $found;
'; then
  echo "Competitor names: none in tracked files."
else
  echo "Competitor names: the lines above name a competing product (#89). Write \"competitors\"," \
    "or \"competitor A\" and \"competitor B\", instead." >&2
  exit 1
fi
