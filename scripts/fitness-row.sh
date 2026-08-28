#!/usr/bin/env bash
# The `fitness-functions` row of the production-skills probe, run standalone.
#
# Everything between the BEGIN/END markers below is copied BYTE-FOR-BYTE out of
# ~/dev/personal/production-skills/_shared/probes/verify-standard.sh. Nothing
# in it is adapted, improved or simplified -- if it were, this demo would be
# proving something about a gate the framework does not run, which is the exact
# failure mode the framework's own rules single out. scripts/check-verbatim.sh
# re-extracts the same block from the installed probe and diffs it, so the
# claim decays loudly instead of quietly.
#
# Run from a repo root. Prints one row; exits 0 on PASS, 1 on FAIL.
set -uo pipefail

VERDICT=""
row() { # row <name> <PASS|FAIL|NA> <detail>
  VERDICT="$2"
  printf '%-22s %-4s %s\n' "$1" "$2" "$3"
}

# >>> BEGIN VERBATIM verify-standard.sh :: fitness-functions
fitness_dir=""
for _cand in internal/architecture internal/arch internal/fitness architecture arch; do
  if ls "$_cand"/*_test.go >/dev/null 2>&1; then fitness_dir="./$_cand"; break; fi
done
# Fallback keyed on what a fitness test DOES -- walk the import graph -- rather
# than on words that appear in ordinary assertions.
if [[ -z "$fitness_dir" ]]; then
  fitness_dir=$(grep -rlE 'go/parser|go/ast|tools/go/packages' --include='*_test.go' . 2>/dev/null \
                | xargs -I{} dirname {} 2>/dev/null | sort -u | head -1)
fi
if [[ -n "$fitness_dir" ]]; then
  if go test "$fitness_dir/..." -count=1 >/dev/null 2>&1; then
    empty=$(grep -A3 'wallClockAllowlist = map\[string\]bool{' "$fitness_dir"/*_test.go 2>/dev/null | grep -c '"' || true)
    row "fitness-functions" PASS "fitness suite green in ${fitness_dir#./}; wall-clock allowlist entries: $empty"
  else row "fitness-functions" FAIL "fitness suite in ${fitness_dir#./} is RED"; fi
else
  # Deliberately NOT widened to accept a shell script. kraken-marketdata and
  # okx-marketdata both carry scripts/check-architecture.sh wired into their
  # cheap gate, and that IS a fitness function -- but "a file with that name
  # exists" is the citation-vs-tombstone trap this standard exists to refuse,
  # and this row's contract is a suite the probe can RUN and read a verdict
  # from. So it stays FAIL and says exactly what it looked for, rather than
  # turning green on a filename.
  _shell_fitness=$(ls scripts/check-architecture.sh scripts/check-arch.sh 2>/dev/null | head -1)
  if [[ -n "$_shell_fitness" ]]; then
    row "fitness-functions" FAIL "no Go fitness suite in internal/{architecture,arch,fitness}; $_shell_fitness exists but this row does not certify a script by its name"
  else
    row "fitness-functions" FAIL "no architecture/fitness test found anywhere in the tree"
  fi
fi
# <<< END VERBATIM

[ "$VERDICT" = "PASS" ]
