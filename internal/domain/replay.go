package domain

import "sort"

// Event is one record in the shared ordered store.
//
// Three different notions of "when" live side by side on purpose, because the
// whole demonstration is that they disagree:
//
//	WallMS  the writer's OWN clock reading, which is the skewed one
//	L, C    the writer's hybrid logical clock stamp at the same instant
//	RecvMS  the STORE's clock at arrival. The store is one process, so this
//	        is a single reference frame and the ground truth this demo
//	        measures against. It is never used to order anything below --
//	        a replay in production does not have it.
type Event struct {
	Seq    int    `json:"seq"`
	ID     string `json:"id"`
	Writer string `json:"writer"`
	Causes string `json:"causes"` // "" when this event has no recorded cause
	WallMS int64  `json:"wall_ms"`
	L      int64  `json:"l"`
	C      int64  `json:"c"`
	RecvMS int64  `json:"recv_ms"`
}

// Stamp returns the event's HLC stamp.
func (e Event) Stamp() Stamp { return Stamp{L: e.L, C: e.C} }

// Ordering names one way of sorting a replay.
type Ordering string

const (
	// OrderWall sorts by the writer's wall-clock timestamp. This is the
	// ordering that inverts.
	OrderWall Ordering = "wall"

	// OrderHLC sorts by (L, C), ties broken by wall clock.
	OrderHLC Ordering = "hlc"

	// OrderHLCNoCounter sorts by L alone, ties broken by wall clock. The
	// tiebreak is the point: an implementation that dropped the counter has
	// to break ties with SOMETHING, and the something it reaches for is the
	// physical clock it already has -- at which point it has silently
	// become the wall-clock ordering again for exactly the events that
	// matter.
	OrderHLCNoCounter Ordering = "hlc-no-counter"
)

// Sort returns a copy of events in the given ordering.
//
// Every ordering here is a TOTAL order computed from the event records alone,
// because that is what a replay has. None of them may consult RecvMS or Seq:
// those are the store's arrival order, which is the answer, not the input.
func Sort(events []Event, o Ordering) []Event {
	out := make([]Event, len(events))
	copy(out, events)
	sort.SliceStable(out, func(i, j int) bool {
		a, b := out[i], out[j]
		switch o {
		case OrderHLC:
			if a.L != b.L {
				return a.L < b.L
			}
			if a.C != b.C {
				return a.C < b.C
			}
			return tiebreak(a, b)
		case OrderHLCNoCounter:
			if a.L != b.L {
				return a.L < b.L
			}
			return tiebreak(a, b)
		default: // OrderWall
			return tiebreak(a, b)
		}
	})
	return out
}

// tiebreak is the wall clock, then the event id so the order is total and
// deterministic. The id tiebreak is NOT causal and is not meant to be: an id
// deciding the order is the same as nothing deciding it.
func tiebreak(a, b Event) bool {
	if a.WallMS != b.WallMS {
		return a.WallMS < b.WallMS
	}
	return a.ID < b.ID
}

// Violation is one causal edge that a replay got backwards: the effect was
// read before its cause.
type Violation struct {
	EffectID  string `json:"effect_id"`
	EffectPos int    `json:"effect_pos"`
	CauseID   string `json:"cause_id"`
	CausePos  int    `json:"cause_pos"`
	// The two timestamps that produced the inversion, in the units of the
	// ordering that produced it, so the report names the numbers and not
	// just the verdict.
	EffectStamp string `json:"effect_stamp"`
	CauseStamp  string `json:"cause_stamp"`
	// SkewMS is how far apart the two stamps are in the wrong direction.
	SkewMS int64 `json:"skew_ms"`
}

// CausalEdges counts the events that record a cause. It is exported because
// every caller must check it: a violation count of zero over ZERO edges is
// not a passing replay, it is a replay that examined nothing, and the two are
// indistinguishable from the verdict alone.
func CausalEdges(events []Event) int {
	n := 0
	for _, e := range events {
		if e.Causes != "" {
			n++
		}
	}
	return n
}

// MissingCauses returns the ids referenced as causes that are not present in
// the log at all. A dangling cause means the checker below would silently
// skip that edge, so it is an error, never a clean run.
func MissingCauses(events []Event) []string {
	index := make(map[string]bool, len(events))
	for _, e := range events {
		index[e.ID] = true
	}
	var missing []string
	for _, e := range events {
		if e.Causes != "" && !index[e.Causes] {
			missing = append(missing, e.Causes)
		}
	}
	return missing
}

// DuplicateIDs returns any event id appearing more than once. Every ordering
// below indexes events BY ID, so a duplicate makes the index ambiguous and the
// verdicts arbitrary -- silently, since the map simply keeps the last writer.
func DuplicateIDs(events []Event) []string {
	seen := make(map[string]int, len(events))
	for _, e := range events {
		seen[e.ID]++
	}
	var out []string
	for _, e := range events {
		if seen[e.ID] > 1 {
			out = append(out, e.ID)
			seen[e.ID] = 0 // report each id once
		}
	}
	return out
}

// FindCausalViolations walks an ORDERED replay and reports every edge whose
// effect appears at an earlier position than its cause.
//
// This is the happens-before relation of Lamport, "Time, Clocks, and the
// Ordering of Events in a Distributed System" (CACM 21(7), 1978), restricted
// to the edges this demo actually creates: a writer READS an event and then
// writes, so the read event happens-before the written one. Nothing here
// infers causality; it is recorded at write time by the writer that did the
// reading.
func FindCausalViolations(ordered []Event, o Ordering) []Violation {
	pos := make(map[string]int, len(ordered))
	for i, e := range ordered {
		pos[e.ID] = i
	}
	byID := make(map[string]Event, len(ordered))
	for _, e := range ordered {
		byID[e.ID] = e
	}
	var out []Violation
	for i, effect := range ordered {
		if effect.Causes == "" {
			continue
		}
		causePos, ok := pos[effect.Causes]
		if !ok {
			continue // MissingCauses is the guard for this; not silently ok
		}
		if causePos < i {
			continue
		}
		cause := byID[effect.Causes]
		out = append(out, Violation{
			EffectID:    effect.ID,
			EffectPos:   i,
			CauseID:     cause.ID,
			CausePos:    causePos,
			EffectStamp: stampFor(effect, o),
			CauseStamp:  stampFor(cause, o),
			SkewMS:      cause.WallMS - effect.WallMS,
		})
	}
	return out
}

// StrictlyAfterCause reports, for each causal edge, whether the effect's HLC
// stamp is STRICTLY greater than its cause's. This is the property the
// counter exists to provide and the exact property the no-counter variant
// loses -- it loses it to a TIE, not to an inversion, which is why a checker
// that only looks for inversions calls the broken implementation correct.
type EdgeCheck struct {
	EffectID      string `json:"effect_id"`
	CauseID       string `json:"cause_id"`
	StrictlyAfter bool   `json:"strictly_after"`
	// SamePhysical is true when effect and cause share L, i.e. the ordering
	// between them is decided by the logical counter ALONE.
	SamePhysical bool `json:"same_physical"`
}

// CheckEdges evaluates every causal edge under HLC order.
func CheckEdges(events []Event) []EdgeCheck {
	byID := make(map[string]Event, len(events))
	for _, e := range events {
		byID[e.ID] = e
	}
	var out []EdgeCheck
	for _, effect := range events {
		if effect.Causes == "" {
			continue
		}
		cause, ok := byID[effect.Causes]
		if !ok {
			continue
		}
		out = append(out, EdgeCheck{
			EffectID:      effect.ID,
			CauseID:       cause.ID,
			StrictlyAfter: cause.Stamp().Before(effect.Stamp()),
			SamePhysical:  cause.L == effect.L,
		})
	}
	return out
}

func stampFor(e Event, o Ordering) string {
	switch o {
	case OrderHLC:
		return "hlc(" + itoa(e.L) + "," + itoa(e.C) + ")"
	case OrderHLCNoCounter:
		return "l=" + itoa(e.L) + " wall=" + itoa(e.WallMS)
	default:
		return "wall=" + itoa(e.WallMS)
	}
}

func itoa(v int64) string {
	if v == 0 {
		return "0"
	}
	neg := v < 0
	if neg {
		v = -v
	}
	var buf [24]byte
	i := len(buf)
	for v > 0 {
		i--
		buf[i] = byte('0' + v%10)
		v /= 10
	}
	if neg {
		i--
		buf[i] = '-'
	}
	return string(buf[i:])
}
