//go:build integration

package logstore_test

import (
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func next(t *testing.T, s *logstore.Sub) []logstore.FleetEvent {
	t.Helper()
	select {
	case b := <-s.C:
		return b
	case <-time.After(3 * time.Second):
		t.Fatal("no events arrived")
		return nil
	}
}

func quiet1(t *testing.T, s *logstore.Sub) {
	t.Helper()
	select {
	case b := <-s.C:
		t.Fatalf("unexpected events: %+v", b)
	case <-time.After(150 * time.Millisecond):
	}
}

func TestTailShowsStoredEventsToWhoMaySeeThem(t *testing.T) {
	f := newFleetFx(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	acme := f.user("acme@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	live := func(msg, secret string) logblock.Event {
		e := logblock.Event{Time: time.Now().UTC(), Level: "warn", ID: "e1", Message: msg}
		if secret != "" {
			e.Sensitive = map[string]string{"cmdline": secret}
		}
		return e
	}
	seq := int64(100)
	ingest := func(d logstore.Device, source string, evs ...logblock.Event) {
		seq++
		f.ingest(d, batch(seq, sealed(t, source, evs...)))
	}

	all, _, err := f.svc.Tail(f.ctx, super, logstore.FleetQuery{})
	if err != nil {
		t.Fatal(err)
	}
	defer all.Close()
	mine, _, err := f.svc.Tail(f.ctx, acme, logstore.FleetQuery{})
	if err != nil {
		t.Fatal(err)
	}
	defer mine.Close()
	nginx, _, err := f.svc.Tail(f.ctx, super, logstore.FleetQuery{Apps: []string{"nginx"}, Text: "upstream"})
	if err != nil {
		t.Fatal(err)
	}
	defer nginx.Close()

	ingest(f.device1(), "linux.nginx", live("upstream timed out", "curl secret"))
	for name, s := range map[string]*logstore.Sub{"all": all, "acme": mine, "nginx": nginx} {
		got := next(t, s)
		if len(got) != 1 || got[0].Message != "upstream timed out" || got[0].Device != f.dev {
			t.Fatalf("%s: %+v", name, got)
		}
	}
	// A filter that does not match gets nothing.
	ingest(f.device1(), "linux.nginx", live("worker started", ""))
	if got := next(t, all); got[0].Message != "worker started" {
		t.Fatal("all missed an event")
	}
	next(t, mine)
	quiet1(t, nginx)

	// Another organization's events never reach an administrator of this one.
	ingest(f.other, "windows.iis", live("site stopped", ""))
	if got := next(t, all); got[0].Org != f.glob {
		t.Fatalf("super: %+v", got)
	}
	quiet1(t, mine)
	ingest(f.other, "linux.nginx", live("upstream elsewhere", ""))
	next(t, all)
	if got := next(t, nginx); got[0].Org != f.glob {
		t.Fatalf("filtered view: %+v", got)
	}
	quiet1(t, mine)
}

func TestTailRefusesTheUnauthorisedAndTooMany(t *testing.T) {
	f := newFx(t)
	nobody := f.user("nobody@example.com")
	if _, _, err := f.svc.Tail(f.ctx, nobody, logstore.FleetQuery{}); err == nil {
		t.Fatal("a person who may read no logs was given a live view")
	}
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	var subs []*logstore.Sub
	for range logstore.MaxTailsPerPerson {
		s, _, err := f.svc.Tail(f.ctx, super, logstore.FleetQuery{})
		if err != nil {
			t.Fatal(err)
		}
		subs = append(subs, s)
	}
	if _, _, err := f.svc.Tail(f.ctx, super, logstore.FleetQuery{}); err == nil {
		t.Fatal("one person opened more live views than allowed")
	}
	subs[0].Close()
	s, _, err := f.svc.Tail(f.ctx, super, logstore.FleetQuery{})
	if err != nil {
		t.Fatalf("a closed view did not free its place: %v", err)
	}
	s.Close()
	for _, s := range subs[1:] {
		s.Close()
	}
}

func TestTailAsksTheNamedDevicesToBeFollowed(t *testing.T) {
	f := newFx(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	var told []uuid.UUID
	f.store.OnFollow(func(id uuid.UUID) { told = append(told, id) })

	s, follow, err := f.svc.Tail(f.ctx, super, logstore.FleetQuery{Devices: []uuid.UUID{f.dev}})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if len(follow) != 1 || follow[0] != f.dev {
		t.Fatalf("follow targets: %v", follow)
	}
	if !f.store.FollowUntil(f.dev).IsZero() {
		t.Fatal("a lease before the view renewed it")
	}
	f.svc.Renew(follow)
	if until := f.store.FollowUntil(f.dev); time.Until(until) < logstore.FollowLease-5*time.Second {
		t.Fatalf("lease ends %v", until)
	}
	f.svc.Renew(follow) // renewing a fresh lease tells nobody again
	if len(told) != 1 || told[0] != f.dev {
		t.Fatalf("the agent was told %v", told)
	}
	// A view of everything follows nobody: the agents' ten seconds will do.
	_, wide, err := f.svc.Tail(f.ctx, super, logstore.FleetQuery{})
	if err != nil || len(wide) != 0 {
		t.Fatalf("a view of all devices followed %v (%v)", wide, err)
	}
}
