#!/usr/bin/env bash
# Fails when a line that this branch adds is longer than 100 characters and is prose: a comment
# line in a .swift, .rs or .sh file, or a line in a .md file (#56). Code lines are not checked.
#
# Usage: scripts/check-line-width.sh [<base-ref>]   (default: origin/main)
#
# "Added" means added in the working tree since the merge-base of HEAD and <base-ref>. With no
# merge-base, or when HEAD is the merge-base (on main itself), the check passes.
set -euo pipefail

limit=100
base="${1:-origin/main}"

if ! merge_base="$(git merge-base "$base" HEAD 2>/dev/null)"; then
  echo "Line width: no merge-base with $base; nothing to check."
  exit 0
fi
if [[ "$merge_base" == "$(git rev-parse HEAD)" ]]; then
  echo "Line width: HEAD is the merge-base with $base; nothing to check."
  exit 0
fi
cd "$(git rev-parse --show-toplevel)"

# The added lines of each file, as "<file>\t<line number>", from the hunk headers of a diff
# with no context.
added_lines() {
  git -c core.quotePath=false diff --no-ext-diff --no-color --no-renames --src-prefix=a/ \
    --dst-prefix=b/ -U0 --diff-filter=AM "$merge_base" -- \
    '*.swift' '*.rs' '*.sh' '*.md' |
    perl -ne '
      if (m{^\+\+\+ b/(.*)$}) { $file = $1; next }
      if (/^@@ -\S+ \+(\d+)(?:,(\d+))? @@/) {
        my ($start, $count) = ($1, defined $2 ? $2 : 1);
        print "$file\t$_\n" for $start .. $start + $count - 1;
      }'
}

# Reads "<file>\t<line number>" lines and prints "<file>:<line> (N chars)" for each one that is
# too long and checked.
too_long() {
  perl -CSD -e '
    my $limit = shift;
    my %added;
    while (<STDIN>) { chomp; my ($f, $n) = split /\t/; $added{$f}{$n} = 1 }
    for my $file (sort keys %added) {
      my $markdown = $file =~ /\.md$/;
      my $fence = "";    # The open code fence of a .md file, such as ``` or ~~~~.
      open my $fh, "<:encoding(UTF-8)", $file or next;
      while (my $line = <$fh>) {
        chomp $line;
        my $code = 0;
        if ($markdown) {
          if ($fence eq "" && $line =~ /^ {0,3}(`{3,}|~{3,})/) {
            ($fence, $code) = ($1, 1);
          } elsif ($fence ne "") {
            my ($char, $n) = (substr($fence, 0, 1), length $fence);
            $fence = "" if $line =~ /^ {0,3}\Q$char\E{$n,}\s*$/;
            $code = 1;
          }
        }
        next if $code || !$added{$file}{$.};
        my $len = length $line;
        next if $len <= $limit;
        my $comment = $file =~ /\.sh$/ ? qr{^\s*#} : qr{^\s*//};
        next unless $markdown || $line =~ $comment;
        next if $markdown && $line =~ /^\s*\|/;
        # Mostly a URL: URLs make up at least half of the line.
        my $url = 0;
        $url += length $1 while $line =~ m{(\bhttps?://[^\s<>()\[\]]+)}g;
        next if 2 * $url >= $len;
        print "$file:$. ($len chars)\n";
      }
    }' "$limit"
}

found="$(added_lines | too_long)"
if [[ -n "$found" ]]; then
  echo "Line width: these added comment or doc lines are longer than $limit characters:"
  echo "$found"
  exit 1
fi
echo "Line width: ok"
