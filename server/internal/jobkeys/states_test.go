package jobkeys

import (
	"crypto/ed25519"
	"crypto/rand"
	"slices"
	"testing"
)

func testKey(gen int64, held bool) Key {
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	k := Key{Generation: gen, Public: pub}
	if held {
		k.Private = priv
	}
	return k
}

func rep(keys ...Key) []reported {
	var out []reported
	for _, k := range keys {
		out = append(out, reported{Key: k.Public, Generation: k.Generation})
	}
	return out
}

func TestClassifyPlacesEveryDeviceInOneState(t *testing.T) {
	old, mid, newest := testKey(1, true), testKey(2, true), testKey(3, true)
	lost := testKey(4, false)
	stranger := testKey(9, true) // not in the ring
	ring := []Key{old, mid, newest}
	for _, tc := range []struct {
		name string
		ring []Key
		tgt  Key
		rep  []reported
		want DeviceState
	}{
		{"no report", ring, newest, nil, StateNotReporting},
		{"on the target alone", ring, newest, rep(newest), StateCurrent},
		{"target and an older key", ring, newest, rep(mid, newest), StateMoving},
		{"older than the target", ring, newest, rep(old), StateOlder},
		{"only a key the server cannot sign with", append(slices.Clone(ring), lost), newest, rep(lost), StateNeedsRepin},
		{"only an unknown key", ring, newest, rep(stranger), StateNeedsRepin},
		{"an unknown key beside a held one", ring, newest, rep(newest, stranger), StateUnknown},
		{"an unknown key beside an older one", ring, newest, rep(old, stranger), StateUnknown},
		{"during a rotation the floor alone is behind", ring, newest, rep(mid), StateOlder},
		{"when not rotating the floor is the target", ring, mid, rep(mid), StateCurrent},
	} {
		if got := classify(tc.ring, tc.tgt, tc.rep); got != tc.want {
			t.Errorf("%s: %s, want %s", tc.name, got, tc.want)
		}
	}
}

func TestCannotFollowOnlyReplacesWhatAnUpdateWouldHaveMoved(t *testing.T) {
	for s, want := range map[DeviceState]DeviceState{
		StateOlder: StateCannotFollow, StateNotReporting: StateCannotFollow,
		StateCurrent: StateCurrent, StateMoving: StateMoving, StateNeedsRepin: StateNeedsRepin, StateUnknown: StateUnknown,
	} {
		if got := cannotFollow(s, true); got != want {
			t.Errorf("%s with a failed update: %s, want %s", s, got, want)
		}
		if got := cannotFollow(s, false); got != s {
			t.Errorf("%s without one: %s", s, got)
		}
	}
}

func TestTargetIsTheNewestOnlyWhileRotating(t *testing.T) {
	a, b := testKey(1, true), testKey(2, true)
	if got := target([]Key{a, b}, a, true); got.Generation != 2 {
		t.Errorf("rotating: %d", got.Generation)
	}
	if got := target([]Key{a, b}, a, false); got.Generation != 1 {
		t.Errorf("not rotating: %d", got.Generation)
	}
}
