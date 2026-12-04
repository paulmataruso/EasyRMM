package runner

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/state"
)

// A machine enrolled again while this process ran: the state folder names
// another device, and the process must restart instead of checking in as the
// old one.
func TestBeatRestartsWhenTheMachineWasEnrolledAgain(t *testing.T) {
	s := &server{}
	r := newRunner(t, s, nil)
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	save := func(id string) {
		t.Helper()
		cfg := &state.Config{Server: "https://rmm.example.com", DeviceID: id, EnrolledAt: time.Now()}
		if err := r.Store.Save(cfg, key); err != nil {
			t.Fatal(err)
		}
	}
	save("dev-1")
	if r.reenrolled() {
		t.Fatal("the same device was taken for another")
	}
	save("dev-2")
	if _, err := r.beat(context.Background()); !errors.Is(err, ErrReenrolled) {
		t.Fatalf("beat = %v, want ErrReenrolled", err)
	}
}
