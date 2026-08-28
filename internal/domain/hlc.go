// Package domain is the PURE DECISION CORE of this demo.
//
// It is pure in the framework's specific sense (prod-implement's zone
// discipline, "core: pure -- no I/O, no clock/random/ID calls, they arrive as
// parameters"): every function here that needs to know what time it is takes
// the physical clock reading as an int64 PARAMETER named pt. Nothing in this
// package imports the standard library's clock or calls it, and
// internal/architecture/boundaries_test.go is the fitness function that keeps
// it that way -- deliberately by a TEXT scan, which is why this comment is
// careful not to spell the banned identifiers out. A fitness function that
// cannot be tripped by its own documentation is one that is not reading the
// file.
//
// That rule is what makes this demo possible at all. The whole demonstration
// is "run the identical code under an injected clock skew"; a core that
// reached for the wall clock itself could not be handed a skewed one, so the
// experiment would have no place to inject and the property would be
// untestable rather than false. This package is the argument for the rule.
package domain

// Stamp is a hybrid logical clock timestamp.
//
// L is the physical component in milliseconds since the Unix epoch -- it
// tracks the process's physical clock but is never allowed to go backwards
// and may run AHEAD of it after a receive. C is the logical counter that
// disambiguates events sharing an L.
//
// Kulkarni, Demirbas, Madappa, Avva & Leone, "Logical Physical Clocks and
// Consistent Snapshots in Globally Distributed Databases", OPODIS 2014,
// Algorithm 1 (l.j / c.j in the paper's notation).
type Stamp struct {
	L int64 `json:"l"`
	C int64 `json:"c"`
}

// Variant selects which HLC implementation the writers run.
type Variant string

const (
	// VariantFull is Algorithm 1 of Kulkarni et al. (2014), counter included.
	VariantFull Variant = "full"

	// VariantNoCounter is the same algorithm with the logical counter
	// dropped: L is still max'd forward, but C is pinned to zero. This is
	// not a strawman -- it is what "we use a hybrid clock" degrades to when
	// somebody implements the physical half because that is the half that
	// looks like a timestamp. It is a control, and CS_BREAK=hlc-no-counter
	// runs it and requires it to FAIL.
	VariantNoCounter Variant = "no-counter"
)

// SendOrLocal advances the clock for a local event or a send.
//
// pt is this process's physical clock reading in milliseconds. It ARRIVES AS
// A PARAMETER; this package does not know how to read a clock.
func SendOrLocal(prev Stamp, pt int64, v Variant) Stamp {
	l := maxInt64(prev.L, pt)
	if v == VariantNoCounter {
		// The counter is dropped. Note what survives: L is still monotonic
		// and still max'd against the previous stamp, so this variant passes
		// every "timestamps never go backwards" check somebody might write.
		// What it loses is STRICTNESS -- two causally related events can now
		// carry the identical stamp, and a total order then has to break the
		// tie with something that is not causality.
		return Stamp{L: l, C: 0}
	}
	if l == prev.L {
		return Stamp{L: l, C: prev.C + 1}
	}
	return Stamp{L: l, C: 0}
}

// Receive advances the clock on receipt of a message carrying stamp m --
// which, in this demo, is what a writer does when it READS the event it is
// about to be caused by. pt is this process's physical clock reading in
// milliseconds, again as a parameter.
func Receive(prev, m Stamp, pt int64, v Variant) Stamp {
	l := maxInt64(maxInt64(prev.L, m.L), pt)
	if v == VariantNoCounter {
		return Stamp{L: l, C: 0}
	}
	switch {
	case l == prev.L && l == m.L:
		return Stamp{L: l, C: maxInt64(prev.C, m.C) + 1}
	case l == prev.L:
		return Stamp{L: l, C: prev.C + 1}
	case l == m.L:
		return Stamp{L: l, C: m.C + 1}
	default:
		return Stamp{L: l, C: 0}
	}
}

// Before reports whether a strictly precedes b in HLC order.
func (a Stamp) Before(b Stamp) bool {
	if a.L != b.L {
		return a.L < b.L
	}
	return a.C < b.C
}

func maxInt64(a, b int64) int64 {
	if a > b {
		return a
	}
	return b
}
