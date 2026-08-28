// cs-replay reads the shared store's log and replays it three ways, then
// reports what each ordering did to causality.
//
// It emits JSON on stdout so the shell driving it asserts on numbers instead
// of on prose. It exits 0 whatever it finds: the VERDICT belongs to
// run-demo.sh, and a replay tool that decided for itself whether the run was
// good could not be used to demonstrate a failure.
//
// The one thing it refuses is an empty question. Zero causal edges is not a
// clean replay -- it is a replay that examined nothing -- and it exits 3.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"os"
	"sort"

	"github.com/mselser95/clock-skew-demo/internal/domain"
)

type orderingReport struct {
	Ordering   string             `json:"ordering"`
	Order      []string           `json:"order"`
	Violations []domain.Violation `json:"violations"`
	Count      int                `json:"violation_count"`
}

type report struct {
	Events        int                `json:"events"`
	CausalEdges   int                `json:"causal_edges"`
	Writers       map[string]int     `json:"writers"`
	ArrivalOrder  []string           `json:"arrival_order"`
	MedianGapMS   int64              `json:"median_inter_event_gap_ms"`
	MaxWallSkewMS int64              `json:"observed_wall_skew_ms"`
	Orderings     []orderingReport   `json:"orderings"`
	EdgeChecks    []domain.EdgeCheck `json:"edge_checks"`
	StrictEdges   int                `json:"edges_strictly_after_cause"`
	CounterOnly   int                `json:"edges_ordered_by_counter_alone"`
}

func main() {
	storeURL := flag.String("store", "http://localhost:7601", "store base URL")
	flag.Parse()

	events := fetchLog(*storeURL)
	if len(events) == 0 {
		fmt.Fprintln(os.Stderr, "the log is EMPTY: nothing was replayed, and an empty replay satisfies every causality check there is")
		os.Exit(3)
	}
	if missing := domain.MissingCauses(events); len(missing) > 0 {
		fmt.Fprintf(os.Stderr, "dangling causes %v: the checker would skip those edges silently\n", missing)
		os.Exit(4)
	}
	// Duplicate ids would make the position index below point at ONE of the
	// two, so an edge whose cause resolved to the wrong copy could be reported
	// as ordered when it is not. The checker would be reading a log it cannot
	// index, and would say nothing about it.
	if dupes := domain.DuplicateIDs(events); len(dupes) > 0 {
		fmt.Fprintf(os.Stderr, "duplicate event ids %v: the position index is ambiguous and every verdict below would be arbitrary\n", dupes)
		os.Exit(5)
	}

	sortBySeq(events)

	rep := report{
		Events:      len(events),
		CausalEdges: domain.CausalEdges(events),
		Writers:     map[string]int{},
	}
	for _, e := range events {
		rep.Writers[e.Writer]++
		rep.ArrivalOrder = append(rep.ArrivalOrder, e.ID)
	}
	rep.MedianGapMS = medianGap(events)
	rep.MaxWallSkewMS = observedSkew(events)

	for _, o := range []domain.Ordering{domain.OrderWall, domain.OrderHLC, domain.OrderHLCNoCounter} {
		ordered := domain.Sort(events, o)
		or := orderingReport{Ordering: string(o)}
		for _, e := range ordered {
			or.Order = append(or.Order, e.ID)
		}
		or.Violations = domain.FindCausalViolations(ordered, o)
		or.Count = len(or.Violations)
		rep.Orderings = append(rep.Orderings, or)
	}

	rep.EdgeChecks = domain.CheckEdges(events)
	for _, c := range rep.EdgeChecks {
		if c.StrictlyAfter {
			rep.StrictEdges++
		}
		if c.SamePhysical {
			rep.CounterOnly++
		}
	}

	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	if err := enc.Encode(rep); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}

	// Exit 3 is reserved for "this replay examined nothing". It is not a
	// verdict on the property; it is a refusal to render one.
	if rep.CausalEdges == 0 {
		fmt.Fprintln(os.Stderr, "ZERO causal edges: every ordering above reports 0 violations because there was nothing to violate")
		os.Exit(3)
	}
}

func fetchLog(base string) []domain.Event {
	resp, err := http.Get(base + "/log")
	if err != nil {
		fmt.Fprintln(os.Stderr, "fetch log:", err)
		os.Exit(1)
	}
	defer func() { _ = resp.Body.Close() }()
	var out struct {
		Events []domain.Event `json:"events"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		fmt.Fprintln(os.Stderr, "decode log:", err)
		os.Exit(1)
	}
	return out.Events
}

func sortBySeq(e []domain.Event) {
	sort.Slice(e, func(i, j int) bool { return e[i].Seq < e[j].Seq })
}

// medianGap is the median real-time distance between consecutive arrivals,
// measured by the STORE's single clock. It is the number a skew has to beat
// for an inversion to be possible at all, which is why the too-small-skew
// control prints it.
func medianGap(events []domain.Event) int64 {
	if len(events) < 2 {
		return 0
	}
	var gaps []int64
	for i := 1; i < len(events); i++ {
		gaps = append(gaps, events[i].RecvMS-events[i-1].RecvMS)
	}
	sort.Slice(gaps, func(i, j int) bool { return gaps[i] < gaps[j] })
	return gaps[len(gaps)/2]
}

// observedSkew is the largest disagreement between a writer's own timestamp
// and the store's arrival timestamp for the same event, minus the smallest.
// It is the skew as MEASURED from the records, not as configured -- so the
// number the demo prints is one it observed.
func observedSkew(events []domain.Event) int64 {
	var lo, hi int64
	first := true
	for _, e := range events {
		d := e.WallMS - e.RecvMS
		if first {
			lo, hi, first = d, d, false
			continue
		}
		if d < lo {
			lo = d
		}
		if d > hi {
			hi = d
		}
	}
	return hi - lo
}
