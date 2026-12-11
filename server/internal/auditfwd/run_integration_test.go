//go:build integration

package auditfwd

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

// Run ends at either of two places when its context ends: after a round, or
// while it waits for the next. A context over before the first round is the
// first; a context that ends while a failing round's backoff is running is the
// second, and the backoff (a second) is far longer than the moment between
// the round's record of its failure and the start of the wait.
func TestRunEndsWhereverItsContextEnds(t *testing.T) {
	f := newFixture(t)
	stops := func(ctx context.Context) chan struct{} {
		done := make(chan struct{})
		go func() { f.svc.Run(ctx); close(done) }()
		return done
	}
	finished := func(done chan struct{}) {
		t.Helper()
		select {
		case <-done:
		case <-time.After(10 * time.Second):
			t.Fatal("Run did not stop")
		}
	}
	over, cancel := context.WithCancel(f.ctx)
	cancel()
	finished(stops(over))

	f.update(Input{Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: closedPort(t, "tcp"), StartFrom: "beginning"})
	f.record(1)
	waiting, stop := context.WithCancel(f.ctx)
	done := stops(waiting)
	deadline := time.Now().Add(10 * time.Second)
	for {
		if s, _ := f.get(); s.Status.LastError != "" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the failing round was never recorded")
		}
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(200 * time.Millisecond)
	stop()
	finished(done)
}

// Run sends a full batch and goes straight on to the next, waits out the poll
// interval when it has caught up, and picks up what is recorded in the meantime.
func TestRunContinuesAFullBatchAndPollsForTheNext(t *testing.T) {
	f := newFixture(t)
	col := newCollector(t, TCP, nil)
	f.update(Input{Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, StartFrom: "beginning"})
	f.record(BatchSize + 1)
	total := int(f.count())
	ctx, cancel := context.WithCancel(f.ctx)
	done := make(chan struct{})
	go func() { f.svc.Run(ctx); close(done) }()
	defer func() {
		cancel()
		<-done
	}()
	for range total {
		receive(t, col)
	}
	// Caught up: the next record waits for the next poll.
	f.record(1)
	receive(t, col)
}

// A saved destination can be tested by its id, and the attempt is kept with
// its deliveries; an unknown id, or one of another owner, is not found. A
// test over RELP is acknowledged by the collector.
func TestTestsOfSavedAndRelpDestinations(t *testing.T) {
	f := newFixture(t)
	col := newCollector(t, TCP, nil)
	s := f.update(Input{Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, StartFrom: "beginning"})
	res, err := f.svc.Test(f.ctx, f.admin, Owner{}, s.ID, Input{Transport: TCP, Host: "127.0.0.1", Port: col.port})
	if err != nil || !res.OK {
		t.Fatalf("test of a saved destination: %+v %v", res, err)
	}
	receive(t, col)
	if _, err := f.svc.Test(f.ctx, f.admin, Owner{}, uuid.New(), Input{Transport: TCP, Host: "127.0.0.1", Port: col.port}); !isNotFound(err) {
		t.Fatalf("test of an unknown destination: %v", err)
	}
	if _, err := f.svc.Test(f.ctx, f.admin, Owner{Organization: uuid.New()}, s.ID, Input{Transport: TCP, Host: "127.0.0.1", Port: col.port}); !isNotFound(err) {
		t.Fatalf("test of another owner's destination: %v", err)
	}

	relp := newRelpCollector(t, nil)
	res, err = f.svc.Test(f.ctx, f.admin, Owner{}, uuid.Nil, Input{Transport: RELP, Host: "127.0.0.1", Port: relp.port()})
	if err != nil || !res.OK || !strings.Contains(res.Message, "acknowledged") {
		t.Fatalf("RELP: %+v %v", res, err)
	}
	pki := newPKI(t)
	relps := newRelpCollector(t, pki.serverTLS(t, false))
	res, err = f.svc.Test(f.ctx, f.admin, Owner{}, uuid.Nil, Input{Transport: RELPS, Host: "127.0.0.1", Port: relps.port(), CACert: pki.caPEM})
	if err != nil || !res.OK || !strings.Contains(res.Message, "acknowledged") {
		t.Fatalf("RELPS: %+v %v", res, err)
	}
}

// When the database cannot be reached, which is what every call finds when the
// server shuts down in the middle of one, each call reports it and none
// panics or reports success.
func TestEveryCallReportsADatabaseItCannotReach(t *testing.T) {
	f := newFixture(t)
	f.logsFixture()
	col := newCollector(t, TCP, nil)
	s := f.update(Input{Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, StartFrom: "beginning", CarriesLogs: true})
	ctx, cancel := context.WithCancel(f.ctx)
	cancel()
	in := Input{Name: "Other", Transport: TCP, Host: "127.0.0.1", Port: col.port}
	for name, call := range map[string]func() error{
		"List":                  func() error { _, err := f.svc.List(ctx, Owner{}); return err },
		"ListOrganizationOwned": func() error { _, err := f.svc.ListOrganizationOwned(ctx); return err },
		"Get":                   func() error { _, err := f.svc.Get(ctx, Owner{}, s.ID); return err },
		"Create":                func() error { _, err := f.svc.Create(ctx, f.admin, Owner{}, in); return err },
		"Update":                func() error { _, err := f.svc.Update(ctx, f.admin, Owner{}, s.ID, in); return err },
		"Approve":               func() error { _, err := f.svc.Approve(ctx, f.admin, s.ID, true); return err },
		"Delete":                func() error { return f.svc.Delete(ctx, f.admin, Owner{}, s.ID) },
		"Test":                  func() error { _, err := f.svc.Test(ctx, f.admin, Owner{}, s.ID, in); return err },
		"Deliveries":            func() error { _, err := f.svc.Deliveries(ctx, Owner{}, s.ID); return err },
		"Forward":               func() error { _, err := f.svc.Forward(ctx); return err },
		"ForwardLogs":           func() error { _, err := f.svc.ForwardLogs(ctx); return err },
		"forwardAudit":          func() error { _, err := f.svc.forwardAudit(ctx, s.ID); return err },
		"forwardLogsTo":         func() error { _, err := f.svc.forwardLogsTo(ctx, s.ID); return err },
		"auditDestinations":     func() error { _, err := f.svc.auditDestinations(ctx); return err },
	} {
		if err := call(); err == nil {
			t.Errorf("%s reported success without a database", name)
		}
	}
	f.svc.pruneConns(ctx) // reports nothing, and leaves the connections as they were
	if s, err := f.get(); err != nil || !s.Enabled {
		t.Fatalf("destination after the failed calls: %+v %v", s, err)
	}
}

// A collector that hangs up on a message is a failed delivery, reported and
// retried over a new connection with nothing lost.
func TestACollectorThatHangsUpOnAMessageIsRetried(t *testing.T) {
	f := newFixture(t)
	col := newRelpCollector(t, nil)
	f.update(Input{Enabled: true, Transport: RELP, Host: "127.0.0.1", Port: col.port(), StartFrom: "beginning"})
	f.record(1)
	col.hangUp.Store(1)
	if n, err := f.svc.Forward(f.ctx); err == nil || n != 0 {
		t.Fatalf("forwarded %d to a collector that hung up: %v", n, err)
	}
	if s, _ := f.get(); s.Status.LastError == "" || s.Status.Backlog == 0 {
		t.Fatalf("status after the hang-up %+v", s.Status)
	}
	if n := f.forward(); n == 0 {
		t.Fatal("nothing was sent on the retry")
	}
	if s, _ := f.get(); s.Status.Backlog != 0 {
		t.Fatalf("status after the retry %+v", s.Status)
	}
}

// Testing a destination that nothing listens on says so, and one that carries
// only the logs is tested with the logs' facility.
func TestTestsOfAnUnreachableAndALogsOnlyDestination(t *testing.T) {
	f := newFixture(t)
	res, err := f.svc.Test(f.ctx, f.admin, Owner{}, uuid.Nil, Input{Transport: TCP, Host: "127.0.0.1", Port: closedPort(t, "tcp")})
	if err != nil || res.OK || !strings.Contains(res.Message, "nothing accepts TCP") {
		t.Fatalf("TCP to nothing: %+v %v", res, err)
	}
	col := newCollector(t, TCP, nil)
	res, err = f.svc.Test(f.ctx, f.admin, Owner{}, uuid.Nil, Input{Transport: TCP, Host: "127.0.0.1", Port: col.port, CarriesLogs: true, LogFacility: 17})
	if err != nil || !res.OK {
		t.Fatalf("logs only: %+v %v", res, err)
	}
	if r := receive(t, col); r.pri != "142" { // local1 (17*8) + informational (6)
		t.Fatalf("priority %s", r.pri)
	}
}

// Deleting a destination resolves its alert in the console.
func TestDeletingADestinationResolvesItsAlert(t *testing.T) {
	f := newFixture(t)
	n := &notices{}
	f.svc.SetNotices(n)
	s := f.update(Input{Enabled: false, Transport: TCP, Host: "127.0.0.1", Port: 6514})
	if err := f.svc.Delete(f.ctx, f.admin, Owner{}, s.ID); err != nil {
		t.Fatal(err)
	}
	if len(n.resolved) != 1 || n.resolved[0] != "syslog_destination_failing:"+s.ID.String() {
		t.Fatalf("resolved %v", n.resolved)
	}
}
