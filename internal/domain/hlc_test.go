package domain

import "testing"

// provenance: derived
// verifies: Kulkarni et al. (OPODIS 2014) Algorithm 1 -- a receive from a
// process whose physical clock is AHEAD pulls l forward past our own pt, so
// the stamp is not bounded by our clock.
func TestReceive_AdoptsAheadSenderPhysicalComponent(t *testing.T) {
	prev := Stamp{L: 1000, C: 0}
	msg := Stamp{L: 5000, C: 3}
	got := Receive(prev, msg, 1010, VariantFull)
	if got.L != 5000 {
		t.Fatalf("l = %d, want 5000 (adopted from the message)", got.L)
	}
	if got.C != 4 {
		t.Fatalf("c = %d, want 4 (message counter + 1)", got.C)
	}
}

// provenance: derived
// verifies: THE property this whole demo rests on. Under a receive from a
// process whose clock is ahead of ours -- i.e. our clock is BEHIND, which is
// the skew the demo injects -- the effect's stamp is still strictly after
// the cause's. The physical components are equal; the counter is doing all
// of the work.
func TestReceive_PreservesCausalityWhenReceiverClockIsBehind(t *testing.T) {
	cause := Stamp{L: 5000, C: 0}
	// Receiver's physical clock is 3 seconds behind the sender's.
	effect := Receive(Stamp{L: 1900, C: 7}, cause, 2000, VariantFull)

	if !cause.Before(effect) {
		t.Fatalf("cause %v is not before effect %v: causality inverted", cause, effect)
	}
	if effect.L != cause.L {
		t.Fatalf("l = %d, want %d -- this case is only interesting when the physical components TIE", effect.L, cause.L)
	}
}

// provenance: derived
// verifies: the no-counter variant loses the property, and loses it to a TIE
// rather than to an inversion. This is the shape that makes the incomplete
// implementation dangerous: a checker looking for reversed timestamps finds
// none.
func TestReceive_NoCounterVariantTiesWithItsCause(t *testing.T) {
	cause := Stamp{L: 5000, C: 0}
	effect := Receive(Stamp{L: 1900, C: 0}, cause, 2000, VariantNoCounter)

	if cause.Before(effect) {
		t.Fatalf("effect %v is strictly after cause %v; then this variant is not broken and the control proves nothing", effect, cause)
	}
	if effect != cause {
		t.Fatalf("effect %v != cause %v: expected an exact TIE, which is the failure mode being demonstrated", effect, cause)
	}
}

// provenance: derived
// verifies: successive local events at the same millisecond still advance,
// which is the counter's other job (Algorithm 1, the l == l' branch).
func TestSendOrLocal_AdvancesCounterWithinOneMillisecond(t *testing.T) {
	s := Stamp{}
	seen := map[Stamp]bool{}
	prev := Stamp{L: -1}
	for i := 0; i < 5; i++ {
		s = SendOrLocal(s, 4242, VariantFull)
		if seen[s] {
			t.Fatalf("stamp %v repeated at iteration %d", s, i)
		}
		if i > 0 && !prev.Before(s) {
			t.Fatalf("stamp %v is not after %v", s, prev)
		}
		seen[s] = true
		prev = s
	}
	if s.C != 4 {
		t.Fatalf("c = %d, want 4 after five events in one millisecond", s.C)
	}
}

// provenance: derived
// verifies: l never moves backwards even when the physical clock does.
// A clock that steps backwards (ntpd without -x, a VM resume) is the other
// half of clock skew, and the max is what absorbs it.
func TestSendOrLocal_NeverGoesBackwards(t *testing.T) {
	s := SendOrLocal(Stamp{}, 9000, VariantFull)
	back := SendOrLocal(s, 1000, VariantFull)
	if back.L != 9000 {
		t.Fatalf("l = %d after the clock stepped back to 1000; want 9000", back.L)
	}
	if !s.Before(back) {
		t.Fatalf("%v is not before %v", s, back)
	}
}

// provenance: candidate
// ttl: 2027-02-28
// verifies: the replay's causal-violation detector, over a hand-built log
// with a known inversion. Candidate rather than derived: the fixture's exact
// numbers are chosen here, not derived from a ratified property.
func TestFindCausalViolations_NamesTheInvertedEdge(t *testing.T) {
	events := []Event{
		{Seq: 0, ID: "a1", Writer: "a", WallMS: 5000, L: 5000, C: 0, RecvMS: 5000},
		{Seq: 1, ID: "b1", Writer: "b", Causes: "a1", WallMS: 2030, L: 5000, C: 1, RecvMS: 5030},
	}
	wall := FindCausalViolations(Sort(events, OrderWall), OrderWall)
	if len(wall) != 1 {
		t.Fatalf("wall ordering: %d violations, want 1", len(wall))
	}
	if wall[0].EffectID != "b1" || wall[0].CauseID != "a1" {
		t.Fatalf("violation names %s <- %s, want b1 <- a1", wall[0].EffectID, wall[0].CauseID)
	}
	if hlc := FindCausalViolations(Sort(events, OrderHLC), OrderHLC); len(hlc) != 0 {
		t.Fatalf("hlc ordering: %d violations, want 0", len(hlc))
	}
}

// provenance: derived
// verifies: zero causal edges is reported as zero, so the caller can refuse
// the run. A violation count of 0 over 0 edges is the vacuous pass this
// framework's own probe rules single out.
func TestCausalEdges_CountsNothingWhenNothingIsRelated(t *testing.T) {
	events := []Event{
		{ID: "a1", WallMS: 1}, {ID: "b1", WallMS: 2},
	}
	if got := CausalEdges(events); got != 0 {
		t.Fatalf("causal edges = %d, want 0", got)
	}
	if got := FindCausalViolations(Sort(events, OrderWall), OrderWall); len(got) != 0 {
		t.Fatalf("violations = %d over a log with no edges; the checker is inventing them", len(got))
	}
}

// provenance: derived
// verifies: duplicate ids are reported, because every ordering indexes events
// by id and a duplicate makes the index -- and therefore every verdict --
// arbitrary. Found in review of this repo, not from the brief.
func TestDuplicateIDs_ReportsEachRepeatedIDOnce(t *testing.T) {
	events := []Event{
		{ID: "a1"}, {ID: "b1", Causes: "a1"}, {ID: "a1"}, {ID: "c1"},
	}
	got := DuplicateIDs(events)
	if len(got) != 1 || got[0] != "a1" {
		t.Fatalf("DuplicateIDs = %v, want [a1]", got)
	}
	if clean := DuplicateIDs([]Event{{ID: "a1"}, {ID: "b1"}}); len(clean) != 0 {
		t.Fatalf("DuplicateIDs on a clean log = %v, want none; the guard would fire on every run", clean)
	}
}
