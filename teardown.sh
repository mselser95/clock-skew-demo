#!/usr/bin/env bash
# Removes everything run-demo.sh creates. Safe to run more than once, and safe
# on a machine that never ran the demo.
#
# Every name it touches is `cs-`-prefixed, so it cannot reach another demo's
# containers or another project's images on the same machine. It deliberately
# does NOT delete the numbered evidence files: those are the captured output of
# a real run and are meant to be readable without running anything.
#
# It reports what it ACTUALLY removed, checking first rather than echoing after
# a command whose exit code says nothing: `docker rm -f` and `docker rmi -f`
# both exit 0 when there is nothing there, so a teardown built on their exit
# codes prints a confident list of removals having removed nothing. Then it
# COUNTS what survives and fails if the count is not zero -- because the only
# line in this file that is evidence rather than narration is the count taken
# afterwards.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

CONTAINERS=(cs-store cs-writer-a cs-writer-b cs-nstest-1 cs-nstest-2 cs-replay cs-faketime)
NETWORKS=(cs-net)
IMAGES=(cs-demo:local)

for c in "${CONTAINERS[@]}"; do
  if [ -n "$(docker ps -aq --filter "name=^${c}\$" 2>/dev/null)" ]; then
    docker rm -f "$c" >/dev/null 2>&1
    echo "container ${c}: removed"
  else
    echo "container ${c}: not present"
  fi
done

for n in "${NETWORKS[@]}"; do
  if [ -n "$(docker network ls -q --filter "name=^${n}\$" 2>/dev/null)" ]; then
    docker network rm "$n" >/dev/null 2>&1
    echo "network ${n}: removed"
  else
    echo "network ${n}: not present"
  fi
done

for i in "${IMAGES[@]}"; do
  if [ -n "$(docker images -q "$i" 2>/dev/null)" ]; then
    docker rmi -f "$i" >/dev/null 2>&1
    echo "image ${i}: removed"
  else
    echo "image ${i}: not present"
  fi
done

if [ -d "${HERE}/work" ]; then
  /bin/rm -r "${HERE}/work"
  echo "scratch work dir: removed"
else
  echo "scratch work dir: not present"
fi

# A stray mutation file left behind by an interrupted step 11 would make the
# repo's own fitness suite red on the next run, and the run would then look
# like it found something.
if [ -f "${HERE}/internal/domain/zz_mutation.go" ]; then
  /bin/rm "${HERE}/internal/domain/zz_mutation.go"
  echo "leftover mutation file: removed"
else
  echo "leftover mutation file: not present"
fi

# COUNT what survives. `grep -c` exits 1 when it selects no lines -- which is
# the PASSING case here -- so the pipeline is terminated explicitly and the
# count is checked afterwards, never by letting the shell's error handling
# decide.
LEFT_C="$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -c '^cs-' || true)"
LEFT_N="$(docker network ls --format '{{.Name}}' 2>/dev/null | grep -c '^cs-' || true)"
LEFT_I="$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -c '^cs-demo' || true)"
echo "remaining cs-* containers: ${LEFT_C}   networks: ${LEFT_N}   images: ${LEFT_I}"
if [ "${LEFT_C}" -ne 0 ] || [ "${LEFT_N}" -ne 0 ] || [ "${LEFT_I}" -ne 0 ]; then
  echo "teardown INCOMPLETE" >&2
  exit 1
fi
echo "done"
