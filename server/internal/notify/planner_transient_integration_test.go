//go:build integration

package notify

import (
	"context"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

// The planner's answer to a transient failure (ADR-0053, slice 4), with the
// failure injected where it happens: the transaction that marks a journal row
// planned fails with a serialization failure (SQLSTATE 40001) while a row sits
// in the table the trigger reads.

// injectTransient makes every update that marks a journal row planned fail as
// a serialization failure while fail() is on, and returns its switch.
func (f *fx) injectTransient() (on, off func()) {
	f.t.Helper()
	// The triggers are the test's own, made as the database's superuser.
	admin := func(q string) {
		f.t.Helper()
		c, err := pgx.Connect(f.ctx, f.dsn)
		if err != nil {
			f.t.Fatal(err)
		}
		defer c.Close(context.Background())
		if _, err := c.Exec(f.ctx, q); err != nil {
			f.t.Fatalf("%s: %v", q, err)
		}
	}
	admin(`CREATE TABLE test_planner_fail (x int)`)
	admin(`CREATE FUNCTION test_planner_fail() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS $$
		BEGIN
			IF EXISTS (SELECT 1 FROM test_planner_fail) THEN
				RAISE EXCEPTION 'injected serialization failure' USING ERRCODE = '40001';
			END IF;
			RETURN NEW;
		END $$`)
	admin(`CREATE TRIGGER test_planner_fail BEFORE UPDATE ON notification_events
		FOR EACH ROW WHEN (NEW.status = 'planned') EXECUTE FUNCTION test_planner_fail()`)
	return func() { admin(`INSERT INTO test_planner_fail VALUES (1)`) }, func() { admin(`DELETE FROM test_planner_fail`) }
}

func (f *fx) threeAlerts(r *receiver) {
	f.t.Helper()
	f.rule(nil, "all", []Channel{f.platformHook(r, "psa")}, nil)
	site := f.site(f.orgA, "Main", "UTC")
	for _, name := range []string{"SRV01", "SRV02", "SRV03"} {
		f.alert(f.device(f.orgA, site, name), nil, "cpu")
	}
}

// A transient failure plans nothing, leaves every row as it was, and the next
// run plans each row once.
func TestATransientFailureLeavesTheBatchAndTheNextRunPlansItOnce(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	f.threeAlerts(r)
	on, off := f.injectTransient()

	on()
	for i := 1; i < PlanTransient; i++ {
		if err := f.svc.Plan(f.ctx); err == nil {
			t.Fatalf("run %d: the injected failure was not returned", i)
		}
		if f.svc.ps.transient != i || f.svc.ps.rowByRow {
			t.Fatalf("run %d: %d failures counted, row by row %v", i, f.svc.ps.transient, f.svc.ps.rowByRow)
		}
	}
	if f.n(`SELECT count(*) FROM notification_events WHERE status = 'new'`) != 3 || f.deliveries("true") != 0 {
		t.Fatal("a failed run left something planned or queued")
	}
	off()
	f.planAndSend()
	if f.svc.ps.transient != 0 || f.svc.ps.rowByRow {
		t.Errorf("after a good run: %d failures counted, row by row %v", f.svc.ps.transient, f.svc.ps.rowByRow)
	}
	if f.n(`SELECT count(*) FROM notification_events WHERE status = 'planned'`) != 3 || len(r.got()) != 3 {
		t.Fatalf("planned %d, sent %d", f.n(`SELECT count(*) FROM notification_events WHERE status = 'planned'`), len(r.got()))
	}
	// No failure counts against a row that was never planned alone.
	if f.n(`SELECT count(*) FROM notification_events WHERE failed_runs > 0`) != 0 {
		t.Error("a batch's failure was counted against its rows")
	}
}

// Three transient failures in a row send the planner row by row with a
// smaller batch; each failed row is counted, and once the failure goes, every
// row is planned exactly once and the planner is back to batches.
func TestThreeTransientFailuresGoRowByRowAndRecoverWithEachRowOnce(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	f.threeAlerts(r)
	on, off := f.injectTransient()

	on()
	for range PlanTransient {
		_ = f.svc.Plan(f.ctx)
	}
	if !f.svc.ps.rowByRow || f.svc.ps.batch != PlanBatch/2 {
		t.Fatalf("after %d failures: row by row %v, batch %d", PlanTransient, f.svc.ps.rowByRow, f.svc.ps.batch)
	}
	// Row by row, the failure is counted against each row (transient or not),
	// and a row is not set aside until its third.
	if err := f.svc.Plan(f.ctx); err != nil {
		t.Fatal(err)
	}
	if f.n(`SELECT count(*) FROM notification_events WHERE failed_runs = 1 AND status = 'new'`) != 3 {
		t.Fatal("each row's failure was not counted once")
	}
	off()
	f.planAndSend()
	if f.svc.ps.rowByRow || f.svc.ps.batch != PlanBatch || f.svc.ps.transient != 0 {
		t.Errorf("not back to batches: %+v", f.svc.ps)
	}
	if f.n(`SELECT count(*) FROM notification_events WHERE status = 'planned'`) != 3 || len(r.got()) != 3 {
		t.Fatalf("planned and sent once each: %d, %d", f.n(`SELECT count(*) FROM notification_events WHERE status = 'planned'`), len(r.got()))
	}
	if f.n(`SELECT count(*) FROM notices WHERE kind = $1`, NoticeQuarantined) != 0 {
		t.Error("a row that failed once was set aside")
	}
}

// A row that keeps failing is set aside at its third failure, even when each is
// transient: the others were planned meanwhile.
func TestARowThatKeepsFailingTransientlyIsSetAside(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	f.threeAlerts(r)
	on, off := f.injectTransient()

	on()
	for range PlanTransient + PlanQuarantine {
		_ = f.svc.Plan(f.ctx)
	}
	if f.n(`SELECT count(*) FROM notification_events WHERE status = 'quarantined'`) != 3 {
		t.Fatalf("quarantined %d", f.n(`SELECT count(*) FROM notification_events WHERE status = 'quarantined'`))
	}
	off()
	f.advance(time.Second)
	f.planAndSend()
	if len(r.got()) != 0 {
		t.Fatal("a set-aside row was planned without a retry")
	}
}
