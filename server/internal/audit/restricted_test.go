package audit

import (
	"context"
	"errors"
	"testing"
)

// While restricted the logger refuses every record but the sign-in ones, which
// it drops after logging them. It never reaches the transaction.
func TestRestrictedLogger(t *testing.T) {
	l := New(nil, nil)
	if l.Restricted() != "" {
		t.Fatal("a new logger is restricted")
	}
	l.Restrict(ReasonIdentityMissing)
	if l.Restricted() != ReasonIdentityMissing {
		t.Fatalf("reason %q", l.Restricted())
	}
	ev := func(action string) Event {
		return Event{Actor: SystemActor("test"), Action: action, Outcome: Success}
	}
	for _, a := range signInActions {
		if err := l.Write(context.Background(), nil, ev(a)); err != nil {
			t.Errorf("%s: %v", a, err)
		}
	}
	for _, a := range []string{"organization.create", "auth.mfa_enroll", "audit_forwarding.update"} {
		if err := l.Write(context.Background(), nil, ev(a)); !errors.Is(err, ErrRestricted) {
			t.Errorf("%s: %v", a, err)
		}
	}
	if err := l.Write(context.Background(), nil, Event{Action: "bad"}); errors.Is(err, ErrRestricted) {
		t.Error("an invalid event is reported as restricted")
	}
	l.Lift()
	if l.Restricted() != "" {
		t.Fatal("Lift left it restricted")
	}
}
