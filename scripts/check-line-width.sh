#!/usr/bin/env bash
# Fails when a line that this branch adds is longer than 100 characters and is prose: a // comment
# line in a .swift or .rs file, a # comment line in a .sh file, or a line in a .md file (#56).
# ACKNOWLEDGEMENTS.md is not checked: scripts/acknowledgements.sh writes it (#185).
# Code lines, such as a Rust #[...] attribute or a Swift #if, are not checked. Third-party code
# copied into vendor/ keeps its own style and is not checked.
#
# Usage: scripts/check-line-width.sh [<base-ref>]   (default: origin/main)
#
# "Added" means added since the merge-base of HEAD and <base-ref>, in tracked files as they are
# in the working tree: committed, staged and unstaged changes count. Untracked files are not
# checked until they are added. A renamed file counts only the lines the rename adds. With no
# merge-base, or when HEAD is the merge-base (on main itself), the check passes. A <base-ref>
# that is not a commit fails the check.
set -euo pipefail

limit=100
base="${1:-origin/main}"

if ! git rev-parse --quiet --verify "$base^{commit}" >/dev/null; then
  echo "Line width: the base ref $base is not a commit in this repo." >&2
  exit 1
fi
if ! merge_base="$(git merge-base "$base" HEAD 2>/dev/null)"; then
  echo "Line width: no merge-base with $base; nothing to check."
  exit 0
fi
if [[ "$merge_base" == "$(git rev-parse HEAD)" ]]; then
  echo "Line width: HEAD is the merge-base with $base; nothing to check."
  exit 0
fi
cd "$(git rev-parse --show-toplevel)"

# The added lines of each file, as "<line number>\t<file>\0" records, from the hunk headers of
# a diff with no context. Git ends a "+++ b/<file>" header with a tab when the name has a space,
# and quotes the name in C style when it has a quote, a backslash or a control character.
added_lines() {
  git -c core.quotePath=false diff --no-ext-diff --no-color -M --src-prefix=a/ \
    --dst-prefix=b/ -U0 --diff-filter=AMR "$merge_base" -- \
    '*.swift' '*.rs' '*.sh' '*.md' ':(exclude)ACKNOWLEDGEMENTS.md' ':!vendor/' |
    perl -ne '
      BEGIN { %esc = (a => "\a", b => "\b", t => "\t", n => "\n", v => "\013", f => "\f",
                      r => "\r", "\"" => "\"", "\\" => "\\") }
      if (/^diff --git /) { undef $file; next }
      if (/^\+\+\+ "b\/(.*)"$/) {
        ($file = $1) =~ s{\\([0-7]{3}|.)}{length $1 == 3 ? chr oct $1 : $esc{$1}}ge;
        next;
      }
      if (/^\+\+\+ b\/(.*?)\t?$/) { $file = $1; next }
      if (/^\+\+\+ /) { die "Line width: cannot read the file name in: $_" }
      if (/^@@ -\S+ \+(\d+)(?:,(\d+))? @@/) {
        die "Line width: a diff hunk has no file name\n" unless defined $file;
        my ($start, $count) = ($1, defined $2 ? $2 : 1);
        print "$_\t$file\0" for $start .. $start + $count - 1;
      }'
}

# Reads "<line number>\t<file>\0" records and prints "<file>:<line> (N chars)" for each one
# that is too long and checked.
too_long() {
  perl -CSD -e '
    my $limit = shift;
    my %added;
    local $/ = "\0";
    while (<STDIN>) { chomp; my ($n, $f) = split /\t/, $_, 2; $added{$f}{$n} = 1 }
    $/ = "\n";
    for my $file (sort keys %added) {
      my $markdown = $file =~ /\.md$/;
      my $fence = "";    # The open code fence of a .md file, such as ``` or ~~~~.
      open my $fh, "<:encoding(UTF-8)", $file or next;
      while (my $line = <$fh>) {
        $line =~ s{\r?\n\z}{};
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
