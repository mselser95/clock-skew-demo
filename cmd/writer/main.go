// cs-writer: one of the two writers.
//
// This is the SHELL zone, and it is where the clock skew is injected. The
// process reads the real clock exactly once per event, in nowMS(), adds the
// offset it was given on the command line, and hands the resulting int64 to
// internal/domain as a PARAMETER. internal/domain never learns that a clock
// exists.
//
// That is the whole reason the experiment can be run: the identical HLC code
// is executed under a skewed clock and an unskewed one, and the only thing
// that changed is the number that arrived at the port. A core that called
// time.Now() itself would have to be edited to be tested, and an experiment
// that requires editing the thing it measures is not an experiment.
//
// Roles:
//
//	a  appends a1..aN. From round 2 on it first READS b(i-1) and records it
//	   as the cause, so the causal chain runs in both directions.
//	b  appends b1..bN, each one READING a(i) first and recording it as the
//	   cause. This is the edge the demo is about: B's write is caused by A's,
//	   because B literally read A's write before making its own.
//
// --independent drops every read and every recorded cause: two writers that
// append on their own. It is the CS_BREAK=no-causal-edges control, and it
// exists because a causality checker over a log with no causal edges reports
// zero violations and looks exactly like a pass.
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"time"

	"github.com/mselser95/clock-skew-demo/internal/domain"
)

var (
	storeURL    = flag.String("store", "http://cs-store:7601", "store base URL")
	role        = flag.String("role", "a", "a|b")
	rounds      = flag.Int("rounds", 8, "events to write")
	offsetMS    = flag.Int64("offset-ms", 0, "INJECTED clock offset in milliseconds; this is the skew")
	variant     = flag.String("variant", "full", "full|no-counter -- which HLC implementation to run")
	independent = flag.Bool("independent", false, "write without reading the peer: no causal edges at all")
	pollMS      = flag.Int("poll-ms", 20, "poll interval while waiting for the peer's event")
)

// nowMS is the ONLY place in this program that reads a clock, and the offset
// is applied here. Everything downstream sees a plain int64.
func nowMS() int64 { return time.Now().UnixMilli() + *offsetMS }

func main() {
	flag.Parse()
	v := domain.Variant(*variant)
	if v != domain.VariantFull && v != domain.VariantNoCounter {
		fmt.Fprintf(os.Stderr, "unknown --variant %q\n", *variant)
		os.Exit(2)
	}

	waitForStore()

	var stamp domain.Stamp
	for i := 1; i <= *rounds; i++ {
		var (
			id     = fmt.Sprintf("%s%d", *role, i)
			causes string
		)

		switch {
		case *independent:
			// No read, no cause. Deliberately.
			stamp = domain.SendOrLocal(stamp, nowMS(), v)

		case *role == "b":
			// THE CAUSAL READ. B blocks until A's i-th event exists, reads
			// it, and only then writes. a(i) happens-before b(i) by
			// construction, not by inference.
			cause := waitFor(fmt.Sprintf("a%d", i))
			causes = cause.ID
			stamp = domain.Receive(stamp, cause.Stamp(), nowMS(), v)

		case i == 1:
			stamp = domain.SendOrLocal(stamp, nowMS(), v)

		default:
			cause := waitFor(fmt.Sprintf("b%d", i-1))
			causes = cause.ID
			stamp = domain.Receive(stamp, cause.Stamp(), nowMS(), v)
		}

		// The wall-clock timestamp written into the record is the SAME
		// skewed reading the HLC was advanced against. Using two different
		// readings would make the two orderings differ for a reason other
		// than the algorithm, and the contrast would be unearned.
		wall := nowMS()
		post(domain.Event{
			ID:     id,
			Writer: *role,
			Causes: causes,
			WallMS: wall,
			L:      stamp.L,
			C:      stamp.C,
		})
		log.Printf("wrote %s causes=%q wall=%d hlc=(%d,%d)", id, causes, wall, stamp.L, stamp.C)

		if *independent {
			time.Sleep(time.Duration(*pollMS*2) * time.Millisecond)
		}
	}
}

func waitForStore() {
	for i := 0; i < 300; i++ {
		resp, err := http.Get(*storeURL + "/health")
		if err == nil {
			_, _ = io.Copy(io.Discard, resp.Body)
			_ = resp.Body.Close()
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	log.Fatalf("store at %s never became ready", *storeURL)
}

func waitFor(id string) domain.Event {
	deadline := time.Now().Add(120 * time.Second)
	for time.Now().Before(deadline) {
		for _, e := range fetchLog() {
			if e.ID == id {
				return e
			}
		}
		time.Sleep(time.Duration(*pollMS) * time.Millisecond)
	}
	// A writer that gave up waiting would go on to write an event with no
	// cause, and the log would then look like a successful run with fewer
	// edges. Refuse instead: a partial causal chain is not a smaller
	// experiment, it is a different one.
	log.Fatalf("timed out waiting for peer event %s; the causal chain is incomplete and this run proves nothing", id)
	panic("unreachable")
}

func fetchLog() []domain.Event {
	resp, err := http.Get(*storeURL + "/log")
	if err != nil {
		return nil
	}
	defer func() { _ = resp.Body.Close() }()
	var out struct {
		Events []domain.Event `json:"events"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil
	}
	return out.Events
}

func post(e domain.Event) {
	body, err := json.Marshal(e)
	if err != nil {
		log.Fatal(err)
	}
	resp, err := http.Post(*storeURL+"/append", "application/json", bytes.NewReader(body))
	if err != nil {
		log.Fatalf("append %s: %v", e.ID, err)
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		log.Fatalf("append %s: status %d", e.ID, resp.StatusCode)
	}
	_, _ = io.Copy(io.Discard, resp.Body)
}
