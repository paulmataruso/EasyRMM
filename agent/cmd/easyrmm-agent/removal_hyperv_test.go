package main

import (
	"errors"
	"testing"
)

type fakeHyperV struct {
	open      int
	err       error
	removed   int
	removeErr error
}

func (f *fakeHyperV) OpenOperations() (int, error) { return f.open, f.err }
func (f *fakeHyperV) Remove() error {
	f.removed++
	return f.removeErr
}

// The uninstall rule (ADR-0099 section 1b.8): while any journal entry is open, the runner, its task, the journal and the holds are
// kept; with none open they are removed; a journal that cannot be read is kept.
func TestRemoveHyperVKeepsWhatAnOpenOperationNeeds(t *testing.T) {
	for _, c := range []struct {
		name     string
		h        *fakeHyperV
		kept     bool
		wantGone int
	}{
		{"an operation is open", &fakeHyperV{open: 1}, true, 0},
		{"several are open", &fakeHyperV{open: 3}, true, 0},
		{"none is open", &fakeHyperV{}, false, 1},
		{"the journal cannot be read", &fakeHyperV{err: errors.New("denied")}, true, 0},
		{"the removal failed", &fakeHyperV{removeErr: errors.New("busy")}, true, 1},
	} {
		if got := removeHyperV(c.h); got != c.kept || c.h.removed != c.wantGone {
			t.Errorf("%s: kept=%v removed=%d, want kept=%v removed=%d", c.name, got, c.h.removed, c.kept, c.wantGone)
		}
	}
	if removeHyperV(nil) {
		t.Error("a computer without the module has nothing to keep")
	}
}

// removeLeftovers asks the computer's own host, and removes nothing while an operation is open.
func TestRemoveLeftoversAppliesTheHyperVRule(t *testing.T) {
	old := newHyperVHost
	defer func() { newHyperVHost = old }()
	open, idle := &fakeHyperV{open: 2}, &fakeHyperV{}
	newHyperVHost = func() hyperVHost { return open }
	removeLeftovers("")
	newHyperVHost = func() hyperVHost { return idle }
	removeLeftovers("")
	if open.removed != 0 || idle.removed != 1 {
		t.Errorf("open host removed %d times, idle host %d", open.removed, idle.removed)
	}
}
