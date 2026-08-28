#!/usr/bin/env bash
# Ordering derived from wall-clock timestamps INVERTS under clock skew: a
# replay can read an effect BEFORE its cause. A hybrid logical clock preserves
# causality across the identical skew.
#
# This is the argument for one of this framework's least glamorous rules --
# the core does not read the wall clock, it takes it as an injected port. That
# rule is usually defended as "testability". It is not: it is the difference
# between a system whose ordering survives a clock that is wrong and one whose
# ordering is a function of a number no operator controls.
#
# Two Go writers in separate containers append causally-related events to a
# shared ordered store: B READS A's write and only then writes its own, so the
# happens-before edge is recorded at write time, not inferred. One writer's
# clock is skewed by an injected offset. The log is then replayed three ways.
#
# Everything runs locally on throwaway containers. Nothing touches a real
# environment. Every name is `cs-`-prefixed and the one published port is
# 7601, so this cannot collide with another demo on the same machine.
#
#   ./run-demo.sh                          the validated run; exits 0
#   CS_BREAK=skew-too-small    ./run-demo.sh   exits 1  (skew below the inter-event gap: nothing demonstrated)
#   CS_BREAK=hlc-no-counter    ./run-demo.sh   exits 1  (HLC with the counter dropped)
#   CS_BREAK=no-causal-edges   ./run-demo.sh   exits 1  (a replay with nothing to check)
#   CS_BREAK=empty-core-fitness ./run-demo.sh  exits 1  (the gate certifying a core it never read)
#   ./teardown.sh                          removes everything and counts what survives
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${HERE}/work"
cd "$HERE"

# --- pins --------------------------------------------------------------------
# The demo image. Its own pins (golang:1.26.5-alpine, alpine:3.22) live in the
# Dockerfile with the reason each one matters; the Go toolchain version is
# load-bearing for step 3, which measures a property of the Go RUNTIME.
IMAGE=cs-demo:local
# alpine is not used directly here -- it is the Dockerfile's runtime base and
# the source of libfaketime. Recorded so the version this run measured is in
# the evidence rather than in a build log nobody kept.
ALPINE_IMAGE=alpine:3.22

# --- names (every one cs-prefixed) -------------------------------------------
NET=cs-net
STORE=cs-store
WRITER_A=cs-writer-a
WRITER_B=cs-writer-b
NS1=cs-nstest-1
NS2=cs-nstest-2
PORT=7601

ROUNDS=8
POLL_MS=20
# The skew: writer B's clock is SKEW_MS behind writer A's. 3 seconds is not a
# pathological number -- it is roughly what a VM gets after a suspend/resume,
# or a host whose ntpd has been dead for a week.
SKEW_MS=3000
# The too-small control's skew. 2ms, chosen to be smaller than the inter-event
# gap the writers actually produce, which the run MEASURES rather than assumes.
SMALL_SKEW_MS=2

BREAK="${CS_BREAK:-}"
case "$BREAK" in
  ''|skew-too-small|hlc-no-counter|no-causal-edges|empty-core-fitness) ;;
  *) echo "unknown CS_BREAK='${BREAK}' (expected: skew-too-small | hlc-no-counter | no-causal-edges | empty-core-fitness)" >&2; exit 2 ;;
esac

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
note() { printf '   %s\n' "$*"; }
fail() { printf '\n\033[1;31m!! %s\033[0m\n' "$*" >&2; exit 1; }

now()     { python3 -c 'import time; print(repr(time.time()))'; }
elapsed() { python3 -c "print(f'{$2 - $1:.2f}')"; }

# jqr <file> <filter> -- jq with an explicit failure when the filter selects
# nothing. `jq` prints "null" and exits 0 for a path that does not exist, and a
# `select()` that matches nothing prints an EMPTY string and also exits 0.
#
# Measured, in bash, because the consequence is not the obvious one:
#
#   $ X=""; if [ "$X" -le 5 ]; then echo FIRED; else echo SKIPPED; fi
#   bash: [: : integer expected
#   SKIPPED
#
# The test errors, and `if` reads that as FALSE -- so the guard does not fail,
# it is SKIPPED, and the run continues as though the condition had been
# checked and passed. Under `set -e` too, because a failing condition in an
# `if` is not an error. Every value this script compares therefore goes
# through here, and every one of them must be present.
jqr() {
  local v
  v="$(jq -r "$2" < "$1")"
  if [ -z "$v" ] || [ "$v" = "null" ]; then
    fail "the replay report has no value at '$2'. cmd/replay and this script have drifted, so every assertion below would be comparing empty strings."
  fi
  printf '%s' "$v"
}

wait_http() { # wait_http <container> <url>
  local _i
  for _i in $(seq 1 200); do
    if docker run --rm --network "$NET" "$IMAGE" wget -q -O /dev/null "$2" 2>/dev/null; then return 0; fi
    sleep 0.25
  done
  docker logs --tail 40 "$1" >&2 || true
  fail "$1 never became ready at $2"
}

# =============================================================================
PREFLIGHT_T0="$(now)"
say "1/13  Preflight: pinned versions, a clean slate, and a free port"

command -v docker  >/dev/null || fail "docker is required"
command -v python3 >/dev/null || fail "python3 is required (it is how the elapsed times are measured)"
command -v jq      >/dev/null || fail "jq is required (the replay reports JSON so the assertions are on numbers)"
command -v go      >/dev/null || fail "go is required (steps 11 and 12 execute the gate's own test)"

bash "${HERE}/teardown.sh" >/dev/null 2>&1 || true
/bin/rm -r "$WORK" 2>/dev/null || true
mkdir -p "$WORK"

if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  fail "port ${PORT} is already in use. This demo owns 7601; something else is on it."
fi

docker network create "$NET" >/dev/null
note "docker            : $(docker version --format '{{.Server.Version}}')"
note "go (host)         : $(go env GOVERSION)"
note "jq                : $(jq --version)"
note "port ${PORT}         : free"
note "network ${NET}    : created"
if [ -n "$BREAK" ]; then note "CS_BREAK=${BREAK}  -- this run is EXPECTED to exit non-zero"; fi

# =============================================================================
say "2/13  Build the image, with every pin recorded"

BUILD_T0="$(now)"
docker build -q -t "$IMAGE" "$HERE" >/dev/null
BUILD_T1="$(now)"
IMG_ID="$(docker images --no-trunc -q "$IMAGE")"
note "image ${IMAGE} built in $(elapsed "$BUILD_T0" "$BUILD_T1")s"
note "  ${IMG_ID}"
note "  base pins: golang:1.26.5-alpine (build), ${ALPINE_IMAGE} (runtime)"
note ""
note "the Go toolchain pin is load-bearing in this demo and nowhere else: the"
note "next step asks whether an LD_PRELOAD clock injector reaches a Go program,"
note "and the answer is a property of the Go RUNTIME. A floating golang:alpine"
note "would let a docker pull change the thing being measured."

# =============================================================================
say "3/13  The clock injector, MEASURED before it is used"
note "the obvious way to skew a container's clock is to skew the container's"
note "clock. Two candidate mechanisms, both checked here rather than assumed."
note ""

# --- candidate 1: a per-container clock, via CAP_SYS_TIME --------------------
# This is checked WITHOUT setting anything. Running `date -s` under
# --cap-add SYS_TIME on Docker Desktop moves the shared VM clock and every
# other container on the machine goes with it -- which is exactly what the
# namespace evidence below predicts, and exactly why this demo does not do it.
docker run -d --name "$NS1" "$IMAGE" sleep 30 >/dev/null
docker run -d --name "$NS2" "$IMAGE" sleep 30 >/dev/null
NS_TIME_1="$(docker exec "$NS1" readlink /proc/self/ns/time)"
NS_TIME_2="$(docker exec "$NS2" readlink /proc/self/ns/time)"
NS_PID_1="$(docker exec "$NS1" readlink /proc/self/ns/pid)"
NS_PID_2="$(docker exec "$NS2" readlink /proc/self/ns/pid)"
# Refused, not performed: no SYS_TIME, so this cannot change anything.
SETDATE_OUT="$(docker run --rm "$IMAGE" date -s '2030-01-01 00:00:00' 2>&1 || true)"
SETDATE_RC=0
docker run --rm "$IMAGE" date -s '2030-01-01 00:00:00' >/dev/null 2>&1 || SETDATE_RC=$?
docker rm -f "$NS1" "$NS2" >/dev/null 2>&1 || true

{
  echo "candidate 1: a per-container clock (time namespaces / CAP_SYS_TIME)"
  echo
  echo "  two CONCURRENT containers:"
  echo "    ${NS1}  time=${NS_TIME_1}  pid=${NS_PID_1}"
  echo "    ${NS2}  time=${NS_TIME_2}  pid=${NS_PID_2}"
  echo
  echo "  date -s without CAP_SYS_TIME : exit ${SETDATE_RC}"
  echo "  its output                   : $(printf '%s' "$SETDATE_OUT" | tr '\n' ' ')"
  echo "    (note what it printed: the refusal AND the date it would have set."
  echo "     Reading the output instead of the exit code would have this step"
  echo "     reporting a clock change that did not happen.)"
} > "${HERE}/01-injector-inventory.txt"

if [ "$NS_PID_1" = "$NS_PID_2" ]; then
  fail "the two containers report the SAME pid namespace, so this comparison cannot distinguish anything and the time-namespace conclusion below would be unearned."
fi
if [ "$NS_TIME_1" != "$NS_TIME_2" ]; then
  {
    echo
    echo "  -> the two containers have DIFFERENT time namespaces on this host."
    echo "     A per-container clock IS available here and this demo is not using it."
  } >> "${HERE}/01-injector-inventory.txt"
else
  {
    echo
    echo "  -> different PID namespaces, IDENTICAL time namespace."
    echo "     The pid line is the control: it proves the comparison can tell two"
    echo "     namespaces apart, so the identical time namespace is a finding and"
    echo "     not an artefact of reading the same container twice."
    echo "     There is ONE clock behind every container on this host. Setting it"
    echo "     with CAP_SYS_TIME would skew every other container on the machine."
    echo "     UNAVAILABLE, and refusing to use it is a safety decision, not a"
    echo "     packaging one."
  } >> "${HERE}/01-injector-inventory.txt"
fi

# --- candidate 2: libfaketime, LD_PRELOAD ------------------------------------
# -i is not optional here. Without it docker does not attach stdin, the
# heredoc goes nowhere, `sh -s` reads EOF and exits 0 having run nothing --
# and the file it wrote is empty rather than missing, so a naive reader would
# report every delta as 0 and conclude the injector does not work. It was
# written without -i first and the guard below is the only reason that empty
# file was not published as a measurement.
docker run --rm -i --name cs-faketime "$IMAGE" sh -s > "${WORK}/faketime.txt" 2>&1 <<'SH' || true
FT=/usr/lib/faketime/libfaketime.so.1
echo "pkg=$(apk list -I libfaketime 2>/dev/null | head -1 | cut -d' ' -f1)"
B=$(date +%s); A=$(LD_PRELOAD=$FT FAKETIME="+3600s" date +%s)
echo "date_delta_s=$((A-B))"
B=$(cs-nowprobe); A=$(LD_PRELOAD=$FT FAKETIME="+3600s" cs-nowprobe)
echo "go_static_delta_ms=$((A-B))"
echo "go_static_ldd=$(ldd /usr/local/bin/cs-nowprobe 2>&1 | head -1)"
B=$(cs-nowprobe-dynamic); A=$(LD_PRELOAD=$FT FAKETIME="+3600s" cs-nowprobe-dynamic)
echo "go_dynamic_delta_ms=$((A-B))"
echo "go_dynamic_ldd=$(ldd /usr/local/bin/cs-nowprobe-dynamic 2>&1 | sed -n 2p | tr -s ' ')"
SH

ft() { awk -F= -v k="$1" '$1==k{print substr($0, length(k)+2)}' "${WORK}/faketime.txt"; }
FT_PKG="$(ft pkg)"
FT_DATE="$(ft date_delta_s)"
FT_GO_STATIC="$(ft go_static_delta_ms)"
FT_GO_DYN="$(ft go_dynamic_delta_ms)"
[ -n "$FT_DATE" ] && [ -n "$FT_GO_DYN" ] \
  || fail "the libfaketime measurement produced no deltas; the inventory below would be narrating a run that did not happen."

{
  echo
  echo "candidate 2: libfaketime (${FT_PKG}), LD_PRELOAD"
  echo
  echo "  date            (libc program)            : +${FT_DATE}s  under FAKETIME=+3600s"
  echo "  cs-nowprobe     (Go, static)              : +${FT_GO_STATIC}ms"
  echo "    $(ft go_static_ldd)"
  echo "  cs-nowprobe-dyn (Go, -linkmode=external)  : +${FT_GO_DYN}ms"
  echo "    $(ft go_dynamic_ldd)"
} >> "${HERE}/01-injector-inventory.txt"

if [ "$FT_DATE" -lt 3000 ]; then
  fail "libfaketime did not move even \`date\` (delta ${FT_DATE}s). The comparison below has no positive control, so 'it does not move Go' would prove nothing."
fi
if [ "$FT_GO_DYN" -gt 100 ]; then
  {
    echo
    echo "  -> libfaketime DOES reach the dynamically linked Go binary here."
    echo "     Use it; this demo's fallback is not needed on this host."
  } >> "${HERE}/01-injector-inventory.txt"
  note "libfaketime reaches Go on this host (+${FT_GO_DYN}ms) -- unusual, and worth noting"
else
  {
    echo
    echo "  -> date moved by an hour. The Go binary moved by ${FT_GO_DYN}ms, which is"
    echo "     the time the two invocations took, i.e. NOT AT ALL -- and the"
    echo "     dynamic build is the control that makes this a statement about Go"
    echo "     rather than about the linker: ldd resolves it against musl, so"
    echo "     LD_PRELOAD IS consulted, and the clock still does not move. The Go"
    echo "     runtime reads the clock through the vDSO directly and never calls"
    echo "     libc, so there is no symbol for an LD_PRELOAD shim to interpose."
    echo "     UNAVAILABLE for this demo's writers, which are Go."
  } >> "${HERE}/01-injector-inventory.txt"
fi

{
  echo
  echo "MECHANISM ACTUALLY USED: an offset injected at the writer's CLOCK PORT."
  echo
  echo "  Each writer takes --offset-ms and adds it to its single clock read, in"
  echo "  cmd/writer's nowMS(). internal/domain -- the HLC itself and the replay"
  echo "  ordering -- receives an int64 and has no idea a clock exists."
  echo
  echo "  This is not a consolation prize. Both mechanisms above failed for the"
  echo "  same underlying reason: the clock a process reads is not addressable"
  echo "  from outside the process on this stack. The only place left to inject"
  echo "  is the seam the code itself provides -- which is the rule this demo"
  echo "  exists to argue for. A core that called the clock directly would have"
  echo "  no seam, and this experiment could not be run against it at all."
} >> "${HERE}/01-injector-inventory.txt"
sed 's/^/   /' "${HERE}/01-injector-inventory.txt"

# =============================================================================
say "4/13  The store: one process, one clock, the reference frame"

docker run -d --name "$STORE" --network "$NET" -p "${PORT}:7601" "$IMAGE" \
  cs-store --addr :7601 >/dev/null
wait_http "$STORE" "http://${STORE}:7601/health"
note "cs-store up on ${PORT}: append-only, assigns a sequence number and stamps"
note "  its OWN clock at arrival. One process, one clock -- that recv_ms is the"
note "  ground truth this demo measures against, and the replay never sees it."

# =============================================================================
say "5/13  Two writers, one skewed clock, a real causal chain"

VARIANT=full
OFFSET_B="-${SKEW_MS}"
INDEP_FLAG=""
case "$BREAK" in
  skew-too-small)  OFFSET_B="-${SMALL_SKEW_MS}" ;;
  hlc-no-counter)  VARIANT=no-counter ;;
  no-causal-edges) INDEP_FLAG="--independent" ;;
esac

note "writer A  offset  0ms      (the reference)"
note "writer B  offset ${OFFSET_B}ms   (behind)"
note "HLC variant: ${VARIANT}"
if [ -n "$INDEP_FLAG" ]; then
  note ""
  note "--independent: the writers do NOT read each other. No causal edges will"
  note "be recorded at all."
else
  note ""
  note "B blocks until A's event exists, READS it, and only then writes -- so"
  note "a(i) happens-before b(i) by construction (Lamport, CACM 1978), recorded"
  note "at write time, never inferred by the replay."
fi

WRITE_T0="$(now)"
# shellcheck disable=SC2086
docker run -d --name "$WRITER_A" --network "$NET" "$IMAGE" \
  cs-writer --store "http://${STORE}:7601" --role a --rounds "$ROUNDS" \
  --offset-ms 0 --variant "$VARIANT" --poll-ms "$POLL_MS" $INDEP_FLAG >/dev/null
# shellcheck disable=SC2086
docker run -d --name "$WRITER_B" --network "$NET" "$IMAGE" \
  cs-writer --store "http://${STORE}:7601" --role b --rounds "$ROUNDS" \
  --offset-ms "$OFFSET_B" --variant "$VARIANT" --poll-ms "$POLL_MS" $INDEP_FLAG >/dev/null

# Exit codes read from `docker wait`, which returns the container's status --
# not from `docker logs | tail`, which would report tail's.
RC_A="$(docker wait "$WRITER_A")"
RC_B="$(docker wait "$WRITER_B")"
WRITE_T1="$(now)"
note ""
note "writer A exit ${RC_A}   writer B exit ${RC_B}   wall time $(elapsed "$WRITE_T0" "$WRITE_T1")s"
[ "$RC_A" = "0" ] || { docker logs "$WRITER_A" >&2; fail "writer A exited ${RC_A}"; }
[ "$RC_B" = "0" ] || { docker logs "$WRITER_B" >&2; fail "writer B exited ${RC_B}"; }

# =============================================================================
say "6/13  The log as it ARRIVED, and the replay report"

RC_REPLAY=0
docker run --rm --network "$NET" "$IMAGE" cs-replay --store "http://${STORE}:7601" \
  > "${HERE}/02-replay-report.json" 2> "${WORK}/replay.err" || RC_REPLAY=$?
note "cs-replay exit ${RC_REPLAY} (measured without a pipe)"
if [ -s "${WORK}/replay.err" ]; then sed 's/^/   ! /' "${WORK}/replay.err"; fi

if [ "$RC_REPLAY" -eq 3 ]; then
  {
    echo "cs-replay exit 3 -- it REFUSED to render a verdict."
    cat "${WORK}/replay.err"
    echo
    jq '{events, causal_edges, orderings: [.orderings[] | {ordering, violation_count}]}' \
      "${HERE}/02-replay-report.json" 2>/dev/null || true
  } > "${HERE}/05-negative-no-causal-edges.txt"
  sed 's/^/   /' "${HERE}/05-negative-no-causal-edges.txt"
  fail "NOT PROVEN: the log has ZERO causal edges, so every ordering above reports
   zero violations -- including the wall-clock one, which is the ordering this
   whole demo exists to show failing.

   Nothing was demonstrated. Note the shape of the failure rather than the
   failure: 'no causality was violated' and 'no causality was present' produce
   the same number, and a checker that reports only that number cannot tell
   them apart. A green causality check over a log with no causal edges is the
   most reassuring output this demo can produce and the least informative.

   That is why cmd/replay exits 3 on zero edges instead of 0, and why the count
   of edges is printed beside every verdict."
fi
[ "$RC_REPLAY" -eq 0 ] || fail "cs-replay exited ${RC_REPLAY}: $(head -1 "${WORK}/replay.err")"

EVENTS="$(jqr "${HERE}/02-replay-report.json" '.events')"
EDGES="$(jqr "${HERE}/02-replay-report.json" '.causal_edges')"
GAP_MS="$(jqr "${HERE}/02-replay-report.json" '.median_inter_event_gap_ms')"
OBS_SKEW="$(jqr "${HERE}/02-replay-report.json" '.observed_wall_skew_ms')"

jq -r '.arrival_order | join(" ")' "${HERE}/02-replay-report.json" \
  | sed 's/^/   arrival order (store seq): /'
note "${EVENTS} events, ${EDGES} causal edges"
note "median inter-event gap  : ${GAP_MS}ms   (measured by the store's single clock)"
note "observed wall-clock skew: ${OBS_SKEW}ms  (measured from the records, not the flag)"

[ "$EDGES" -gt 0 ] || fail "zero causal edges in a run that was supposed to build them."
[ "$EVENTS" -eq $(( ROUNDS * 2 )) ] || fail "expected $(( ROUNDS * 2 )) events, got ${EVENTS}: the chain is incomplete."

# The skew is only a skew if it beats the gap. Measured, both, every run --
# not just on the control that exists to violate it.
if [ "$OBS_SKEW" -le "$GAP_MS" ]; then
  {
    echo "injected skew (flag)          : ${OFFSET_B}ms on writer B"
    echo "observed skew (from records)  : ${OBS_SKEW}ms"
    echo "median inter-event gap        : ${GAP_MS}ms"
    echo
    echo "The skew did not beat the gap, so the wall-clock replay had no reason"
    echo "to invert and its passing says nothing about clock skew."
  } > "${HERE}/04-negative-skew-too-small.txt"
  sed 's/^/   /' "${HERE}/04-negative-skew-too-small.txt"
  fail "NOT PROVEN: the observed skew (${OBS_SKEW}ms) is not larger than the median
   inter-event gap (${GAP_MS}ms). Under a skew smaller than the gap, wall-clock
   ordering and causal ordering AGREE -- the events are far enough apart in real
   time that even a wrong clock puts them in the right order.

   A green wall-clock replay under those conditions is not evidence that
   wall-clock ordering is safe. It is evidence that the experiment was not run.
   This is the control that stops the demo from congratulating itself: the
   inversion is a race between the skew and the gap, and the demo has to print
   both numbers or it is asserting a conclusion it did not measure."
fi
note "skew ${OBS_SKEW}ms > gap ${GAP_MS}ms: the inversion is possible. That is a"
note "  precondition, not a result -- step 7 is the result."

# =============================================================================
say "7/13  Replay by WALL CLOCK -- the causal violation, named"

WALL_V="$(jqr "${HERE}/02-replay-report.json" '.orderings[] | select(.ordering=="wall") | .violation_count')"
jq -r '.orderings[] | select(.ordering=="wall") | .order | join(" ")' "${HERE}/02-replay-report.json" \
  | sed 's/^/   order: /'
note ""
{
  echo "ordering: sort by the writer's own wall-clock timestamp"
  echo "violations: ${WALL_V} of ${EDGES} causal edges"
  echo
  jq -r '.orderings[] | select(.ordering=="wall") | .violations[] |
    "  \(.effect_id) [pos \(.effect_pos)] \(.effect_stamp)   was read BEFORE its cause\n" +
    "  \(.cause_id)  [pos \(.cause_pos)] \(.cause_stamp)   by \(.skew_ms)ms\n"' \
    "${HERE}/02-replay-report.json"
} > "${HERE}/03-replay-wall-clock.txt"
sed 's/^/   /' "${HERE}/03-replay-wall-clock.txt"

[ "$WALL_V" -gt 0 ] || fail "NOT PROVEN: the wall-clock replay reported ZERO causal violations under an
   observed skew of ${OBS_SKEW}ms against a ${GAP_MS}ms gap. Either the skew was not
   injected or the checker is not checking. Both readings are worse than a
   failure, because this is the run that would have been published as a success."
note ""
note "=> ${WALL_V} of ${EDGES} edges inverted. Every one of them is an effect whose"
note "   recorded timestamp is EARLIER than its cause's, because the process"
note "   that observed the cause had a clock ${SKEW_MS}ms behind the one that produced it."

# =============================================================================
say "8/13  Replay by HLC -- the identical records, the identical skew"

HLC_V="$(jqr "${HERE}/02-replay-report.json" '.orderings[] | select(.ordering=="hlc") | .violation_count')"
NC_V="$(jqr "${HERE}/02-replay-report.json" '.orderings[] | select(.ordering=="hlc-no-counter") | .violation_count')"
STRICT="$(jqr "${HERE}/02-replay-report.json" '.edges_strictly_after_cause')"
COUNTER_ONLY="$(jqr "${HERE}/02-replay-report.json" '.edges_ordered_by_counter_alone')"

jq -r '.orderings[] | select(.ordering=="hlc") | .order | join(" ")' "${HERE}/02-replay-report.json" \
  | sed 's/^/   order: /'
{
  echo "ordering: sort by the hybrid logical clock (l, c)"
  echo "  Kulkarni, Demirbas, Madappa, Avva & Leone, OPODIS 2014, Algorithm 1"
  echo
  echo "causal edges                          : ${EDGES}"
  echo "violations under (l, c)               : ${HLC_V}"
  echo "edges strictly after their cause      : ${STRICT} of ${EDGES}"
  echo "edges ordered by the COUNTER alone    : ${COUNTER_ONLY} of ${EDGES}"
  echo "violations if the reader ignores c    : ${NC_V}"
  echo
  jq -r '.edge_checks[] | "  \(.cause_id) -> \(.effect_id)  strictly_after=\(.strictly_after)  same_physical_component=\(.same_physical)"' \
    "${HERE}/02-replay-report.json"
} > "${HERE}/06-replay-hlc.txt"
sed 's/^/   /' "${HERE}/06-replay-hlc.txt"

if [ "$BREAK" = "hlc-no-counter" ]; then
  cp "${HERE}/06-replay-hlc.txt" "${HERE}/07-negative-hlc-no-counter.txt"
  {
    echo
    echo "variant: no-counter -- l is still max'd forward, c is pinned to 0."
    echo "wall-clock replay violations : ${WALL_V}"
    echo "HLC replay violations        : ${HLC_V}"
    echo "edges strictly after cause   : ${STRICT} of ${EDGES}"
  } >> "${HERE}/07-negative-hlc-no-counter.txt"
  [ "$HLC_V" -gt 0 ] || fail "the no-counter variant did NOT violate causality on this run (${HLC_V} violations).
   The control did not exercise its own failure, so it demonstrates nothing."
  fail "NOT PROVEN: this HLC has the logical counter dropped, and causality did not survive.
   ${HLC_V} of ${EDGES} causal edges are inverted under (l, c) ordering, and only ${STRICT} of
   ${EDGES} edges are strictly after their cause.

   Look at HOW it fails, because that is the dangerous part. Dropping c does
   not make timestamps go backwards -- l is still max'd forward on every
   receive, so this implementation passes every 'timestamps are monotonic'
   check anybody would think to write. What it loses is STRICTNESS: an effect
   and its cause get the IDENTICAL stamp. A tie.

   And a total order has to break a tie with something. The something an
   implementation reaches for is the physical clock it already has in hand --
   at which point the hybrid clock has silently become the wall clock again,
   for exactly the pairs of events where the two disagree. That is the whole
   failure: not a wrong answer, a missing distinction, filled in by the very
   quantity the algorithm existed to stop trusting."
fi

[ "$HLC_V" -eq 0 ] || fail "the HLC replay reported ${HLC_V} causal violations. The property this demo claims does not hold."
[ "$STRICT" -eq "$EDGES" ] || fail "only ${STRICT} of ${EDGES} edges are STRICTLY after their cause. A tie is not a
   preserved order -- it is an order the timestamp declined to state."
note ""
note "=> ${HLC_V} violations, and all ${STRICT} edges strictly after their cause."
note "   Same records. Same ${OBS_SKEW}ms skew. Same replay tool. Different clock."

# =============================================================================
say "9/13  What the logical counter is actually doing"
note "an HLC that never used its counter would be a wall clock with extra"
note "fields, so the number that matters is how often c decided the order."
note ""
note "edges whose two events share the SAME physical component l : ${COUNTER_ONLY} of ${EDGES}"
note "  -- for those, c is the ENTIRE ordering. l cannot separate them."
note ""
note "and the same records replayed by a reader that ignores c   : ${NC_V} violations"
note "  -- the counter has to be READ, not merely written. An implementation"
note "     that stores c and sorts by l alone is the wall-clock implementation"
note "     with a column nobody uses."
[ "$COUNTER_ONLY" -gt 0 ] || fail "NOT PROVEN: no causal edge shares a physical component, so the counter never
   broke a tie on this run and the HLC's correctness here is indistinguishable
   from the physical half doing all the work. The demo would be claiming a
   mechanism it did not exercise."
[ "$NC_V" -gt 0 ] || fail "NOT PROVEN: ignoring the counter produced ${NC_V} violations, so this run cannot
   show that reading c is load-bearing."

# =============================================================================
say "10/13  The other honest answer: Spanner's TrueTime"
note "presenting HLC as THE answer would be teaching a preference as a fact."
note "There is a second one, and it is the one that actually shipped at scale."
note ""
note "Corbett et al., \"Spanner: Google's Globally-Distributed Database\""
note "(OSDI 2012). TrueTime does not order around the uncertainty -- it BOUNDS"
note "it, with GPS receivers and atomic clocks per datacentre, and then WAITS"
note "it out: TT.now() returns an interval [earliest, latest], and a commit"
note "blocks until the interval has passed so no later transaction can be"
note "assigned an earlier timestamp. That buys something HLC cannot: external"
note "consistency against real time, so a client's own wall clock agrees."
note ""
note "The price, in this demo's own numbers:"
note "  observed uncertainty here        : ${OBS_SKEW}ms"
note "  a TrueTime commit-wait would be  : ~$(( OBS_SKEW * 2 ))ms added to EVERY write"
note "  what HLC added instead           : one 64-bit counter"
note ""
note "And the honest limit of this comparison: the uncertainty here is INJECTED,"
note "so this demo knows it exactly. Bounding it for real is TrueTime's entire"
note "engineering problem and needs hardware this laptop does not have. This"
note "demo cannot demonstrate TrueTime and does not pretend to -- it can only"
note "price the wait that the measured skew would require."
{
  echo "observed_uncertainty_ms=${OBS_SKEW}"
  echo "truetime_commit_wait_ms=$(( OBS_SKEW * 2 ))"
  echo "hlc_overhead=one 64-bit counter per event"
  echo "note=the uncertainty here is injected and therefore known; bounding it is"
  echo "     TrueTime's problem and is NOT demonstrated by this demo"
} > "${HERE}/08-truetime-price.txt"

# =============================================================================
say "11/13  The gate this cashes: verify-standard.sh's fitness-functions row"
note "the runtime half above shows what happens when ordering depends on a"
note "clock the code read for itself. This shows the production-skills probe"
note "can tell, from the repo alone, whether the rule that prevents it is"
note "enforced by something that RUNS."
note ""

# Three outcomes, three meanings, and only one of them is fatal.
#   0  the copy is byte-identical to the installed probe
#   1  it has DRIFTED -- a real defect: this demo would then be proving
#      something about code the framework no longer runs
#   2  cannot evaluate, because production-skills is not installed here. That
#      is the ordinary case for anybody cloning this repo, and it must not
#      abort the run.
VERBATIM_RC=0
bash "${HERE}/scripts/check-verbatim.sh" \
  "${CS_PROBE:-$HOME/dev/personal/production-skills/_shared/probes/verify-standard.sh}" \
  > "${WORK}/verbatim.txt" 2>&1 || VERBATIM_RC=$?
sed 's/^/   /' "${WORK}/verbatim.txt"
case "$VERBATIM_RC" in
  0) ;;
  1) fail "scripts/fitness-row.sh has DRIFTED from the installed probe. Everything this
   step concludes would be a statement about a gate the framework does not run." ;;
  *) note ""
     note "UNVERIFIED: production-skills is not installed on this machine, so the"
     note "claim that scripts/fitness-row.sh is byte-identical to the real probe"
     note "could not be checked. The rows below still execute and still prove"
     note "themselves; what is unproven here is their PROVENANCE. Install the"
     note "framework, or pass CS_PROBE=/path/to/verify-standard.sh, to close it." ;;
esac
note ""

ROW_OK=0
bash "${HERE}/scripts/fitness-row.sh" > "${WORK}/row-clean.txt" 2>&1 || ROW_OK=$?
{
  echo "--- the repo as committed: the clock arrives as a parameter"
  cat "${WORK}/row-clean.txt"
  echo "exit ${ROW_OK}"
} > "${HERE}/09-gate-fitness-row.txt"
sed 's/^/   /' "${HERE}/09-gate-fitness-row.txt"
[ "$ROW_OK" -eq 0 ] || fail "the fitness row did not PASS on the clean repo (exit ${ROW_OK})."
note ""
note "the row's detail is the interesting half: 'wall-clock allowlist entries: 0'."
note "The rule is not 'we try not to call the clock in the core' -- it is an"
note "allowlist with nothing on it, and adding an entry is a ratification."

# =============================================================================
say "12/13  Is that PASS worth anything? Mutate the core and find out."
note "a fitness suite exiting 0 is exactly the evidence a vacuous one produces."
note "Three mutations, each executed, each exit code measured WITHOUT a pipe --"
note "\`go test | grep\` reports grep's status, and grep exits 0 for 'I found the"
note "word FAIL', which would have this script certifying a green run as red."
note ""

# --- mutation 1: the core reads the wall clock -------------------------------
cat > "${HERE}/internal/domain/zz_mutation.go" <<'GO'
package domain

import "time"

// MUTATION, written by run-demo.sh step 11 and removed at the end of it.
func nowFromCore() int64 { return time.Now().UnixMilli() }

var _ = nowFromCore
GO
MUT1_RC=0
bash "${HERE}/scripts/fitness-row.sh" > "${WORK}/row-mut1.txt" 2>&1 || MUT1_RC=$?
MUT1_TEST="$(go test ./internal/architecture -count=1 2>&1 | sed -n '2p' || true)"
/bin/rm "${HERE}/internal/domain/zz_mutation.go"

# --- mutation 2: the core is EMPTY, the fitness function unchanged -----------
# Done in a COPY so an interrupted run cannot leave this repo without a core.
MUTDIR="${WORK}/mutant-empty-core"
mkdir -p "$MUTDIR"
# Copy the three things the fitness suite needs, by name. NOT `cp -R "$HERE/."`
# -- $MUTDIR lives under $HERE/work, so that copies the destination into
# itself. It terminated here and was cleaned up afterwards, which is exactly
# why it would have survived review: a self-referential copy that happens to
# finish is still a self-referential copy, and it grows with the evidence
# files.
cp "${HERE}/go.mod" "$MUTDIR/"
cp -R "${HERE}/internal" "${HERE}/scripts" "$MUTDIR/"
/bin/rm "${MUTDIR}/internal/domain/hlc.go" "${MUTDIR}/internal/domain/replay.go"
# The copy must actually contain the suite, or both mutations below would be
# measuring an empty directory and agreeing for the wrong reason.
[ -f "${MUTDIR}/internal/architecture/boundaries_test.go" ] \
  || fail "the mutant copy has no fitness suite; mutations 2 and 3 would be measuring nothing."
MUT2_RC=0
( cd "$MUTDIR" && bash scripts/fitness-row.sh ) > "${WORK}/row-mut2.txt" 2>&1 || MUT2_RC=$?
MUT2_TEST="$( cd "$MUTDIR" && go test ./internal/architecture -count=1 2>&1 | sed -n '2p' || true)"

# --- mutation 3: the same empty core, with THE TEMPLATE'S version of the -----
# guard. This is the control that says whether the guard is mine or the
# framework's, and the answer changes what this demo is reporting.
MUTDIR2="${WORK}/mutant-template"
mkdir -p "$MUTDIR2"
cp "${MUTDIR}/go.mod" "$MUTDIR2/"
cp -R "${MUTDIR}/internal" "${MUTDIR}/scripts" "$MUTDIR2/"
python3 - "$MUTDIR2/internal/architecture/boundaries_test.go" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
guard = '''	// Zero inputs and zero findings are different outcomes and must be
	// different verdicts.
	if scanned == 0 {
		t.Fatalf("scanned 0 non-test .go files under %s: this fitness function checked NOTHING, which is not the same as finding nothing", directory)
	}
'''
if guard not in s:
    sys.exit("the scanned-count guard was not found; this control would be comparing the file to itself")
open(p, 'w').write(s.replace(guard, ''))
PY
MUT3_RC=0
( cd "$MUTDIR2" && bash scripts/fitness-row.sh ) > "${WORK}/row-mut3.txt" 2>&1 || MUT3_RC=$?

{
  echo "MUTATION 1 -- internal/domain calls the wall clock directly"
  cat "${WORK}/row-mut1.txt"
  echo "  ${MUT1_TEST}"
  echo
  echo "MUTATION 2 -- internal/domain emptied; the fitness function unchanged"
  cat "${WORK}/row-mut2.txt"
  echo "  ${MUT2_TEST}"
  echo
  echo "MUTATION 3 -- the SAME empty core, with prod-new/template's version of"
  echo "              assertTextBanned (this repo's scanned-count guard removed)"
  cat "${WORK}/row-mut3.txt"
  echo
  echo "exit codes, measured without a pipe:"
  echo "  clean repo                            : ${ROW_OK}"
  echo "  mutation 1 (core reads the clock)     : ${MUT1_RC}"
  echo "  mutation 2 (core emptied, guard on)   : ${MUT2_RC}"
  echo "  mutation 3 (core emptied, guard off)  : ${MUT3_RC}"
} > "${HERE}/10-gate-non-vacuity.txt"
sed 's/^/   /' "${HERE}/10-gate-non-vacuity.txt"

[ "$MUT1_RC" -ne 0 ] || fail "the fitness suite stayed GREEN with the wall clock called from the core. It is
   decoration, and the PASS in step 10 certifies nothing."
[ "$MUT2_RC" -ne 0 ] || fail "the fitness suite stayed GREEN over an EMPTY core. A gate that reports PASS
   having read no files is worse than no gate."

if [ "$BREAK" = "empty-core-fitness" ]; then
  {
    echo "the core: emptied (internal/domain has no non-test .go files)"
    echo "the fitness function: prod-new/template's assertTextBanned, verbatim"
    cat "${WORK}/row-mut3.txt"
    echo "exit ${MUT3_RC}"
  } > "${HERE}/11-negative-empty-core-fitness.txt"
  sed 's/^/   /' "${HERE}/11-negative-empty-core-fitness.txt"
  [ "$MUT3_RC" -eq 0 ] || fail "the template's version went RED over the empty core too (exit ${MUT3_RC}), so this
   control does not draw the contrast it exists to draw and the finding it
   reports may already be fixed upstream. Re-check the template before quoting
   this."
  fail "NOT PROVEN: the gate certified a core it never read.

   prod-new/template/internal/architecture/boundaries_test.go's assertTextBanned
   walks a directory and fails on any file containing the banned identifier. Over
   a directory with no files it walks nothing, finds nothing, and returns
   cleanly -- so the suite is GREEN and verify-standard.sh's fitness-functions
   row renders:

     $(cat "${WORK}/row-mut3.txt")

   Read that line as an auditor would. It says the suite is green AND that the
   wall-clock allowlist has zero entries: the two most reassuring facts the row
   can report, produced by a repo whose core was not examined at all.

   This is not a hypothetical and it is not this demo's bug. It was found by
   mutation-testing this demo's OWN assertion -- removing the scanned-count
   guard to check whether it was load-bearing -- and the answer was that the
   upstream template does not have it, so every repo prod-new scaffolds inherits
   the same silence. It reaches production the ordinary way: a refactor moves
   internal/domain, or renames it, or the layer list in the test drifts from the
   directory layout, and the row goes on saying PASS.

   The fix is four lines and is in this repo:
   internal/architecture/boundaries_test.go counts the files it scanned and
   fails on zero, which is mutation 2 above going RED where mutation 3 goes
   green. Zero inputs and zero findings are different outcomes and must be
   different exit codes."
fi

[ "$MUT3_RC" -eq 0 ] || note "NOTE: the template's version now goes RED too (exit ${MUT3_RC}); the finding this
   demo reports upstream may have been fixed. Re-read the template."
note ""
note "=> the gate is load-bearing for what it reads, and silent about what it"
note "   does not. Mutation 3 is the interesting one, and CS_BREAK=empty-core-"
note "   fitness runs it as a control."

# =============================================================================
say "13/13  What was proven"
cat <<TXT
  Two Go writers in separate containers appended ${EVENTS} events to a shared
  ordered store, ${EDGES} of them carrying a happens-before edge recorded at write
  time: B blocked until A's event existed, READ it, and only then wrote.

  Writer B's clock was ${SKEW_MS}ms behind writer A's -- injected at the clock PORT,
  because step 3 measured both external injectors and neither can reach a Go
  process on this stack. Observed skew ${OBS_SKEW}ms against a ${GAP_MS}ms inter-event gap.

  The same ${EVENTS} records, replayed three ways:

    by wall clock          ${WALL_V} of ${EDGES} causal edges INVERTED -- effects read before
                           their causes, each named with the two timestamps
    by HLC (l, c)          ${HLC_V} violations, ${STRICT} of ${EDGES} edges strictly after their cause
    by l alone, ignoring c ${NC_V} violations -- the counter has to be read, not just written

  ${COUNTER_ONLY} of ${EDGES} edges share a physical component, so for those the logical
  counter is the entire ordering.

  Four ways to be wrong were run and each exited non-zero:

    CS_BREAK=skew-too-small       skew below the gap: wall-clock ordering agrees, and proves nothing
    CS_BREAK=hlc-no-counter       the counter dropped: causality lost to a TIE, not an inversion
    CS_BREAK=no-causal-edges      a replay with nothing to check reports zero violations
    CS_BREAK=empty-core-fitness   the gate reporting PASS over a core it never read

  And the static gate: verify-standard.sh's fitness-functions row PASSes this
  repo with an empty wall-clock allowlist -- and goes RED when the core calls
  the clock, and RED when the core is empty, which the framework's own template
  currently does not.

  Tear down with: ./teardown.sh
TXT

PREFLIGHT_T1="$(now)"
note ""
note "total wall time: $(elapsed "$PREFLIGHT_T0" "$PREFLIGHT_T1")s"
