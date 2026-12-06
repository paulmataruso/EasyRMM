//go:build integration

package auditfwd

import (
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

func TestAStoreThatDroppedUnreceivedBlocksIsAGapOfTheEventsMissed(t *testing.T) {
	f := newFixture(t)
	st, _, org, site, dev, _ := f.logsFixture()
	col := newCollector(t, TCP, nil)
	clock := time.Date(2026, 12, 3, 12, 0, 0, 0, time.UTC)
	f.svc.now = func() time.Time { return clock }
	d, _ := f.svc.Create(f.ctx, f.admin, Owner{}, Input{Name: "SIEM", Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, CarriesLogs: true})
	_, _ = f.svc.ForwardLogs(f.ctx)
	first := block(t, org, site, dev, 105, 1, "windows.security", "delivered")
	st.mu.Lock()
	st.blocks = []logstore.ForwardBlock{first}
	st.horizon, st.xmax = 110, 110
	st.mu.Unlock()
	if n, _ := f.svc.ForwardLogs(f.ctx); n != 1 {
		t.Fatalf("forwarded %d", n)
	}
	col.next(t)
	// The destination goes quiet; the store drops what it had not received and
	// holds a block that started days later.
	later := block(t, org, site, dev, 300, 9, "windows.security", "after the gap")
	// The destination's last send is stamped by the database's clock, so the later block is dated from the real now,
	// never from a fixed day that the calendar can catch up with.
	later.Start = time.Now().Add(72 * time.Hour)
	st.mu.Lock()
	st.blocks = []logstore.ForwardBlock{later}
	st.oldest = &later
	st.horizon, st.xmax, st.eventsIn = 400, 400, 777
	st.mu.Unlock()
	// The first round only learns the position is behind the oldest block.
	if n, _ := f.svc.ForwardLogs(f.ctx); n != 1 {
		t.Fatalf("after the gap: %d", n)
	}
	s, _ := f.svc.Get(f.ctx, Owner{}, d.ID)
	if s.Status.GapEvents != 777 || s.Status.GapAt == nil {
		t.Fatalf("the gap is not shown: %+v", s.Status)
	}
	var n int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE action = 'logs.gap'`).Scan(&n)
	})
	if n != 1 {
		t.Fatalf("logs.gap audited %d times", n)
	}
}

func TestDestinationsOfOneOwnerAreInvisibleToAnother(t *testing.T) {
	f := newFixture(t)
	org := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	other := f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	mine, theirs := Owner{Organization: org}, Owner{Organization: other}
	in := Input{Name: "Own", Enabled: false, Transport: TCP, Host: "10.1.2.3", Port: 514, CarriesAudit: true}
	d, err := f.svc.Create(f.ctx, f.admin, mine, in)
	if err != nil {
		t.Fatal(err)
	}
	// An organization's destination carries its device logs only, of its own organization.
	if d.CarriesAudit || !d.CarriesLogs || len(d.LogOrganizations) != 1 || d.LogOrganizations[0] != org {
		t.Fatalf("created %+v", d)
	}
	if _, err := f.svc.Get(f.ctx, theirs, d.ID); !isNotFound(err) {
		t.Fatalf("another organization read it: %v", err)
	}
	if _, err := f.svc.Get(f.ctx, Owner{}, d.ID); !isNotFound(err) {
		t.Fatalf("the platform's list holds it: %v", err)
	}
	if _, err := f.svc.Update(f.ctx, f.admin, theirs, d.ID, in); !isNotFound(err) {
		t.Fatalf("another organization changed it: %v", err)
	}
	if err := f.svc.Delete(f.ctx, f.admin, theirs, d.ID); !isNotFound(err) {
		t.Fatalf("another organization deleted it: %v", err)
	}
	if _, err := f.svc.Create(f.ctx, f.admin, mine, Input{Name: "Metadata", Transport: TCP, Host: "169.254.169.254", Port: 80}); err == nil {
		t.Fatal("an organization's destination on the metadata address")
	}
	if l, _ := f.svc.List(f.ctx, theirs); len(l) != 0 {
		t.Fatalf("another organization's list: %v", l)
	}
	all, err := f.svc.ListOrganizationOwned(f.ctx)
	if err != nil || len(all) != 1 {
		t.Fatalf("owned by organizations: %v %v", all, err)
	}
	// Approval is a platform decision, and a moved address loses it.
	if _, err := f.svc.Approve(f.ctx, f.admin, uuid.New(), true); !isNotFound(err) {
		t.Fatalf("approving nothing: %v", err)
	}
	a, err := f.svc.Approve(f.ctx, f.admin, d.ID, true)
	if err != nil || !a.PrivateApproved {
		t.Fatalf("approve: %+v %v", a, err)
	}
	// The approval names the address it covers; an address no approval could allow cannot be approved.
	var covered []string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT approved_prefixes FROM syslog_destinations WHERE id = $1`, d.ID).Scan(&covered)
	}); err != nil || len(covered) != 1 || covered[0] != "10.1.2.3" {
		t.Fatalf("approved %v %v", covered, err)
	}
	in.Port = 515
	if u, err := f.svc.Update(f.ctx, f.admin, mine, d.ID, in); err != nil || u.PrivateApproved {
		t.Fatalf("approval kept after the address moved: %+v %v", u, err)
	}
	if err := f.svc.Delete(f.ctx, f.admin, mine, d.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Get(f.ctx, mine, d.ID); !isNotFound(err) {
		t.Fatal("still there after deleting")
	}
}

func TestTheListHasALimitAndNamesAreUnique(t *testing.T) {
	f := newFixture(t)
	in := Input{Name: "n", Transport: UDP, Host: "siem", Port: 514, CarriesAudit: true}
	if _, err := f.svc.Create(f.ctx, f.admin, Owner{}, in); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Create(f.ctx, f.admin, Owner{}, in); err == nil {
		t.Fatal("a name was used twice")
	}
	for i := 1; i < MaxDestinations; i++ {
		in.Name = string(rune('a'+i%26)) + string(rune('a'+i/26)) + "x"
		if _, err := f.svc.Create(f.ctx, f.admin, Owner{}, in); err != nil {
			t.Fatalf("destination %d: %v", i, err)
		}
	}
	in.Name = "one too many"
	if _, err := f.svc.Create(f.ctx, f.admin, Owner{}, in); err == nil {
		t.Fatal("the list took more than its limit")
	}
	// Device log fields are checked.
	g := newFixture(t)
	bad := Input{Name: "b", Transport: TCP, Host: "siem", Port: 514, CarriesLogs: true, LogSources: []string{"Not A Source"}, LogFacility: 3}
	wantFields(t, func() error { _, err := g.svc.Create(g.ctx, g.admin, Owner{}, bad); return err }, "logSources", "logFacility")
}

func isNotFound(err error) bool {
	e, ok := apperr.As(err)
	return ok && e.Kind == apperr.KindNotFound
}

func TestAnApprovalNamesTheAddressesItCoversAndOnlyThoseAreDialled(t *testing.T) {
	f := newFixture(t)
	org := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	mine := Owner{Organization: org}
	d, err := f.svc.Create(f.ctx, f.admin, mine, Input{Name: "Own", Enabled: true, Transport: TCP, Host: "10.1.2.3", Port: 514, CarriesLogs: true})
	if err != nil {
		t.Fatal(err)
	}
	load := func(id uuid.UUID) *row {
		var r *row
		if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
			var err error
			r, err = loadRow(f.ctx, tx, id, false)
			return err
		}); err != nil || r == nil {
			t.Fatal(err)
		}
		return r
	}
	// Before approval nothing private is reachable; after it only the approved address.
	dest, err := f.svc.destinationOf(load(d.ID))
	if err != nil || dest.Strict == nil || len(dest.Strict.Approved) != 0 {
		t.Fatalf("%+v %v", dest.Strict, err)
	}
	if _, err := f.svc.Approve(f.ctx, f.admin, d.ID, true); err != nil {
		t.Fatal(err)
	}
	dest, err = f.svc.destinationOf(load(d.ID))
	if err != nil || dest.Strict == nil || len(dest.Strict.Approved) != 1 || dest.Strict.Approved[0].String() != "10.1.2.3/32" {
		t.Fatalf("%+v %v", dest.Strict, err)
	}
	if err := control(dest.Strict)("tcp", "10.1.2.3:514", nil); err != nil {
		t.Fatalf("the approved address: %v", err)
	}
	if err := control(dest.Strict)("tcp", "10.1.2.4:514", nil); err == nil {
		t.Fatal("a neighbor of the approved address")
	}
	// Withdrawing the approval takes the addresses away.
	if _, err := f.svc.Approve(f.ctx, f.admin, d.ID, false); err != nil {
		t.Fatal(err)
	}
	if dest, _ = f.svc.destinationOf(load(d.ID)); len(dest.Strict.Approved) != 0 {
		t.Fatalf("%+v", dest.Strict.Approved)
	}
	// The platform's own destination has no organization policy.
	p, err := f.svc.Create(f.ctx, f.admin, Owner{}, Input{Name: "Platform", Transport: TCP, Host: "10.9.9.9", Port: 514, CarriesAudit: true})
	if err != nil {
		t.Fatal(err)
	}
	if dest, err = f.svc.destinationOf(load(p.ID)); err != nil || dest.Strict != nil {
		t.Fatalf("%+v %v", dest.Strict, err)
	}
	// A name that resolves to nothing cannot be approved; a name that resolves is approved by its addresses.
	if _, err := resolveApproval("no-such-host.invalid"); err == nil {
		t.Fatal("an unresolvable name was approved")
	}
	if got, err := resolveApproval("localhost"); err != nil || len(got) == 0 {
		t.Fatalf("%v %v", got, err)
	}
	// A name that leads to loopback is stored (names are judged when dialed) but no approval can allow it.
	lo, err := f.svc.Create(f.ctx, f.admin, mine, Input{Name: "Loop", Enabled: true, Transport: TCP, Host: "localhost", Port: 514, CarriesLogs: true})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Approve(f.ctx, f.admin, lo.ID, true); err == nil {
		t.Fatal("a name that leads to loopback was approved")
	}
}
