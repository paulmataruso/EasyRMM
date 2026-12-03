package tlscert

import "testing"

// A retired name is still held, so a browser that comes to it gets an answer,
// but its certificate is not renewed (ADR-0061, step 5).
func TestSetRetiredKeepsTheNameHeld(t *testing.T) {
	s := New(Deps{}, Settings{Names: []string{"rmm.test"}})
	s.SetRetired([]string{"RMM.test.", " ", "rmm.test"})
	if !s.Managed("rmm.test") {
		t.Error("a retired name is no longer held")
	}
	if !s.isRetired("rmm.test") || s.isRetired("other.test") {
		t.Errorf("retired: %v", s.retired)
	}
	if len(s.retired) != 1 {
		t.Errorf("duplicates and blanks are kept: %v", s.retired)
	}
	s.SetRetired(nil)
	if s.isRetired("rmm.test") {
		t.Error("the name is still retired after the list was emptied")
	}
}
