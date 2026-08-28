// Package architecture holds this repo's FITNESS FUNCTIONS: architectural
// rules enforced mechanically (a static import/text scan) rather than by
// convention or code review.
//
// This package is a faithful reduction of prod-new's template
// (prod-new/template/internal/architecture/boundaries_test.go) to the one
// rule this demo is about: the core does not read the wall clock. It is here
// so the demo can cash a REAL gate -- verify-standard.sh's `fitness-functions`
// row locates this directory by name, runs it, and reads the wall-clock
// allowlist out of this file -- and so the demo can then break the rule on
// purpose and watch the gate go red.
//
// One addition to the template, and it is the kind of thing this framework
// keeps finding: assertTextBanned below COUNTS the files it scanned and fails
// when the count is zero. Without that, deleting internal/domain, or renaming
// it, turns this suite green -- a fitness function that scanned nothing
// reports the same PASS as one that scanned everything and found nothing.
package architecture

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// provenance: derived
// verifies: prod-implement zone discipline -- core: pure, no clock calls,
// they arrive as parameters. dimensions.md 27 names the enforcing fitness
// function as the thing that has to exist for the claim of injectability to
// mean anything.
var wallClockAllowlist = map[string]bool{}

// provenance: derived
// verifies: zone discipline -- the core must not read the wall clock, so
// that time is always injectable and the same code can be run under a
// skewed clock without being edited.
func TestCoreWallClock_TimeNowBannedExceptAllowlist(t *testing.T) {
	root := architectureRoot(t)
	assertTextBanned(t, root, "internal/domain", "time.Now", wallClockAllowlist,
		"calls time.Now directly; the core must not read the wall clock")
}

// mathRandAllowlist mirrors the wall-clock one: empty, because this module's
// core makes no random choices at all.
var mathRandAllowlist = map[string]bool{}

// provenance: derived
// verifies: zone discipline -- the core must not read ambient randomness.
// Carried because the framework's rule is one rule about three ports
// (clock, random, IDs) and demonstrating one while dropping the others
// would misquote it.
func TestCoreRandomness_MathRandBannedExceptAllowlist(t *testing.T) {
	root := architectureRoot(t)
	assertTextBanned(t, root, "internal/domain", `"math/rand"`, mathRandAllowlist,
		"imports math/rand directly; the core must not read ambient randomness")
}

// provenance: derived
// verifies: the core imports no clock at all. The text ban above catches
// time.Now; this catches the import, so a core that reached for time.Since,
// time.Tick or time.After is caught too. Those are wall-clock reads wearing
// a different name.
func TestCoreDomain_ImportsNoTimePackage(t *testing.T) {
	root := architectureRoot(t)
	assertTextBanned(t, root, "internal/domain", `"time"`, map[string]bool{},
		`imports the time package; every notion of now must arrive as a parameter`)
}

// assertTextBanned walks every non-test .go file under root/layer and fails
// if any (not on the allowlist) contains needle as a literal substring.
//
// The plain substring match is deliberate and matches the upstream template:
// it is simple, auditable, and catches the identifier in a comment too --
// an acceptable false positive to review, never a false negative to worry
// about.
func assertTextBanned(t *testing.T, root, layer, needle string, allowlist map[string]bool, why string) {
	t.Helper()
	directory := filepath.Join(root, layer)
	scanned := 0
	err := filepath.WalkDir(directory, func(path string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if entry.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		relPath, relErr := filepath.Rel(root, path)
		if relErr != nil {
			return relErr
		}
		if allowlist[filepath.ToSlash(relPath)] {
			return nil
		}
		contents, readErr := os.ReadFile(path)
		if readErr != nil {
			return readErr
		}
		scanned++
		if strings.Contains(string(contents), needle) {
			t.Errorf("%s %s", path, why)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("walk %s: %v", directory, err)
	}
	// Zero inputs and zero findings are different outcomes and must be
	// different verdicts.
	if scanned == 0 {
		t.Fatalf("scanned 0 non-test .go files under %s: this fitness function checked NOTHING, which is not the same as finding nothing", directory)
	}
}

func architectureRoot(t *testing.T) string {
	t.Helper()
	_, currentFile, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("cannot locate architecture test")
	}
	return filepath.Clean(filepath.Join(filepath.Dir(currentFile), "..", ".."))
}
