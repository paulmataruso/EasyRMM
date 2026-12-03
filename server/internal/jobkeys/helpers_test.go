package jobkeys

import (
	"testing"
	"time"

	"github.com/google/uuid"
)

func TestFloorIsTheNewestKeyCutOverToOrTheOldest(t *testing.T) {
	at := time.Now()
	for _, tc := range []struct {
		name string
		keys []Key
		want int64
	}{
		{"one key, not cut over to", []Key{{Generation: 1}}, 1},
		{"none cut over to: the oldest", []Key{{Generation: 4}, {Generation: 5}}, 4},
		{"the newest that was", []Key{{Generation: 1, CutOverAt: &at}, {Generation: 2, CutOverAt: &at}, {Generation: 3}}, 2},
		{"an older one when the newer was not", []Key{{Generation: 1, CutOverAt: &at}, {Generation: 2}, {Generation: 3}}, 1},
	} {
		if got := floorOf(tc.keys); got.Generation != tc.want {
			t.Errorf("%s: floor %d, want %d", tc.name, got.Generation, tc.want)
		}
	}
}

func TestARotationIsOpenOnlyForTheNewestKeyThatWasMadeForOne(t *testing.T) {
	at := time.Now()
	k := func(mut func(*row)) []row {
		r := row{Key: Key{Generation: 2, Reason: ReasonPlanned}}
		mut(&r)
		return []row{{Key: Key{Generation: 1, Reason: ReasonInitial, CutOverAt: &at}}, r}
	}
	for _, tc := range []struct {
		name string
		rows []row
		open bool
	}{
		{"no keys", nil, false},
		{"a planned key", k(func(*row) {}), true},
		{"one for a move", k(func(r *row) { r.Reason = ReasonMoving }), true},
		{"cut over to", k(func(r *row) { r.CutOverAt = &at }), false},
		{"compromised", k(func(r *row) { r.CompromisedAt = &at }), false},
		{"lost", k(func(r *row) { r.LostAt = &at }), false},
		{"made for a compromise", k(func(r *row) { r.Reason = ReasonCompromised }), false},
		{"only the initial key", []row{{Key: Key{Generation: 1, Reason: ReasonInitial}}}, false},
	} {
		if _, open := inProgress(tc.rows); open != tc.open {
			t.Errorf("%s: open = %v, want %v", tc.name, open, tc.open)
		}
	}
}

func TestWhoMadeAKeyIsOnlyKnownForAPerson(t *testing.T) {
	r := &Ring{}
	if got := r.createdBy(HostBy()); got != nil {
		t.Errorf("the host command is no person: %v", got)
	}
	id := uuid.New()
	if got := r.createdBy(By{User: id, Via: ViaConsole}); got == nil || *got != id {
		t.Errorf("a person: %v", got)
	}
	if !r.Logs() {
		t.Error("the ring keeps the instruction log")
	}
}
