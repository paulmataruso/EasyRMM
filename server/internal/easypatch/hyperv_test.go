package easypatch

import (
	"context"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

type holdStub struct {
	held map[uuid.UUID]bool
	err  error
}

func (h holdStub) HeldDevices(_ context.Context, ids []uuid.UUID) (map[uuid.UUID]bool, error) {
	out := map[uuid.UUID]bool{}
	for _, id := range ids {
		if h.held[id] {
			out[id] = true
		}
	}
	return out, h.err
}

// A computer a Hyper-V operation holds is refused a console restart with 409 hyperv_hold, and one that is not held is not.
// A hold that cannot be read is an error, never "not held".
func TestRefuseHeldRestart(t *testing.T) {
	a, b := deviceRow{id: uuid.New(), name: "HV-1"}, deviceRow{id: uuid.New(), name: "PC-2"}
	ctx := context.Background()
	if err := (&Service{}).refuseHeld(ctx, []deviceRow{a, b}); err != nil {
		t.Errorf("no hold checker: %v", err)
	}
	s := &Service{holds: holdStub{held: map[uuid.UUID]bool{a.id: true}}}
	err := s.refuseHeld(ctx, []deviceRow{a, b})
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindConflict || e.Code != "hyperv_hold" {
		t.Fatalf("a held computer: %v", err)
	}
	if err := s.refuseHeld(ctx, []deviceRow{b}); err != nil {
		t.Errorf("a computer that is not held: %v", err)
	}
	broken := &Service{holds: holdStub{err: errors.New("db down")}}
	if err := broken.refuseHeld(ctx, []deviceRow{a}); err == nil {
		t.Error("a hold that cannot be read let a restart through")
	}
	if held, err := s.heldDevices(ctx, a.id); err != nil || !held[a.id] {
		t.Errorf("heldDevices: %v, %v", held, err)
	}
}
