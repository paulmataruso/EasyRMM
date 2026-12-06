package jobs

import "testing"

// A keep or revert-now job of a device change is never held by a Hyper-V hold, whatever its body does.
func TestChangeControlIsNeverHeld(t *testing.T) {
	restarts := &spec{kind: KindSoftware}
	if !heldByHyperV(restarts) {
		t.Fatal("a software run is held")
	}
	restarts.changeControl = true
	if heldByHyperV(restarts) {
		t.Error("a change-control job must not be held")
	}
}
