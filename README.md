# A replay that reads the effect before the cause — a demo you can run

**The property.** Ordering derived from wall-clock timestamps **inverts under
clock skew**: replay a log sorted by the timestamps its writers recorded, and
you can read an effect *before* its cause. A hybrid logical clock, given the
identical records and the identical skew, preserves causality — and the
component doing that work is the one an incomplete implementation drops.

This demo runs both, side by side, on the same 16 events, and prints the two
timestamps that produced each inversion by name.

It exists to argue for one specific rule in the production-skills framework —
*the core does not read the wall clock; it arrives as an injected port* — which
is usually defended as "testability". That is the small reason. The large one
is here.

---

## Why it matters

Almost every system that has to put events in an order reaches for a
timestamp, because a timestamp is already there and already looks like an
order. It is not one. A timestamp is a reading of a clock that some *other*
machine took, and the relationship between two such readings is whatever NTP,
a VM suspend, a leap smear, or a dead `chronyd` last left it.

The failure this produces is not a crash. It is a system that reorders two
events, silently, and then computes on the reordered version:

- a ledger applies a debit before the credit that funded it, and the balance
  check that would have caught it runs on the reordered state;
- a last-write-wins merge keeps the *older* write because the older write's
  clock was ahead;
- an audit replay reconstructs a sequence in which a user's action precedes
  the event that triggered it, and the reconstruction is authoritative because
  it is what the log says.

None of those page anybody. All of them are the same defect: an order was
inferred from a quantity that does not carry ordering information across
processes.

The framework's rule — clock, randomness and IDs arrive as parameters — is
what makes the alternative reachable. Not because injection is tidy, but
because a core that reads the clock itself has **no seam to inject a correct
ordering into**, and no seam to inject a *wrong* clock into either. It cannot
be given a hybrid logical clock, and it cannot be tested under skew. That
second half is the part this demo discovered the hard way: see *The mechanism
this actually used*, below.

---

## The source

- **Kulkarni, Demirbas, Madappa, Avva & Leone**, "Logical Physical Clocks and
  Consistent Snapshots in Globally Distributed Databases", *OPODIS 2014*
  (LNCS 8878, pp. 17–32). The HLC. `internal/domain/hlc.go` implements its
  Algorithm 1 directly, and the demo's `no-counter` control is the same
  algorithm with `c` removed.
- **Lamport**, "Time, Clocks, and the Ordering of Events in a Distributed
  System", *CACM* 21(7), July 1978, pp. 558–565. The happens-before relation.
  This demo does not infer it: writer B blocks until A's event exists, **reads
  it**, and only then writes, recording the edge at write time.
- **Corbett et al.**, "Spanner: Google's Globally-Distributed Database",
  *OSDI 2012*. The other honest answer — bound the uncertainty with GPS and
  atomic clocks, then *wait it out* before committing. Step 10 prices it
  against this run's own measured skew rather than dismissing it, because a
  demo that presents HLC as the only option is teaching a preference as a
  fact.
- **prod-implement** `SKILL.md`, "Zone discipline": *`core`: pure — no I/O, no
  clock/random/ID calls (they arrive as parameters)*. The rule this cashes.

---

## Run it

Requirements: `docker`, `go`, `python3`, `jq`, `lsof`. No cloud, no paid
services, nothing outside this machine. Every resource is `cs-`-prefixed and
the one published port is **7601**.

```bash
./run-demo.sh                              # the validated run; exits 0
CS_BREAK=skew-too-small      ./run-demo.sh # exits 1
CS_BREAK=hlc-no-counter      ./run-demo.sh # exits 1
CS_BREAK=no-causal-edges     ./run-demo.sh # exits 1
CS_BREAK=empty-core-fitness  ./run-demo.sh # exits 1
./teardown.sh                              # removes everything, then counts what survives
```

The run is idempotent: it tears down before it starts. `./teardown.sh` is safe
to run repeatedly and safe on a machine that never ran the demo.

If `production-skills` is not installed, step 11 says so out loud and
continues — what is lost is the *provenance* claim for the vendored gate, not
the gate. Point it at yours with `CS_PROBE=/path/to/verify-standard.sh`.

Total runtime, measured across runs on this laptop: **13.5s–18.8s**, including
the image build.

---

## What you should see, and what each line proves

| Step | What it prints | What that proves |
|---|---|---|
| 3/13 | `cs-nstest-1 time=time:[4026531834]` / `cs-nstest-2 time=time:[4026531834]`, with `pid=pid:[4026534738]` / `pid=pid:[4026535144]` | Two **concurrent** containers share one time namespace. The differing PID namespaces are the control: they prove the comparison can tell two namespaces apart, so the identical time namespace is a finding and not an artefact of reading the same container twice. There is one clock behind every container on this host. |
| 3/13 | `date -s without CAP_SYS_TIME : exit 1` and `its output : Tue Jan 1 00:00:00 UTC 2030 date: cannot set date: ...` | The command prints the date it *would* have set, next to its own refusal. **Read the exit code, not the output.** |
| 3/13 | `date (libc program) : +3600s` vs `cs-nowprobe-dyn (Go, -linkmode=external) : +2ms` | libfaketime works — the `date` line is the positive control — and does **not** reach Go. The dynamic build is what makes this a statement about Go rather than about the linker: `ldd` resolves it against musl, so `LD_PRELOAD` *is* consulted, and the clock still does not move. |
| 5/13 | `writer A offset 0ms` / `writer B offset -3000ms`, `writer A exit 0 writer B exit 0` | The skew is injected at the **clock port**, and the exit codes come from `docker wait`, which returns the container's status — not from `docker logs \| tail`, which would return `tail`'s. |
| 6/13 | `16 events, 15 causal edges` … `median inter-event gap : 11ms` … `observed wall-clock skew: 3001ms` | The skew is **measured from the records**, not read back off the flag that set it. And the gap is measured by the store's single clock — the one reference frame in the system. |
| 6/13 | `skew 3001ms > gap 11ms: the inversion is possible. That is a precondition, not a result` | The inversion is a **race between the skew and the gap**. The demo prints both numbers on every run, including the runs that pass, or it would be asserting a conclusion it did not measure. `CS_BREAK=skew-too-small` is this guard firing. |
| 7/13 | `order: b1 b2 b3 b4 b5 b6 b7 b8 a1 a2 …` then `b1 [pos 0] wall=1787884406525 was read BEFORE its cause / a1 [pos 8] wall=1787884408981 by 2456ms` | **The property.** Every `b` sorts ahead of the `a` that caused it. The violation names both events and both timestamps, so the claim is checkable against the numbers rather than believed. `8 of 15` — the other 7 edges run the other way (A caused by B) and the skew does not invert those, which is the honest count, not a rounded one. |
| 8/13 | `order: a1 b1 a2 b2 …`, `violations under (l, c) : 0`, `edges strictly after their cause : 15 of 15` | Identical records, identical skew, identical replay tool. The only thing that changed is which field the order was derived from. |
| 8/13 | `edges ordered by the COUNTER alone : 8 of 15` | The counter is **load-bearing on this run**, not just present. For those 8 edges the two events share the same physical component `l`; `c` is the entire ordering. Without this number, the HLC's correctness would be indistinguishable from the physical half doing all the work. |
| 8/13 | `violations if the reader ignores c : 8` | The counter has to be **read**, not merely written. An implementation that stores `c` and sorts by `l` alone is the wall-clock implementation with a column nobody uses. |
| 10/13 | `a TrueTime commit-wait would be ~6002ms added to EVERY write` vs `what HLC added instead: one 64-bit counter` | The trade, priced in this run's own measured uncertainty — and immediately followed by what the demo cannot do: the uncertainty here is *injected*, so it is known. Bounding it for real is TrueTime's entire engineering problem. |
| 11/13 | `verbatim: 30 lines byte-identical to …/verify-standard.sh`, then `fitness-functions PASS … wall-clock allowlist entries: 0` | The **static gate**, run from code copied byte-for-byte out of the real probe, with a checker that proves the copy has not drifted. The detail is the interesting half: the rule is an allowlist with nothing on it, and adding an entry is a ratification. |
| 12/13 | `mutation 1 … : 1`, `mutation 2 … : 1`, `mutation 3 … : 0` | The gate is **non-vacuous**, proven by mutation, exit codes measured **without a pipe** (`go test … \| grep` reports grep's status, and grep exits 0 for "I found the word FAIL"). Mutation 3 is the finding — see below. |

---

## The four ways to be wrong, each executed

### `CS_BREAK=skew-too-small` — the skew never beat the gap

```
   injected skew (flag)          : -2ms on writer B
   observed skew (from records)  : 3ms
   median inter-event gap        : 12ms

!! NOT PROVEN: the observed skew (3ms) is not larger than the median
   inter-event gap (12ms). Under a skew smaller than the gap, wall-clock
   ordering and causal ordering AGREE -- the events are far enough apart in real
   time that even a wrong clock puts them in the right order.
```

Exit **1**. This is the control that stops the demo congratulating itself. A
green wall-clock replay under a 3ms skew is not evidence that wall-clock
ordering is safe; it is evidence that the experiment was not run. The guard is
armed on *every* run, not only this one.

### `CS_BREAK=hlc-no-counter` — the classic incomplete implementation

```
   order: b1 a1 b2 a2 b3 a3 b4 a4 b5 a5 b6 a6 b7 a7 b8 a8
   violations under (l, c)               : 8
   edges strictly after their cause      : 7 of 15
     a1 -> b1  strictly_after=false  same_physical_component=true
     b1 -> a2  strictly_after=true   same_physical_component=false
     …
```

Exit **1**. Look at *how* it fails. Dropping `c` does not make timestamps go
backwards — `l` is still max'd forward on every receive, so this
implementation passes every "timestamps are monotonic" check anybody would
think to write. What it loses is **strictness**: an effect and its cause get
the identical stamp. A tie.

And a total order has to break a tie with *something*. The something an
implementation reaches for is the physical clock it already has in hand — at
which point the hybrid clock has silently become the wall clock again, for
exactly the pairs of events where the two disagree. The recovered order,
`b1 a1 b2 a2 …`, is the wall-clock order.

Not a wrong answer: a **missing distinction**, filled in by the very quantity
the algorithm existed to stop trusting.

### `CS_BREAK=no-causal-edges` — a replay with nothing to check

```
   cs-replay exit 3 (measured without a pipe)
   {
     "events": 16,
     "causal_edges": 0,
     "orderings": [
       { "ordering": "wall",           "violation_count": 0 },
       { "ordering": "hlc",            "violation_count": 0 },
       { "ordering": "hlc-no-counter", "violation_count": 0 }
     ]
   }
```

Exit **1**. The writers ran without reading each other, so no happens-before
edge was recorded — and *the wall-clock ordering reports zero violations*, the
same as HLC. "No causality was violated" and "no causality was present"
produce the identical number, and a checker that reports only that number
cannot tell them apart. It is the most reassuring output this demo can produce
and the least informative.

That is why `cmd/replay` exits **3** on zero edges rather than 0, and why the
edge count is printed beside every verdict.

### `CS_BREAK=empty-core-fitness` — the gate certifying a core it never read

**This one was promoted from a mutation, not designed in.** It is a defect in
the shared template, found by breaking this demo's own assertion to check
whether it was load-bearing.

```
MUTATION 2 -- internal/domain emptied; the fitness function unchanged
fitness-functions      FAIL fitness suite in internal/architecture is RED
      boundaries_test.go:41: scanned 0 non-test .go files under …/internal/domain:
      this fitness function checked NOTHING, which is not the same as finding nothing

MUTATION 3 -- the SAME empty core, with prod-new/template's version of
              assertTextBanned (this repo's scanned-count guard removed)
fitness-functions      PASS fitness suite green in internal/architecture; wall-clock allowlist entries: 0

exit codes, measured without a pipe:
  clean repo                            : 0
  mutation 1 (core reads the clock)     : 1
  mutation 2 (core emptied, guard on)   : 1
  mutation 3 (core emptied, guard off)  : 0
```

Exit **1**. `prod-new/template/internal/architecture/boundaries_test.go`'s
`assertTextBanned` walks a directory and fails on any file containing the
banned identifier. Over a directory with **no files** it walks nothing, finds
nothing, and returns cleanly — so the suite is green and
`verify-standard.sh`'s `fitness-functions` row renders:

```
fitness-functions      PASS fitness suite green in internal/architecture; wall-clock allowlist entries: 0
```

Read that as an auditor would. It says the suite is green **and** that the
wall-clock allowlist has zero entries: the two most reassuring facts the row
can report, produced by a repo whose core was not examined at all.

It reaches production the ordinary way — a refactor moves `internal/domain`,
or renames it, or the layer list in the test drifts from the directory layout
— and the row goes on saying PASS. The fix is four lines and is in this repo:
`internal/architecture/boundaries_test.go` counts the files it scanned and
fails on zero. Mutation 2 is that fix going RED where mutation 3 goes green.

Zero inputs and zero findings are different outcomes and must be different
exit codes.

---

## The mechanism this actually used, and why

The brief for this demo named libfaketime or an injected offset, "whichever
you can actually make work". Step 3 **measures** both candidates before
choosing, and prints the inventory (`01-injector-inventory.txt`):

**Candidate 1 — a per-container clock (time namespaces / `CAP_SYS_TIME`).
UNAVAILABLE, and dangerous.** Two concurrent containers report the *same* time
namespace inode while reporting *different* PID namespace inodes. Docker
Desktop does not give containers their own time namespace, so there is one
clock behind all of them. `date -s` under `--cap-add SYS_TIME` therefore does
not skew *a* container — it moves the shared VM clock and takes every other
container on the machine with it.

That is not a prediction. It happened while this demo was being built: a probe
run with `--cap-add SYS_TIME` moved the Docker VM to the year 2030, and every
other container on this laptop went with it until the clock was set back. The
demo therefore checks the namespaces (non-destructive) and **declines to
perform the write**, saying so in its own output. Refusing this mechanism is a
safety decision, not a packaging one.

**Candidate 2 — libfaketime via `LD_PRELOAD`. UNAVAILABLE for Go.** Measured:

```
  date            (libc program)            : +3600s  under FAKETIME=+3600s
  cs-nowprobe     (Go, static)              : +2ms
  cs-nowprobe-dyn (Go, -linkmode=external)  : +2ms
    	libc.musl-aarch64.so.1 => /lib/ld-musl-aarch64.so.1
```

`date` is the positive control: the injector works. The Go binary moves by the
2ms the two invocations took, i.e. not at all. The **dynamic** build is what
makes this a claim about Go rather than about the linker — `ldd` resolves it
against musl, so `LD_PRELOAD` is consulted, and the clock still does not move.
The Go runtime reads the clock through the vDSO directly and never calls libc,
so there is no symbol for a shim to interpose.

(The first version of that stage set `CGO_ENABLED=1` and nothing else, which
still produces a static binary because `cmd/nowprobe` contains no cgo. `ldd`
said "Not a valid dynamic program" and the measurement would have been
confounded by the linker instead of controlled for it. `-linkmode=external` is
in the Dockerfile for that reason.)

**What was used: an offset injected at the writer's clock port.** Each writer
takes `--offset-ms` and adds it to its single clock read, in `cmd/writer`'s
`nowMS()`. `internal/domain` receives an `int64`.

This is not a consolation prize, and the demo says so in its own output. Both
external mechanisms failed for the same underlying reason: **the clock a
process reads is not addressable from outside the process on this stack.** The
only place left to inject is the seam the code itself provides — which is
precisely the rule this demo exists to argue for. A core that called the clock
directly would have no seam, and this experiment could not have been run
against it at all.

---

## What this demo does **not** prove

- **It does not prove HLC is the right answer for your system.** It proves the
  wall clock is the wrong one for *ordering causally related events*, and that
  HLC survives a skew the wall clock does not. Spanner's answer — bound the
  uncertainty, wait it out — buys **external consistency** that HLC cannot:
  agreement with real time, so a client's own clock agrees with the order.
  Step 10 prices that at ~6002ms of commit-wait against this run's measured
  3001ms uncertainty, and that price is why most systems do not pay it. It is
  a trade, not a ranking.
- **It does not demonstrate TrueTime.** The uncertainty here is *injected* and
  therefore exactly known. Bounding real clock uncertainty is TrueTime's whole
  engineering problem and needs GPS receivers and atomic clocks. This demo can
  only price the wait the measured skew would require.
- **It does not prove the skew is realistic.** 3000ms is a chosen number,
  representative of a suspended VM or a week of dead `ntpd`, not measured from
  a fleet. What the demo does establish mechanically is the *relationship*
  that matters: the skew must exceed the inter-event gap, and both numbers are
  printed every run.
- **It does not exercise a real network.** The two writers are on a docker
  bridge on one host. Real skew arrives with real latency, partitions and
  retries, and this demo has none of those. That is §20's territory, not this
  one's.
- **It does not prove HLC's bounded drift.** Kulkarni et al. prove `l` stays
  within ε of physical time given bounded clock drift. Sixteen events over one
  second cannot test that, and the demo asserts nothing about it.
- **It does not prove the `time.Now` ban catches every wall-clock read.** The
  fitness function is a **text scan**, exactly as the upstream template is. It
  catches `time.Now`, the `"time"` import, and `"math/rand"`. A core that read
  the clock through an indirection the scan does not spell — a helper in
  another package, a syscall, a build-tag'd file — would pass. `TestCoreDomain_
  ImportsNoTimePackage` narrows this by banning the import rather than only the
  call, which is why `time.Since` / `time.Tick` / `time.After` are covered too;
  it does not close it.
- **The probe row's allowlist count is a heuristic and this demo cashes it
  anyway.** `wall-clock allowlist entries: N` is computed by
  `grep -A3 … | grep -c '"'` over the three lines following the map
  declaration. This repo's file is laid out so that count is honest; a file
  laid out differently could report a wrong number without anything failing.
  Flagged rather than fixed — the row is the framework's, not this demo's.
- **A single run is not a distribution.** The inter-event gap here is ~11ms
  because both writers poll at 20ms on an idle laptop. On a loaded machine the
  gap widens; the guard in step 6 is what makes that visible rather than
  silently degrading the experiment.

---

## How this becomes a production-skills gate

**Dimension:** `dimensions.md` **§27, Deterministic simulation (advisory)** —
specifically its prerequisite clause, which is the part that already applies to
every repo on the standard today:

> The prerequisites are the expensive part, and this scaffold already has
> them. `prod-new` injects the clock, the randomness and the id generator as
> ports rather than letting the core reach for them, keeps the decision core
> pure, and enforces exactly that with fitness functions (§1) — named, because
> a claim of injectability with no enforcing test behind it is the thing this
> dimension breaks on.

and its inventory line:

> whether clock, randomness and identifiers are injected at every point the
> core reads them, **with the fitness function that proves it NAMED** (§16's
> rule applies — an injected port that the entrypoint constructs and discards
> is not injection)

and its vacuous form, which is this demo's `hlc-no-counter` and
`empty-core-fitness` controls in the framework's own words:

> **One bypassed source of nondeterminism.** A single `time.Now()` in the core,
> one package-level `math/rand`, one map iteration whose order reaches an
> output, and the seed no longer determines the run — silently.

**Tier-policy key:** `defaults.simulation` in
`_shared/tier-policy.yaml` — `mode: advisory`,
`stage1: seeded_fault_schedule_over_app_layer`,
`promotion_condition: first_seed_found_defect`. Its comment block names the
prerequisite this demo is about:

> the scaffold injects clock, randomness and IDs, and keeps a pure decision
> core (`operational_determinism` below, and the three architectural zones)

Note the citation precisely, because it is easy to over-claim: **the injected
clock has no dedicated key of its own.** It is a *prerequisite* recorded in
`simulation`'s comment and a *rule* in `prod-implement`'s zone discipline, and
the thing that actually enforces it in CI is the probe row below. The honest
statement is that this demo supplies the missing *argument* for a rule the
framework already levies, plus one fix to the artifact that enforces it.

**Probe row:** `fitness-functions` in `_shared/probes/verify-standard.sh`. The
row is vendored verbatim into `scripts/fitness-row.sh` and `scripts/check-
verbatim.sh` diffs the copy against the installed probe on every run, so
"copied verbatim" decays loudly rather than quietly. The row's detail string
`wall-clock allowlist entries: 0` is the enforcement: the rule is an allowlist
with nothing on it, and adding an entry is a ratification.

**Vehicle: [A] — per repo.** The mechanism is a Go fitness suite and it ships
in `prod-new/template/internal/architecture/`, is scored by a row already in
`verify-standard.sh`, and becomes a gap-report row and a plan task for
brownfield repos through `prod-bootstrap`. Nothing here is platform-level;
there is no org-wide control to install.

**What this demo would change in the framework, concretely:**

1. **Fix `prod-new/template/internal/architecture/boundaries_test.go`:**
   `assertTextBanned` must count the non-test `.go` files it scanned and
   `t.Fatalf` on zero. Four lines, proven by mutation 2 vs mutation 3 above.
   This is a defect in `_shared`-adjacent tooling and therefore propagates to
   every repo the standard installs into — it should be fixed there, not only
   where it surfaced.
2. **Promote §27's inventory line into the row's detail.** The row already
   reports the allowlist count; it does not report whether the layers it
   scanned exist. With fix (1) that becomes a red row instead of a green one,
   at no extra cost.
3. **Cite this demo in §27** as the executable argument for the prerequisite.
   The dimension asserts that injected clocks are "the expensive part" already
   in place, without anywhere showing what they buy. Checked before claiming
   it: `dimensions.md` currently cites **no** demo, from any of the nine —
   `demos/INDEX.md` links dimensions to demos and nothing links back. That is
   a one-directional index, and §27 is a good place to start closing it.

---

## Files

| File | What it is |
|---|---|
| `run-demo.sh` | The whole demonstration, thirteen steps, start to finish |
| `teardown.sh` | Removes every `cs-*` container, network and image, then **counts** what survives |
| `Dockerfile` | One image, four binaries; every pin carries the reason it matters |

### The code under test

| File | What it is |
|---|---|
| `internal/domain/hlc.go` | The HLC (Kulkarni et al., Algorithm 1) and the counter-dropped control variant. **Pure**: every clock reading arrives as a parameter |
| `internal/domain/replay.go` | The three orderings, the causal-violation detector, the edge counters |
| `internal/domain/hlc_test.go` | Unit tests, including the tie the no-counter variant produces |
| `internal/architecture/boundaries_test.go` | The fitness function the probe runs — plus the scanned-count guard the template lacks |
| `cmd/store/main.go` | The shared ordered store. One process, one clock: the reference frame |
| `cmd/writer/main.go` | A writer. **The only place a clock is read**, and where the offset is injected |
| `cmd/replay/main.go` | Replays the log three ways; exits 3 rather than 0 when there is nothing to check |
| `cmd/nowprobe/main.go` | Prints `time.Now().UnixMilli()`. Exists for one measurement: does the injector reach Go? |
| `scripts/fitness-row.sh` | The probe's `fitness-functions` row, copied byte-for-byte |
| `scripts/check-verbatim.sh` | Re-extracts and diffs it, so "verbatim" is checkable. Exit 0 / 1 / 2 — identical / drifted / could not check |

### Evidence, from the runs recorded here

| File | What it is |
|---|---|
| `01-injector-inventory.txt` | Both candidate injectors measured, and the mechanism actually chosen |
| `02-replay-report.json` | The full replay: every event, every ordering, every edge check |
| `03-replay-wall-clock.txt` | The 8 inversions, each naming both events and both timestamps |
| `04-negative-skew-too-small.txt` | Skew 3ms against a 12ms gap: the experiment that did not run |
| `05-negative-no-causal-edges.txt` | Zero edges, zero violations under every ordering |
| `06-replay-hlc.txt` | 0 violations, 15/15 strictly after cause, 8/15 ordered by the counter alone |
| `07-negative-hlc-no-counter.txt` | The counter dropped: 8 violations, and the ties that produced them |
| `08-truetime-price.txt` | The commit-wait the measured skew would require, and what is not demonstrated |
| `09-gate-fitness-row.txt` | The probe row on the clean repo: PASS, allowlist entries 0 |
| `10-gate-non-vacuity.txt` | The three mutations and their exit codes, measured without a pipe |
| `11-negative-empty-core-fitness.txt` | The template's fitness function certifying an empty core |

---

## Six things this demo cost to learn

1. **`--cap-add SYS_TIME` + `date -s` moved the shared Docker VM clock to
   2030, and every container on the laptop went with it.** Containers on
   Docker Desktop do not get their own time namespace. Verified afterwards
   non-destructively by comparing namespace inodes across two *concurrent*
   containers — the sequential version of that check was unsound, because
   inode numbers are reused.

2. **`CGO_ENABLED=1` alone does not produce a dynamically linked Go binary.**
   Without cgo in the package, Go links statically anyway, `ldd` says "Not a
   valid dynamic program", and the libfaketime measurement would have been
   confounded by the linker rather than controlled for it.
   `-ldflags '-linkmode=external'` is what makes the control a control.

3. **`docker run … sh -s <<EOF` without `-i` runs nothing and exits 0.** stdin
   is not attached, `sh` reads EOF, and the output file is *empty rather than
   missing* — so a reader that parses it gets zeros and concludes the injector
   does not work. The guard that refuses empty deltas is the only reason that
   empty file was not published as a measurement.

4. **The first verbatim-extraction anchor stopped at the wrong `fi`.** There is
   an earlier column-0 `fi` in the probe closing the `if [[ -z "$fitness_dir" ]]`
   fallback, so the extraction stopped a third of the way through and the
   checker reported DRIFTED on a copy that had not drifted. Found by *running*
   it, not by reading it. A false alarm is not a harmless failure mode — it is
   the one that gets a checker deleted.

5. **A bad value in an `if` condition SKIPS the guard rather than failing it.**
   Found in this repo's own review, measured in bash:

   ```
   $ X=""; if [ "$X" -le 5 ]; then echo FIRED; else echo SKIPPED; fi
   bash: [: : integer expected
   SKIPPED
   ```

   The test errors, `if` reads that as false, and the run continues as though
   the condition had been checked and passed — under `set -e` too, because a
   failing condition in an `if` is not an error. Five of the seven values this
   script compares were being extracted with a raw `jq` that returns an empty
   string for a filter matching nothing. They all go through `jqr` now, which
   fails loudly on absent data.

6. **The fitness function the framework ships passes over a core with no
   files in it.** Found by removing this repo's own scanned-count guard to see
   whether it was load-bearing, which is the whole point of mutating your own
   assertions. It became `CS_BREAK=empty-core-fitness`, and it is the sharpest
   thing in this repo.
