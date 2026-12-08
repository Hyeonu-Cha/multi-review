#!/usr/bin/env bash
# Enumerate every addressable line of a unified diff as TSV:
#
#   <path>\t<side>\t<line>\t<kind>[\t<content>]
#
#   side     RIGHT = new-file numbering, LEFT = old-file numbering
#   kind     added | removed | context
#   content  only with --with-content: the line text with its +/-/space prefix stripped
#            (may itself contain tabs — consumers must take "everything after field 4")
#
# This is the only place that walks `@@ -old,n +new,m @@` hunk headers. Consumers:
#   * bench/run.sh — localization scoring. A finding whose (path, side, line) is not in
#     this set 422s when posted, so the finding is lost entirely, not merely misplaced.
#   * bin/multi-review — finding annotation (on_diff / introduced), the judge's added-line
#     set, the posting filter, and (--with-content) the static checks over added lines.
#
# Usage: bash lib/diff-lines.sh [--with-content] <diff-file>
set -euo pipefail
WITH_CONTENT=0
if [ "${1:-}" = "--with-content" ]; then WITH_CONTENT=1; shift; fi
[ $# -eq 1 ] && [ -f "$1" ] || { echo "usage: diff-lines.sh [--with-content] <diff-file>" >&2; exit 2; }

awk -v wc="$WITH_CONTENT" '
  { sub(/\r$/, "") }                                    # tolerate CRLF diffs
  # File headers only occur BETWEEN hunks. Inside a hunk body a removed line whose text starts
  # with "-- " (SQL/Lua comment) reads "--- …" and an added "++ x" reads "+++ x"; taking those
  # as headers dropped the line, desynced the numbering and could rename the file mid-hunk.
  !inhunk && /^--- / {                                  # old-file header
      oldpath = substr($0, 5)
      sub(/^"?a\//, "", oldpath); sub(/"$/, "", oldpath)
      if (oldpath == "/dev/null") oldpath = ""
      next
  }
  !inhunk && /^\+\+\+ / {                               # new-file header: start a file
      path = substr($0, 5)
      sub(/^"?b\//, "", path); sub(/"$/, "", path)
      # Deleted file: its removed lines are still commentable (LEFT side) under the old path.
      if (path == "/dev/null") path = oldpath
      next
  }
  /^@@ / {                                              # @@ -old[,cnt] +new[,cnt] @@ (cnt defaults to 1)
      # split, not "10,3"+0: a POSIX awk in a comma-decimal locale reads that as 10.3
      match($0, /-[0-9]+(,[0-9]+)?/); n = split(substr($0, RSTART + 1, RLENGTH - 1), h, ",")
      old = h[1] + 0; orem = (n > 1) ? h[2] + 0 : 1
      match($0, /\+[0-9]+(,[0-9]+)?/); n = split(substr($0, RSTART + 1, RLENGTH - 1), h, ",")
      new = h[1] + 0; nrem = (n > 1) ? h[2] + 0 : 1
      inhunk = (orem > 0 || nrem > 0)
      next
  }
  path == "" || !inhunk { next }                        # preamble (diff --git, index, …)
  # The no-newline marker is a line starting "\ " (GNU diff localises the rest). Matching the
  # text anywhere also swallowed CONTENT lines quoting it, desyncing the numbering and counts.
  /^\\ / { next }
  # content column: the line minus its one-char prefix; empty for the trimmed blank line
  function tail(s) { return wc ? "\t" substr(s, 2) : "" }
  # The hunk body ends when both counts run out — that is what lets the header rules above
  # tell a "--- a/x" header from a removed "-- x" line.
  function step(o, n) { orem -= o; nrem -= n; if (orem <= 0 && nrem <= 0) inhunk = 0 }
  /^$/ { print path "\tRIGHT\t" new "\tcontext" (wc ? "\t" : ""); new++; old++; step(1, 1); next }  # blank context line (space trimmed)
  /^\+/ { print path "\tRIGHT\t" new "\tadded" tail($0);   new++; step(0, 1); next }
  /^-/  { print path "\tLEFT\t"  old "\tremoved" tail($0); old++; step(1, 0); next }
  /^ /  { print path "\tRIGHT\t" new "\tcontext" tail($0); new++; old++; step(1, 1); next }
  { inhunk = 0 }                                        # anything else ends the hunk body
' "$1"
