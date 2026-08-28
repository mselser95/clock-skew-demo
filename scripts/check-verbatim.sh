#!/usr/bin/env bash
# Proves that scripts/fitness-row.sh's VERBATIM block really is byte-identical
# to the `fitness-functions` row in the installed production-skills probe.
#
# Without this, "copied verbatim from the probe" is a comment, and a comment is
# exactly the artifact that stays true-looking after the thing it describes has
# moved. The demo's conclusions about the gate are only worth anything if the
# code it ran IS the gate.
#
#   exit 0  identical
#   exit 1  DRIFTED -- a real defect, the demo would be testing the wrong code
#   exit 2  cannot evaluate: the probe is not installed on this machine, or the
#           markers no longer bracket anything. Distinguished from 1 on
#           purpose: "I could not check" and "I checked and it is wrong" are
#           different facts, and collapsing them is how a verifier learns to
#           report green for the case where it did the least work.
set -uo pipefail

PROBE="${1:-$HOME/dev/personal/production-skills/_shared/probes/verify-standard.sh}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MINE="${HERE}/fitness-row.sh"

if [ ! -f "$PROBE" ]; then
  echo "verbatim: NOT CHECKED -- no probe at ${PROBE}"
  exit 2
fi

TMP="$(mktemp -d)"
trap '/bin/rm -r "$TMP"' EXIT

# Extract from my copy: everything strictly between the two markers.
# Single-quoted variables for every regex with metacharacters, per the
# framework's shell rules -- an unquoted [[ ]] or a glob-expanded pattern here
# would silently select the wrong lines and the diff would pass on nothing.
BEGIN_RE='>>> BEGIN VERBATIM'
END_RE='<<< END VERBATIM'
awk -v b="$BEGIN_RE" -v e="$END_RE" '
  index($0,b) { on=1; next }
  index($0,e) { on=0 }
  on          { print }
' "$MINE" > "${TMP}/mine.txt"

# Extract the same block from the installed probe, anchored on code rather
# than on comments: the line that is exactly `fitness_dir=""` through the
# `fi` at column 0 that closes the WHOLE row.
#
# The obvious version of this -- stop at the first `^fi$` -- was written
# first and was wrong, and the diff above is how it was found rather than
# reasoning. There is an earlier column-0 `fi` closing the
# `if [[ -z "$fitness_dir" ]]` fallback, so the extraction stopped a third of
# the way through and the checker reported DRIFTED on a copy that had not
# drifted. A false alarm is not a harmless failure mode: it is the one that
# gets a checker deleted. Anchor the stop on the row's LAST line instead.
START_RE='^fitness_dir=""$'
TAIL_RE='no architecture/fitness test found anywhere in the tree'
STOP_RE='^fi$'
awk -v s="$START_RE" -v u="$TAIL_RE" -v t="$STOP_RE" '
  $0 ~ s        { on=1 }
  on            { print }
  on && index($0,u) { tail=1 }
  on && tail && $0 ~ t { exit }
' "$PROBE" > "${TMP}/theirs.txt"

MINE_N=$(wc -l < "${TMP}/mine.txt" | tr -d ' ')
THEIRS_N=$(wc -l < "${TMP}/theirs.txt" | tr -d ' ')

# An extractor that matched nothing produces two empty files, and two empty
# files diff clean. That is a check that checked NOTHING reporting PASS, and
# it must be an error instead.
if [ "$MINE_N" -eq 0 ] || [ "$THEIRS_N" -eq 0 ]; then
  echo "verbatim: NOT CHECKED -- extraction returned ${MINE_N} local / ${THEIRS_N} probe lines; the markers or the anchors no longer match"
  exit 2
fi

if diff -u "${TMP}/theirs.txt" "${TMP}/mine.txt" > "${TMP}/diff.txt" 2>&1; then
  echo "verbatim: ${MINE_N} lines byte-identical to ${PROBE}"
  exit 0
fi

echo "verbatim: DRIFTED from ${PROBE}"
cat "${TMP}/diff.txt"
exit 1
