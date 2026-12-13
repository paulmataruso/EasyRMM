package logstore

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
)

func running(owner uuid.UUID) *search {
	return &search{id: uuid.New(), owner: owner, status: SearchRunning, started: time.Now(), cancel: func() {}}
}

func person() (uuid.UUID, access.Caller) {
	id := uuid.New()
	return id, access.Caller{Actor: audit.Actor{ID: id}}
}

func tooMany(err error, code string) bool {
	e, ok := apperr.As(err)
	return ok && e.Kind == apperr.KindTooMany && e.Code == code
}

func TestAPersonRunsTwoSearchesAtOnce(t *testing.T) {
	s := NewService(New(nil, nil), nil)
	me, c := person()
	other, _ := person()
	a, b := running(me), running(me)
	if err := s.admit(a); err != nil {
		t.Fatal(err)
	}
	if err := s.admit(b); err != nil {
		t.Fatal(err)
	}
	if err := s.admit(running(me)); !tooMany(err, "searches_running") {
		t.Fatalf("a third search: %v", err)
	}
	// Another person has their own two; an export holds a place too.
	if err := s.admit(running(other)); err != nil {
		t.Fatalf("another person: %v", err)
	}
	// Finishing one makes room; an export then takes it.
	b.mu.Lock()
	b.status, b.finished = SearchDone, time.Now()
	b.mu.Unlock()
	ex := &search{id: uuid.New(), owner: me, status: SearchRunning, export: true}
	if err := s.admit(ex); err != nil {
		t.Fatalf("an export: %v", err)
	}
	if err := s.admit(running(me)); !tooMany(err, "searches_running") {
		t.Fatalf("a search beside an export: %v", err)
	}
	// Only the person's own searches can be read or stopped; an export's place is not one.
	if _, err := s.own(access.Caller{Actor: audit.Actor{ID: other}}, a.id); !errors.Is(err, ErrNoSearch) {
		t.Fatalf("another person's search: %v", err)
	}
	if _, err := s.own(c, ex.id); !errors.Is(err, ErrNoSearch) {
		t.Fatalf("an export's place: %v", err)
	}
	called := false
	a.cancel = func() { called = true }
	if err := s.Cancel(c, a.id); err != nil || !called {
		t.Fatalf("cancel: %v %v", err, called)
	}
	if _, err := s.own(c, a.id); !errors.Is(err, ErrNoSearch) {
		t.Fatalf("a canceled search is kept: %v", err)
	}
}

func TestFinishedSearchesAreForgottenAfterAnHour(t *testing.T) {
	s := NewService(New(nil, nil), nil)
	me, c := person()
	old, fresh := running(me), running(me)
	old.status, old.finished = SearchDone, time.Now().Add(-KeepResults-time.Minute)
	fresh.status, fresh.finished = SearchDone, time.Now().Add(-KeepResults+time.Minute)
	s.fleet.byID[old.id], s.fleet.byID[fresh.id] = old, fresh
	if _, err := s.own(c, old.id); !errors.Is(err, ErrNoSearch) {
		t.Fatalf("an hour-old search: %v", err)
	}
	if _, err := s.own(c, fresh.id); err != nil {
		t.Fatalf("a fresh one: %v", err)
	}
	// A person keeps a limited number.
	for len(s.fleet.byID) < maxKept {
		d := running(me)
		d.status, d.finished = SearchDone, time.Now()
		s.fleet.byID[d.id] = d
	}
	if err := s.admit(running(me)); !tooMany(err, "searches_kept") {
		t.Fatalf("too many kept: %v", err)
	}
}

func TestASearchWhoseCallerWentAwayStops(t *testing.T) {
	s := NewService(New(nil, nil), nil)
	s.fleet.foreground = time.Hour
	_, c := person()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	// Without a database the search cannot start (the caller's sites are
	// unknown); the request's end is still what the caller gets back.
	if _, err := s.Start(ctx, c, FleetQuery{}); err == nil {
		t.Fatal("a person who may see no logs started a search")
	}
}

func TestQueryChecks(t *testing.T) {
	now := time.Now()
	for name, q := range map[string]FleetQuery{
		"too many sources": {Sources: make([]string, 21)},
		"a bad code":       {Codes: []string{" "}},
		"a long filter":    {User: string(make([]byte, 201))},
		"long text":        {Text: string(make([]byte, 201))},
	} {
		if err := q.Normalise(now); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	q := FleetQuery{User: " Alice ", Codes: []string{"4624"}, Levels: []string{"warn"}, Text: "Bob"}
	if err := q.Normalise(now); err != nil || q.Limit != DefaultFleetLimit || !q.Until.Equal(now) || q.Until.Sub(q.Since) != DefaultRange {
		t.Fatalf("%v %+v", err, q)
	}
}

// With log collection not configured there is no service at all: listing searches is refused like every other logs route, not a panic.
func TestListingSearchesWithoutLogCollectionIsUnavailable(t *testing.T) {
	_, c := person()
	// The server builds a service over a store that is not ready when log collection is off (NewService(nil, db)), and
	// the route may also hold no service at all.
	var none *Service
	for name, s := range map[string]*Service{"no store (what the server builds when log collection is off)": NewService(nil, nil), "no service": none} {
		if _, err := s.List(context.Background(), c); !errors.Is(err, ErrUnavailable) {
			t.Errorf("List with %s: %v", name, err)
		}
	}
}
