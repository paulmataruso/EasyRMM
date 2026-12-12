//go:build integration

package auditfwd

import (
	"context"
	"encoding/json"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// fakeStore is a log store: blocks with the transaction that stored them, a
// horizon, and an identity.
type fakeStore struct {
	mu       sync.Mutex
	ident    string
	horizon  int64
	xmax     int64
	blocks   []logstore.ForwardBlock
	oldest   *logstore.ForwardBlock
	eventsIn int64
}

func (f *fakeStore) Ready() bool { return true }
func (f *fakeStore) Identity(context.Context) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.ident, nil
}
func (f *fakeStore) Horizon(context.Context) (int64, int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.horizon, f.xmax, nil
}
func (f *fakeStore) BlocksAfter(_ context.Context, txid, id, horizon int64, fl logstore.ForwardFilter, limit int) ([]logstore.ForwardBlock, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []logstore.ForwardBlock
	for _, b := range f.blocks {
		if (b.TxID < txid || b.TxID == txid && b.ID <= id) || b.TxID >= horizon {
			continue
		}
		if len(fl.Organizations) > 0 && !containsID(fl.Organizations, b.OrganizationID) {
			continue
		}
		if len(fl.Sources) > 0 && !containsStr(fl.Sources, b.Source) {
			continue
		}
		out = append(out, b)
		if len(out) == limit {
			break
		}
	}
	return out, nil
}
func (f *fakeStore) Oldest(context.Context) (int64, int64, time.Time, bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.oldest == nil {
		return 0, 0, time.Time{}, false, nil
	}
	return f.oldest.TxID, f.oldest.ID, f.oldest.Start, true, nil
}
func (f *fakeStore) EventsBetween(context.Context, time.Time, time.Time, []uuid.UUID) (int64, error) {
	return f.eventsIn, nil
}

func containsID(l []uuid.UUID, id uuid.UUID) bool {
	for _, x := range l {
		if x == id {
			return true
		}
	}
	return false
}

func containsStr(l []string, s string) bool {
	for _, x := range l {
		if x == s {
			return true
		}
	}
	return false
}

// notices records what the service raised.
type notices struct {
	mu       sync.Mutex
	raised   []string
	resolved []string
}

func (n *notices) Raise(_ context.Context, _ *uuid.UUID, kind, subject, _, _ string) error {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.raised = append(n.raised, kind+":"+subject)
	return nil
}

func (n *notices) Resolve(_ context.Context, _ *uuid.UUID, kind, subject string) error {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.resolved = append(n.resolved, kind+":"+subject)
	return nil
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, sql, args...).Scan(&id)
	}); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func block(t *testing.T, org, site, dev uuid.UUID, tx, id int64, source string, msgs ...string) logstore.ForwardBlock {
	t.Helper()
	base := time.Date(2026, 12, 3, 9, 0, 0, 0, time.UTC)
	var evs []logblock.Event
	for i, m := range msgs {
		evs = append(evs, logblock.Event{Time: base.Add(time.Duration(i) * time.Second), Source: source, ID: "4625", Level: "warn", Message: m,
			Fields: map[string]string{"user": "bob"}, Sensitive: map[string]string{"cmdline": "secret --flag"}})
	}
	s, err := logblock.Seal(source, logblock.ClassSecurity, evs)
	if err != nil {
		t.Fatal(err)
	}
	return logstore.ForwardBlock{ID: id, TxID: tx, DeviceID: dev, OrganizationID: org, SiteID: site, Source: source,
		Start: s.Start, End: s.End, Count: s.Count, Codec: s.Codec, Data: s.Data}
}

func (f *fixture) logsFixture() (*fakeStore, *notices, uuid.UUID, uuid.UUID, uuid.UUID, uuid.UUID) {
	org := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	site := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	dev := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform) VALUES ($1, $2, 'DB-01', 'db01.acme.test', 'linux') RETURNING id`, org, site)
	st := &fakeStore{ident: "7001", horizon: 100, xmax: 100}
	n := &notices{}
	f.svc.SetLogs(st)
	f.svc.SetNotices(n)
	return st, n, org, site, dev, f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
}

func TestDeviceLogsAreForwardedInStoringOrderUpToTheHorizon(t *testing.T) {
	f := newFixture(t)
	st, _, org, site, dev, _ := f.logsFixture()
	col := newCollector(t, TCP, nil)
	no := false
	d, err := f.svc.Create(f.ctx, f.admin, Owner{}, Input{Name: "SIEM", Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port,
		CarriesLogs: true, LogSensitive: &no})
	if err != nil {
		t.Fatal(err)
	}
	// A destination without a position starts at the horizon and says from when.
	st.blocks = []logstore.ForwardBlock{block(t, org, site, dev, 50, 1, "windows.security", "old")}
	if n, err := f.svc.ForwardLogs(f.ctx); n != 0 || err != nil {
		t.Fatalf("first round: %d %v", n, err)
	}
	s, _ := f.svc.Get(f.ctx, Owner{}, d.ID)
	if s.Status.LogsSince == nil {
		t.Fatalf("no start time: %+v", s.Status)
	}
	// New blocks, one above the horizon: the transaction that stored it may
	// still commit a block behind it, so it waits.
	st.mu.Lock()
	st.blocks = append(st.blocks, block(t, org, site, dev, 105, 2, "windows.security", "first", "second"),
		block(t, org, site, dev, 106, 3, "linux.auth", "third"), block(t, org, site, dev, 120, 4, "windows.security", "later"))
	st.horizon, st.xmax = 110, 110
	st.mu.Unlock()
	n, err := f.svc.ForwardLogs(f.ctx)
	if n != 3 || err != nil {
		t.Fatalf("second round: %d %v", n, err)
	}
	var seen []string
	for range 3 {
		p := parse(t, col.next(t))
		var body map[string]any
		if err := json.Unmarshal([]byte(p[8]), &body); err != nil {
			t.Fatal(err)
		}
		if p[0] != "132" || p[3] != "db01.acme.test" || p[4] != "easyrmm" { // local0 (16*8) warning (4)
			t.Fatalf("header %q", p)
		}
		if body["organization"].(map[string]any)["name"] != "Acme" || body["device"].(map[string]any)["name"] != "DB-01" || body["site"].(map[string]any)["name"] != "HQ" {
			t.Fatalf("names in %v", body)
		}
		if _, has := body["sensitive"]; has {
			t.Fatalf("a sensitive field went where the destination asked for none: %v", body)
		}
		seen = append(seen, p[6]+":"+body["message"].(string))
	}
	if seen[0] != "windows.security:first" || seen[1] != "windows.security:second" || seen[2] != "linux.auth:third" {
		t.Fatalf("order %v", seen)
	}
	col.none(t, 300*time.Millisecond)
	// The horizon moves on: the held block follows.
	st.mu.Lock()
	st.horizon, st.xmax = 130, 130
	st.mu.Unlock()
	if n, _ := f.svc.ForwardLogs(f.ctx); n != 1 {
		t.Fatalf("after the horizon moved: %d", n)
	}
	if p := parse(t, col.next(t)); p[6] != "windows.security" {
		t.Fatalf("held block %q", p)
	}
	// Sensitive fields go where the destination says so.
	yes := true
	if _, err := f.svc.Update(f.ctx, f.admin, Owner{}, d.ID, Input{Name: "SIEM", Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, CarriesLogs: true, LogSensitive: &yes}); err != nil {
		t.Fatal(err)
	}
	st.mu.Lock()
	st.blocks = append(st.blocks, block(t, org, site, dev, 131, 5, "windows.security", "again"))
	st.horizon, st.xmax = 140, 140
	st.mu.Unlock()
	// The update moved the destination's position back to the horizon, so the
	// block stored before it is not resent; one stored after is.
	_, _ = f.svc.ForwardLogs(f.ctx) // starts at the horizon again
	st.mu.Lock()
	st.blocks = append(st.blocks, block(t, org, site, dev, 141, 6, "windows.security", "sensitive"))
	st.horizon, st.xmax = 150, 150
	st.mu.Unlock()
	if n, _ := f.svc.ForwardLogs(f.ctx); n != 1 {
		t.Fatalf("after the update: %d", n)
	}
	var body map[string]any
	_ = json.Unmarshal([]byte(parse(t, col.next(t))[8]), &body)
	if body["sensitive"] == nil {
		t.Fatalf("a destination that takes sensitive fields got none: %v", body)
	}
}

func TestDeviceLogFiltersByOrganizationAndSource(t *testing.T) {
	f := newFixture(t)
	st, _, org, site, dev, other := f.logsFixture()
	col := newCollector(t, TCP, nil)
	if _, err := f.svc.Create(f.ctx, f.admin, Owner{}, Input{Name: "Acme only", Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port,
		CarriesLogs: true, LogOrganizations: []uuid.UUID{org}, LogSources: []string{"windows.security"}}); err != nil {
		t.Fatal(err)
	}
	_, _ = f.svc.ForwardLogs(f.ctx)
	st.mu.Lock()
	st.blocks = []logstore.ForwardBlock{block(t, org, site, dev, 105, 1, "windows.security", "wanted"), block(t, org, site, dev, 106, 2, "linux.auth", "wrong source"),
		block(t, other, site, dev, 107, 3, "windows.security", "wrong organization")}
	st.horizon, st.xmax = 110, 110
	st.mu.Unlock()
	if n, _ := f.svc.ForwardLogs(f.ctx); n != 1 {
		t.Fatalf("forwarded %d", n)
	}
	var body map[string]any
	_ = json.Unmarshal([]byte(parse(t, col.next(t))[8]), &body)
	if body["message"] != "wanted" {
		t.Fatalf("%v", body)
	}
	col.none(t, 300*time.Millisecond)
}

func TestAnotherStoreResetsThePositionAndTheGapIsAudited(t *testing.T) {
	f := newFixture(t)
	st, _, org, site, dev, _ := f.logsFixture()
	col := newCollector(t, TCP, nil)
	d, _ := f.svc.Create(f.ctx, f.admin, Owner{}, Input{Name: "SIEM", Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, CarriesLogs: true})
	_, _ = f.svc.ForwardLogs(f.ctx)
	st.mu.Lock()
	st.blocks = []logstore.ForwardBlock{block(t, org, site, dev, 105, 1, "windows.security", "one")}
	st.horizon, st.xmax = 110, 110
	st.mu.Unlock()
	if n, _ := f.svc.ForwardLogs(f.ctx); n != 1 {
		t.Fatalf("forwarded %d", n)
	}
	col.next(t)
	// A store restored from a dump: another identity, transaction IDs that start again.
	st.mu.Lock()
	st.ident, st.horizon, st.xmax, st.eventsIn = "7002", 5, 5, 42
	st.blocks = []logstore.ForwardBlock{block(t, org, site, dev, 2, 1, "windows.security", "new store")}
	st.mu.Unlock()
	if n, _ := f.svc.ForwardLogs(f.ctx); n != 0 {
		t.Fatalf("forwarded %d on the round that reset the position", n)
	}
	s, _ := f.svc.Get(f.ctx, Owner{}, d.ID)
	if s.Status.GapEvents != 42 || s.Status.GapAt == nil || s.Status.LogsSince == nil {
		t.Fatalf("the gap is not shown: %+v", s.Status)
	}
	var n int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE action = 'logs.position_reset'`).Scan(&n)
	})
	if n != 1 {
		t.Fatalf("logs.position_reset audited %d times", n)
	}
	// From the reset, blocks stored after the horizon are sent.
	st.mu.Lock()
	st.blocks = append(st.blocks, block(t, org, site, dev, 6, 2, "windows.security", "after the reset"))
	st.horizon, st.xmax = 10, 10
	st.mu.Unlock()
	if n, _ := f.svc.ForwardLogs(f.ctx); n != 1 {
		t.Fatalf("after the reset: %d", n)
	}
	// A store that went back (a position ahead of the latest transaction) resets too.
	st.mu.Lock()
	st.horizon, st.xmax = 3, 3
	st.mu.Unlock()
	_, _ = f.svc.ForwardLogs(f.ctx)
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE action = 'logs.position_reset'`).Scan(&n)
	})
	if n != 2 {
		t.Fatalf("a store that went back was not caught: %d resets", n)
	}
}

func TestAFailingDestinationRaisesTheAlertAfterFifteenMinutesAndRecovers(t *testing.T) {
	f := newFixture(t)
	st, n, org, site, dev, _ := f.logsFixture()
	clock := time.Date(2026, 12, 3, 12, 0, 0, 0, time.UTC)
	f.svc.now = func() time.Time { return clock }
	col := newCollector(t, TCP, nil)
	port := col.port
	d, _ := f.svc.Create(f.ctx, f.admin, Owner{}, Input{Name: "SIEM", Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: port, CarriesLogs: true})
	_, _ = f.svc.ForwardLogs(f.ctx)
	col.close()
	st.mu.Lock()
	st.blocks = []logstore.ForwardBlock{block(t, org, site, dev, 105, 1, "windows.security", "one")}
	st.horizon, st.xmax = 110, 110
	st.mu.Unlock()
	if _, err := f.svc.ForwardLogs(f.ctx); err == nil {
		t.Fatal("no error with the collector gone")
	}
	s, _ := f.svc.Get(f.ctx, Owner{}, d.ID)
	if s.Status.FailingSince == nil || s.Status.LastError == "" || len(n.raised) != 0 {
		t.Fatalf("first failure: %+v raised %v", s.Status, n.raised)
	}
	clock = clock.Add(16 * time.Minute)
	_, _ = f.svc.ForwardLogs(f.ctx)
	if len(n.raised) != 1 || n.raised[0] != "syslog_destination_failing:"+d.ID.String() {
		t.Fatalf("after 16 minutes: %v", n.raised)
	}
	_, _ = f.svc.ForwardLogs(f.ctx)
	if len(n.raised) != 1 {
		t.Fatalf("raised again: %v", n.raised)
	}
	// It comes back: the same port, a new collector.
	col2, err := listenTCP(t, port)
	if err != nil {
		t.Fatal(err)
	}
	if cnt, err := f.svc.ForwardLogs(f.ctx); cnt != 1 || err != nil {
		t.Fatalf("recovered round: %d %v", cnt, err)
	}
	col2.next(t)
	if len(n.resolved) != 1 {
		t.Fatalf("resolved %v", n.resolved)
	}
	var failing, recovered int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_ = tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE action = 'logs.forwarding_failing'`).Scan(&failing)
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE action = 'logs.forwarding_recovered'`).Scan(&recovered)
	})
	if failing != 1 || recovered != 1 {
		t.Fatalf("audit events: %d failing, %d recovered", failing, recovered)
	}
	// The recent deliveries: the failure once (it repeated
	// three times), then the delivery that recovered, newest first.
	got, err := f.svc.Deliveries(f.ctx, Owner{}, d.ID)
	if err != nil || len(got) < 2 || !got[0].OK || got[0].Events != 1 || got[0].Kind != "logs" || got[1].OK || got[1].Message == "" || (len(got) > 2 && !got[2].OK) {
		t.Fatalf("deliveries %+v %v", got, err)
	}
	if _, err := f.svc.Deliveries(f.ctx, Owner{Organization: uuid.New()}, d.ID); err == nil {
		t.Fatal("another owner read the deliveries")
	}
}

// Run backs off when only the device logs fail to be delivered, and stops
// when its context ends.
func TestRunBacksOffWhenOnlyTheLogsFail(t *testing.T) {
	f := newFixture(t)
	st, _, org, site, dev, _ := f.logsFixture()
	col := newCollector(t, TCP, nil)
	d, err := f.svc.Create(f.ctx, f.admin, Owner{}, Input{Name: "SIEM", Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, CarriesLogs: true})
	if err != nil {
		t.Fatal(err)
	}
	if n, err := f.svc.ForwardLogs(f.ctx); n != 0 || err != nil {
		t.Fatalf("first round: %d %v", n, err)
	}
	col.close()
	st.mu.Lock()
	st.blocks = []logstore.ForwardBlock{block(t, org, site, dev, 105, 1, "windows.security", "one")}
	st.horizon, st.xmax = 110, 110
	st.mu.Unlock()
	ctx, cancel := context.WithCancel(f.ctx)
	done := make(chan struct{})
	go func() { f.svc.Run(ctx); close(done) }()
	deadline := time.Now().Add(10 * time.Second)
	for {
		if s, _ := f.svc.Get(f.ctx, Owner{}, d.ID); s.Status.LastError != "" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the failing round was never recorded")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("Run did not stop")
	}
}

// A collector that hangs up on a block's messages leaves the position where
// it was, and the block is delivered whole on the retry.
func TestALogCollectorThatHangsUpGetsTheBlockAgain(t *testing.T) {
	f := newFixture(t)
	st, _, org, site, dev, _ := f.logsFixture()
	col := newRelpCollector(t, nil)
	d, err := f.svc.Create(f.ctx, f.admin, Owner{}, Input{Name: "SIEM", Enabled: true, Transport: RELP, Host: "127.0.0.1", Port: col.port(), CarriesLogs: true})
	if err != nil {
		t.Fatal(err)
	}
	if n, err := f.svc.ForwardLogs(f.ctx); n != 0 || err != nil {
		t.Fatalf("first round: %d %v", n, err)
	}
	st.mu.Lock()
	st.blocks = []logstore.ForwardBlock{block(t, org, site, dev, 105, 1, "windows.security", "one")}
	st.horizon, st.xmax = 110, 110
	st.mu.Unlock()
	col.hangUp.Store(1)
	if _, err := f.svc.ForwardLogs(f.ctx); err == nil {
		t.Fatal("no error with a collector that hung up")
	}
	if s, _ := f.svc.Get(f.ctx, Owner{}, d.ID); s.Status.LastError == "" {
		t.Fatalf("status %+v", s.Status)
	}
	if n, err := f.svc.ForwardLogs(f.ctx); n != 1 || err != nil {
		t.Fatalf("the retry: %d %v", n, err)
	}
	// With nothing more stored, the position follows the horizon.
	st.mu.Lock()
	st.horizon, st.xmax = 200, 200
	st.mu.Unlock()
	if n, err := f.svc.ForwardLogs(f.ctx); n != 0 || err != nil {
		t.Fatalf("an empty round: %d %v", n, err)
	}
	var xid int64
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT logs_pos_xid FROM syslog_destinations WHERE id = $1`, d.ID).Scan(&xid)
	}); err != nil || xid != 200 {
		t.Fatalf("position %d: %v", xid, err)
	}
}
