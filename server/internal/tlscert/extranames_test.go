package tlscert

import (
	"context"
	"slices"
	"testing"
)

// Names added while the server runs are managed like the environment's,
// before the service has started too (it creates their rows at Start).
func TestSetExtraNames(t *testing.T) {
	s := New(Deps{}, Settings{Names: []string{"Rmm.test"}})
	if err := s.SetExtraNames(context.Background(), []string{"New.Test.", "rmm.test", "new.test", " "}); err != nil {
		t.Fatal(err)
	}
	if got := s.names(); !slices.Equal(got, []string{"rmm.test", "new.test"}) {
		t.Fatalf("names: %v", got)
	}
	if !s.Managed("NEW.test") || s.Managed("other.test") {
		t.Error("Managed follows the added names")
	}
	if err := s.SetExtraNames(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	if s.Managed("new.test") {
		t.Error("a removed name is still managed")
	}
}
