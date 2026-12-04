//go:build integration

package logdetect

import (
	"context"
	"crypto/rand"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/logstore/logstoretest"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

var t0 = time.Now().UTC().Truncate(time.Hour).Add(-3 * time.Hour)

type fx struct {
	t         *testing.T
	ctx       context.Context
	main      *database.DB
	store     *logstore.Store
	superDSN  string
	w         *Worker
	org, site uuid.UUID
	dev       uuid.UUID
	seq       int64
}

func newFx(t *testing.T) *fx {
	t.Helper()
	inst := testdb.New(t)
	logs, dsn := logstoretest.New(t)
	f := &fx{t: t, ctx: context.Background(), main: inst.DB, superDSN: dsn}
	f.store = logstore.New(logs, logstoretest.Quiet)
	f.w = New(f.store, inst.DB, logstoretest.Quiet)
	f.org = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.site = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.org)
	f.dev = f.device("pc1")
	return f
}

func (f *fx) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.main.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fx) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.main.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) device(name string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, 'windows', $4, now() - interval '1 day', now()) RETURNING id`, f.org, f.site, name, key)
}

// ingest stores events of one source as one block.
func (f *fx) ingest(source string, evs ...logblock.Event) {
	f.t.Helper()
	b, err := logblock.Seal(source, logblock.ClassFor(source), evs)
	if err != nil {
		f.t.Fatal(err)
	}
	f.seq++
	blk := agentproto.CollectedBlock{Seq: f.seq, Source: source, Class: b.Class, Start: b.Start, End: b.End, Count: b.Count, Raw: b.Raw, Codec: b.Codec, Data: b.Data}
	if _, err := f.store.Ingest(f.ctx, logstore.Device{ID: f.dev, Organization: f.org, Site: f.site}, agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{blk}}); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) once() {
	f.t.Helper()
	if err := f.w.Once(f.ctx); err != nil {
		f.t.Fatal(err)
	}
}

type alertRow struct {
	id                          uuid.UUID
	name, kind, check, severity string
	subject, label, detail      string
	value, last                 float64
	status, resolution          string
}

func (f *fx) alerts() []alertRow {
	f.t.Helper()
	var out []alertRow
	err := f.main.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(f.ctx, `SELECT id, name, kind, coalesce(check_name, ''), severity, subject, subject_label, detail, value, last_value, status, coalesce(resolution, '')
			FROM alerts WHERE kind = 'log' ORDER BY seq`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var a alertRow
			if err := rows.Scan(&a.id, &a.name, &a.kind, &a.check, &a.severity, &a.subject, &a.label, &a.detail, &a.value, &a.last, &a.status, &a.resolution); err != nil {
				return err
			}
			out = append(out, a)
		}
		return rows.Err()
	})
	if err != nil {
		f.t.Fatal(err)
	}
	return out
}

func win(at time.Time, id string, fields map[string]string) logblock.Event {
	if fields == nil {
		fields = map[string]string{}
	}
	return logblock.Event{Time: at, Level: "info", ID: id, Message: "event " + id, Fields: fields}
}

func clearEvent(at time.Time, who string) logblock.Event {
	return win(at, "1102", map[string]string{"provider": "Microsoft-Windows-Eventlog", "SubjectUserName": who, "SubjectDomainName": "CONTOSO"})
}

func TestLogClearedOpensOneAlertEach(t *testing.T) {
	f := newFx(t)
	f.ingest("windows.security", clearEvent(t0, "dadmin"), clearEvent(t0.Add(time.Hour), "eve"))
	f.once()
	f.once() // again: nothing is opened twice
	got := f.alerts()
	if len(got) != 2 {
		t.Fatalf("%+v", got)
	}
	a := got[0]
	if a.name != "Log cleared" || a.check != "log_cleared" || a.severity != "critical" || a.status != "open" ||
		a.label != "Security" || !strings.Contains(a.detail, `CONTOSO\dadmin`) || !strings.HasPrefix(a.subject, "event:1102:") {
		t.Fatalf("%+v", a)
	}
	if !strings.Contains(got[1].detail, `CONTOSO\eve`) {
		t.Fatalf("%+v", got[1])
	}
	if pending, _ := f.store.PendingDetections(f.ctx, 10); len(pending) != 0 {
		t.Fatalf("%d left", len(pending))
	}
}

func TestAPolicyThatIsOffOpensNothing(t *testing.T) {
	f := newFx(t)
	f.exec(`UPDATE alert_policies SET enabled = false WHERE kind = 'log' AND check_name = 'log_cleared'`)
	f.ingest("windows.security", clearEvent(t0, "dadmin"))
	f.once()
	if got := f.alerts(); len(got) != 0 {
		t.Fatalf("%+v", got)
	}
	// The match is handled all the same: turning the policy on later does not
	// raise what was before.
	if pending, _ := f.store.PendingDetections(f.ctx, 10); len(pending) != 0 {
		t.Fatalf("%d left", len(pending))
	}
}

func TestAnOrganizationsPolicyCoversOnlyItsDevices(t *testing.T) {
	f := newFx(t)
	f.exec(`UPDATE alert_policies SET enabled = false WHERE kind = 'log'`)
	other := f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	f.exec(`INSERT INTO alert_policies (organization_id, name, description, kind, check_name, minutes, severity) VALUES ($1, 'Globex clears', '', 'log', 'log_cleared', 1, 'warning')`, other)
	f.ingest("windows.security", clearEvent(t0, "dadmin"))
	f.once()
	if got := f.alerts(); len(got) != 0 {
		t.Fatalf("%+v", got)
	}
	f.exec(`UPDATE alert_policies SET organization_id = $1 WHERE name = 'Globex clears'`, f.org)
	f.ingest("windows.security", clearEvent(t0.Add(time.Hour), "eve"))
	f.once()
	if got := f.alerts(); len(got) != 1 || got[0].name != "Globex clears" || got[0].severity != "warning" {
		t.Fatalf("%+v", got)
	}
}

func fail(at time.Time) logblock.Event { return win(at, "4625", nil) }

func TestFailedSigninsAreCountedByEventTime(t *testing.T) {
	f := newFx(t)
	// 19 in the window: under the policy's 20 in 10 minutes.
	var evs []logblock.Event
	for i := range 19 {
		evs = append(evs, fail(t0.Add(time.Duration(i*20)*time.Second)))
	}
	f.ingest("windows.security", evs...)
	f.once()
	if got := f.alerts(); len(got) != 0 {
		t.Fatalf("%+v", got)
	}
	// 20 more, each 2 minutes apart: never 20 in 10 minutes, so still none.
	evs = nil
	for i := range 20 {
		evs = append(evs, fail(t0.Add(time.Hour+time.Duration(i*2)*time.Minute)))
	}
	f.ingest("windows.security", evs...)
	f.once()
	if got := f.alerts(); len(got) != 0 {
		t.Fatalf("%+v", got)
	}
	// A late batch fills the first window to 20: it counts where it happened.
	f.ingest("windows.security", fail(t0.Add(7*time.Minute)))
	f.once()
	got := f.alerts()
	if len(got) != 1 || got[0].check != "failed_signins" || got[0].value < 20 || got[0].subject != "" {
		t.Fatalf("%+v", got)
	}
	// Further matches count into the same alert.
	before := got[0].last
	f.ingest("windows.security", fail(t0.Add(3*time.Hour-time.Minute)), fail(t0.Add(3*time.Hour-30*time.Second)))
	f.once()
	got = f.alerts()
	if len(got) != 1 || got[0].last != before+2 || !strings.Contains(got[0].detail, "Failed sign-ins on pc1") {
		t.Fatalf("%+v", got)
	}
}

func TestAStickyDetectionCountsIntoOneAlertAndExpires(t *testing.T) {
	f := newFx(t)
	f.ingest("windows.security", win(t0, "4728", map[string]string{"TargetSid": "S-1-5-32-544", "MemberName": "secret-user"}))
	f.once()
	f.ingest("windows.security", win(t0.Add(time.Hour), "4732", map[string]string{"TargetSid": "S-1-5-32-544"}),
		win(t0.Add(time.Hour), "4732", map[string]string{"TargetSid": "S-1-5-32-545"}))
	f.once()
	got := f.alerts()
	if len(got) != 1 || got[0].check != "privileged_group" || got[0].last != 2 || got[0].value != 1 {
		t.Fatalf("%+v", got)
	}
	if strings.Contains(got[0].detail, "secret-user") {
		t.Fatalf("the alert names an event field: %q", got[0].detail)
	}
	// A week without a match: it expires; a new match opens another.
	f.w.now = func() time.Time { return time.Now().Add(8 * 24 * time.Hour) }
	f.once()
	got = f.alerts()
	if len(got) != 1 || got[0].status != "resolved" || got[0].resolution != "expired" {
		t.Fatalf("%+v", got)
	}
	f.w.now = time.Now
	f.ingest("windows.security", win(t0.Add(2*time.Hour), "4756", map[string]string{"TargetSid": "S-1-5-21-1-2-3-512"}))
	f.once()
	if got = f.alerts(); len(got) != 2 || got[1].status != "open" {
		t.Fatalf("%+v", got)
	}
}

func TestWhatEasyRMMChangedIsExplainedNotAlerted(t *testing.T) {
	f := newFx(t)
	// Configure logging reported a change; 4719 within minutes of it is its.
	if _, err := f.store.Ingest(f.ctx, logstore.Device{ID: f.dev, Organization: f.org, Site: f.site}, agentproto.CollectedBatch{
		Changes: []agentproto.CollectedChange{{Time: t0.Add(time.Minute), Kind: agentproto.ChangeAuditPolicy, Detail: "Logon"}}}); err != nil {
		t.Fatal(err)
	}
	f.ingest("windows.security", win(t0.Add(2*time.Minute), "4719", nil))
	// A defender run by hardening: 5001 in its time is its.
	job := f.id(`INSERT INTO jobs (id, script_name, shell, body, body_sha256, timeout_seconds, expires_at, kind, hardening)
		VALUES (gen_random_uuid(), 'hardening', 'sh', 'x', decode(repeat('00', 32), 'hex'), 600, now() + interval '1 day', 'hardening',
		'{"platform":"windows","mode":"undo","modules":["defender"]}') RETURNING id`)
	f.exec(`INSERT INTO job_runs (job_id, organization_id, site_id, device_id, status, expires_at, started_at, finished_at, exit_code)
		VALUES ($1, $2, $3, $4, 'succeeded', now() + interval '1 day', $5, $6, 0)`, job, f.org, f.site, f.dev, t0.Add(time.Hour), t0.Add(time.Hour+time.Minute))
	f.ingest("windows.defender", win(t0.Add(time.Hour+30*time.Second), "5001", nil))
	f.once()
	if got := f.alerts(); len(got) != 0 {
		t.Fatalf("EasyRMM's own changes opened alerts: %+v", got)
	}
	// The logs show the cause.
	res, err := f.store.Read(f.ctx, database.System, f.dev, logstore.Query{Since: t0.Add(-time.Hour), Until: t0.Add(90 * time.Minute)}, false)
	if err != nil {
		t.Fatal(err)
	}
	causes := map[string]string{}
	for _, e := range res.Items {
		causes[e.ID] = e.Cause
	}
	if causes["4719"] != "Configure logging changed the audit policy" || causes["5001"] != "A hardening run changed Defender's settings" {
		t.Fatalf("%+v", causes)
	}
	// The same events when nothing of EasyRMM's explains them alert.
	f.ingest("windows.security", win(t0.Add(2*time.Hour), "4719", nil))
	f.ingest("windows.defender", win(t0.Add(2*time.Hour), "5010", nil))
	f.once()
	got := f.alerts()
	if len(got) != 2 {
		t.Fatalf("%+v", got)
	}
	checks := got[0].check + "," + got[1].check
	if checks != "audit_policy_changed,protection_off" && checks != "protection_off,audit_policy_changed" {
		t.Fatalf("%s", checks)
	}
}

type fakeNotices struct{ raised, resolved []string }

func (n *fakeNotices) RaisePlatformNotice(_ context.Context, kind, _, _, _ string) error {
	n.raised = append(n.raised, kind)
	return nil
}

func (n *fakeNotices) ResolvePlatformNotice(_ context.Context, kind, _ string) error {
	n.resolved = append(n.resolved, kind)
	return nil
}

func TestANoticeWhileTheLogStoreIsDown(t *testing.T) {
	f := newFx(t)
	n := &fakeNotices{}
	f.w.SetNotices(n)
	ready := f.w.store
	ctx, cancel := context.WithCancel(f.ctx)
	defer cancel()
	// A store that is not ready: its migration cannot reach a database.
	down := logstore.New(nil, logstoretest.Quiet)
	bad, err := pgx.ParseConfig("postgres://nobody@127.0.0.1:1/none?sslmode=disable&connect_timeout=1")
	if err != nil {
		t.Fatal(err)
	}
	go down.Start(ctx, bad)
	deadline := time.Now().Add(5 * time.Second)
	for down.Ready() && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	f.w.store = down
	f.w.watchStore(f.ctx)
	f.w.watchStore(f.ctx) // once
	if fmt.Sprint(n.raised) != "["+NoticeIngestStopped+"]" || len(n.resolved) != 0 {
		t.Fatalf("%+v", n)
	}
	f.w.store = ready
	f.w.watchStore(f.ctx)
	f.w.watchStore(f.ctx)
	if len(n.resolved) != 1 || n.resolved[0] != NoticeIngestStopped {
		t.Fatalf("%+v", n)
	}
}

// groupPolicyAudit records a Group Policy change EasyRMM made, as the audit log does.
func (f *fx) groupPolicyAudit(at time.Time, summary string) {
	f.t.Helper()
	err := f.main.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return audit.New(f.main, func() time.Time { return at }).Write(f.ctx, tx, audit.Event{Actor: audit.SystemActor("winmod"),
			Action: "winmod.group_policy.gpo_edit.change", Outcome: audit.Success, OrganizationID: f.org, Details: map[string]any{"summary": summary}})
	})
	if err != nil {
		f.t.Fatal(err)
	}
}

func TestAGroupPolicyChangeEasyRMMMadeExplainsTheAuditPolicyItSets(t *testing.T) {
	f := newFx(t)
	// EasyRMM changed audit settings in a Group Policy object; computers apply
	// it within the refresh interval, so 4719 an hour later is Group Policy's.
	f.groupPolicyAudit(t0, "Set Audit Logon to Success and Failure")
	f.ingest("windows.security", win(t0.Add(time.Hour), "4719", nil))
	f.once()
	if got := f.alerts(); len(got) != 0 {
		t.Fatalf("Group Policy applying audit policy opened %+v", got)
	}
	res, err := f.store.Read(f.ctx, database.System, f.dev, logstore.Query{Since: t0, Until: t0.Add(2 * time.Hour)}, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Items) != 1 || res.Items[0].Cause != "EasyRMM changed a Group Policy object that sets audit policy" {
		t.Fatalf("%+v", res.Items)
	}
	// After the window, or with no audit setting in the change, the event alerts.
	f.ingest("windows.security", win(t0.Add(5*time.Hour), "4719", nil))
	f.groupPolicyAudit(t0.Add(6*time.Hour), "Set the screen saver timeout")
	f.ingest("windows.security", win(t0.Add(6*time.Hour+time.Minute), "4719", nil))
	f.once()
	if got := f.alerts(); len(got) != 1 || got[0].check != "audit_policy_changed" {
		t.Fatalf("%+v", got)
	}
}

func TestOnlyOneServerEvaluatesAtATime(t *testing.T) {
	f := newFx(t)
	second := New(f.store, f.main, logstoretest.Quiet)
	t.Cleanup(second.Close)
	t.Cleanup(f.w.Close)
	f.ingest("windows.security", clearEvent(t0, "dadmin"))
	f.once() // the first takes the lead
	f.ingest("windows.security", clearEvent(t0.Add(time.Hour), "eve"))
	if err := second.Once(f.ctx); err != nil {
		t.Fatal(err)
	}
	if got := f.alerts(); len(got) != 1 {
		t.Fatalf("a second evaluator ran while the first led: %+v", got)
	}
	f.w.Close() // the first stops; the second leads from its next pass
	if err := second.Once(f.ctx); err != nil {
		t.Fatal(err)
	}
	if got := f.alerts(); len(got) != 2 {
		t.Fatalf("%+v", got)
	}
}

func (f *fx) replayed() (n int) {
	f.t.Helper()
	if err := f.main.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM alerts WHERE kind = 'log' AND replayed`).Scan(&n)
	}); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func TestAlertsLostInARollbackAreOpenedAgainMarked(t *testing.T) {
	f := newFx(t)
	t.Cleanup(f.w.Close)
	f.ingest("windows.security", clearEvent(t0, "dadmin"))
	f.once()
	if len(f.alerts()) != 1 || f.replayed() != 0 {
		t.Fatalf("%+v", f.alerts())
	}
	// The main database is restored from a backup made before the alert: the
	// alert is gone and the evaluator's position is the backup's.
	f.exec(`DELETE FROM alerts WHERE kind = 'log'`)
	f.exec(`UPDATE log_evaluator SET position = 0`)
	// A clear received after the rollback is not a replay.
	f.ingest("windows.security", clearEvent(t0.Add(time.Hour), "eve"))
	f.once()
	got := f.alerts()
	if len(got) != 2 || f.replayed() != 1 {
		t.Fatalf("the lost alert and the new one: %d alerts, %d replayed", len(got), f.replayed())
	}
	// A pass after that finds nothing to replay.
	f.once()
	if len(f.alerts()) != 2 || f.replayed() != 1 {
		t.Fatalf("%+v", f.alerts())
	}
	// A restored log store is behind the position: the position follows it.
	f.exec(`UPDATE log_evaluator SET position = 1000000`)
	f.once()
	var pos int64
	if err := f.main.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT position FROM log_evaluator`).Scan(&pos)
	}); err != nil || pos >= 1000000 {
		t.Fatalf("position %d, %v", pos, err)
	}
}

// A log store restored from an older backup holds matches its backup had not
// handled, which the main database counted into alerts that still exist: they
// are not counted again (ADR-0060, Detections, the rollback).
func TestAStoreRestoredFromAnOlderBackupDoesNotCountTwice(t *testing.T) {
	f := newFx(t)
	t.Cleanup(f.w.Close)
	f.ingest("windows.security", win(t0, "4728", map[string]string{"TargetSid": "S-1-5-32-544"}))
	f.ingest("windows.security", win(t0.Add(time.Minute), "4732", map[string]string{"TargetSid": "S-1-5-32-544"}))
	f.once()
	f.ingest("windows.security", win(t0.Add(2*time.Minute), "4732", map[string]string{"TargetSid": "S-1-5-32-544"}))
	f.once()
	got := f.alerts()
	if len(got) != 1 || got[0].last != 3 {
		t.Fatalf("before the restore: %+v", got)
	}
	// The store is restored from a backup made after the first two matches
	// arrived and before they were handled: the third is gone, the two are
	// unhandled again, and the evaluator's position is above them.
	conn, err := pgx.Connect(f.ctx, f.superDSN)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close(f.ctx) }()
	for _, q := range []string{
		`DELETE FROM log_detections WHERE id = (SELECT max(id) FROM log_detections)`,
		`UPDATE log_detections SET handled_at = NULL`,
	} {
		if _, err := conn.Exec(f.ctx, q); err != nil {
			t.Fatal(err)
		}
	}
	f.once()
	if got = f.alerts(); len(got) != 1 || got[0].last != 3 {
		t.Fatalf("the two matches were counted again: %+v", got)
	}
	// A match received after the restore counts as usual.
	f.ingest("windows.security", win(t0.Add(3*time.Minute), "4732", map[string]string{"TargetSid": "S-1-5-32-544"}))
	f.once()
	if got = f.alerts(); len(got) != 1 || got[0].last != 4 {
		t.Fatalf("a new match: %+v", got)
	}
}
