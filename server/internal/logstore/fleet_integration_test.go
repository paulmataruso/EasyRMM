//go:build integration

package logstore_test

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// fleetFx has devices in two organizations, each with events.
type fleetFx struct {
	*fx
	other   logstore.Device // a device of Globex
	branch  logstore.Device // a second site of Acme
	siteDev logstore.Device // a device of Acme's HQ
}

func newFleetFx(t *testing.T) *fleetFx {
	t.Helper()
	f := newFx(t)
	f.svc.WithAudit(audit.New(f.main, nil))
	ff := &fleetFx{fx: f}
	ff.other = logstore.Device{ID: f.device(f.glob, f.plt, "gx1"), Organization: f.glob, Site: f.plt}
	branchSite := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	ff.branch = logstore.Device{ID: f.device(f.acme, branchSite, "pc-branch"), Organization: f.acme, Site: branchSite}

	sec := func(at time.Duration, id, msg string, fields map[string]string, secret string) logblock.Event {
		e := logblock.Event{Time: t0.Add(at), Level: "info", ID: id, Message: msg, Fields: fields}
		if secret != "" {
			e.Sensitive = map[string]string{"CommandLine": secret}
		}
		return e
	}
	f.ingest(f.device1(), batch(1,
		sealed(t, "windows.security",
			sec(0, "4624", "Sign-in by alice", map[string]string{"TargetUserName": "alice", "IpAddress": "10.0.0.5"}, ""),
			sec(time.Minute, "4625", "Failed sign-in by bob", map[string]string{"TargetUserName": "bob", "IpAddress": "203.0.113.9"}, ""),
			sec(2*time.Minute, "4688", "Process started", map[string]string{"NewProcessName": `C:\Windows\System32\cmd.exe`}, "cmd /c secret-flag"),
		),
		sealed(t, "windows.system", logblock.Event{Time: t0.Add(3 * time.Minute), Level: "error", ID: "7000", Message: "A service failed to start", Fields: map[string]string{"ServiceName": "Spooler"}}),
	))
	f.ingest(ff.other, batch(1, sealed(t, "windows.security",
		sec(0, "4624", "Sign-in by carol", map[string]string{"TargetUserName": "carol", "IpAddress": "198.51.100.7"}, ""))))
	f.ingest(ff.branch, batch(1, sealed(t, "windows.security",
		sec(0, "4624", "Sign-in by dave", map[string]string{"TargetUserName": "dave"}, ""))))
	return ff
}

// mainCount counts rows of the main database.
func (f *fleetFx) mainCount(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.main.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fleetFx) search(c access.Caller, q logstore.FleetQuery) *logstore.SearchView {
	f.t.Helper()
	if q.Since.IsZero() {
		q.Since, q.Until = t0.Add(-time.Hour), t0.Add(time.Hour)
	}
	v, err := f.svc.Start(f.ctx, c, q)
	if err != nil {
		f.t.Fatal(err)
	}
	if v.Status != logstore.SearchDone {
		f.t.Fatalf("%s: %s", v.Status, v.Error)
	}
	return v
}

func messages(v *logstore.SearchView) string {
	var m []string
	for _, e := range v.Items {
		m = append(m, e.Message)
	}
	return strings.Join(m, " | ")
}

func TestFleetSearchFindsOnlyWhatTheCallerMaySee(t *testing.T) {
	f := newFleetFx(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	acme := f.user("acme@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	hq := f.user("hq@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})

	all := f.search(super, logstore.FleetQuery{Codes: []string{"4624"}})
	if all.Total != 3 || !strings.Contains(messages(all), "carol") || !strings.Contains(messages(all), "dave") {
		t.Fatalf("super administrator: %s", messages(all))
	}
	if got := f.search(acme, logstore.FleetQuery{Codes: []string{"4624"}}); got.Total != 2 || strings.Contains(messages(got), "carol") {
		t.Fatalf("organization administrator: %s", messages(got))
	}
	if got := f.search(hq, logstore.FleetQuery{Codes: []string{"4624"}}); got.Total != 1 || !strings.Contains(messages(got), "alice") {
		t.Fatalf("site technician: %s", messages(got))
	}
	// A filter never reaches past what the caller may see.
	if got := f.search(acme, logstore.FleetQuery{Orgs: []uuid.UUID{f.glob}}); got.Total != 0 {
		t.Fatalf("another organization by filter: %s", messages(got))
	}
	// The events say where they came from, by name.
	for _, e := range all.Items {
		if e.DeviceName == "" || e.OrgName == "" || e.SiteName == "" {
			t.Fatalf("an event without names: %+v", e)
		}
	}
	// Someone with no log permission anywhere cannot search.
	nobody := f.user("nobody@example.com")
	if _, err := f.svc.Start(f.ctx, nobody, logstore.FleetQuery{}); err == nil {
		t.Fatal("a person without log.view searched")
	}
}

func TestFleetSearchFilters(t *testing.T) {
	f := newFleetFx(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	for name, tc := range map[string]struct {
		q    logstore.FleetQuery
		want int
	}{
		"codes":          {logstore.FleetQuery{Codes: []string{"4625", "7000"}}, 2},
		"level":          {logstore.FleetQuery{Levels: []string{"error"}}, 1},
		"source":         {logstore.FleetQuery{Sources: []string{"windows.system"}}, 1},
		"user":           {logstore.FleetQuery{User: "ALI"}, 1},
		"address":        {logstore.FleetQuery{Address: "203.0.113."}, 1},
		"process":        {logstore.FleetQuery{Process: "cmd.exe"}, 1},
		"service":        {logstore.FleetQuery{Service: "spool"}, 1},
		"text":           {logstore.FleetQuery{Text: "failed sign-in"}, 1},
		"one device":     {logstore.FleetQuery{Devices: []uuid.UUID{f.other.ID}}, 1},
		"one site":       {logstore.FleetQuery{Sites: []uuid.UUID{f.branch.Site}}, 1},
		"one org":        {logstore.FleetQuery{Orgs: []uuid.UUID{f.glob}}, 1},
		"nothing":        {logstore.FleetQuery{Text: "no such thing"}, 0},
		"a user, a code": {logstore.FleetQuery{User: "alice", Codes: []string{"4625"}}, 0},
	} {
		if got := f.search(super, tc.q); got.Total != tc.want {
			t.Errorf("%s: %d events, want %d (%s)", name, got.Total, tc.want, messages(got))
		}
	}
	// Newest first, and a limit says there is more.
	got := f.search(super, logstore.FleetQuery{Limit: 2})
	if got.Total != 2 || !got.More || got.Items[0].Time.Before(got.Items[1].Time) {
		t.Fatalf("limit: %+v", got)
	}
	// A range outside the events finds none; bad input is refused.
	if got := f.search(super, logstore.FleetQuery{Since: t0.Add(5 * time.Hour), Until: t0.Add(6 * time.Hour)}); got.Total != 0 {
		t.Fatalf("range: %d", got.Total)
	}
	for name, q := range map[string]logstore.FleetQuery{
		"a level":  {Levels: []string{"loud"}},
		"a source": {Sources: []string{"NOT A SOURCE"}},
		"a range":  {Since: t0, Until: t0.Add(-time.Hour)},
		"a limit":  {Limit: logstore.MaxFleetLimit + 1},
	} {
		if _, err := f.svc.Start(f.ctx, super, q); !isInvalid(err) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func isInvalid(err error) bool {
	e, ok := apperr.As(err)
	return ok && e.Kind == apperr.KindInvalid
}

func TestFleetSearchHidesCommandLinesFromWhoMayNotSeeThem(t *testing.T) {
	f := newFleetFx(t)
	acme := f.user("acme@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	hq := f.user("hq@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	if got := f.search(acme, logstore.FleetQuery{Text: "secret-flag"}); got.Total != 1 || got.Items[0].Sensitive["CommandLine"] == "" {
		t.Fatalf("one who may see command lines: %+v", got)
	}
	// Another cannot see them, and cannot find an event by them either.
	if got := f.search(hq, logstore.FleetQuery{Text: "secret-flag"}); got.Total != 0 {
		t.Fatalf("a search probed a command line: %s", messages(got))
	}
	for _, e := range f.search(hq, logstore.FleetQuery{Codes: []string{"4688"}}).Items {
		if len(e.Sensitive) != 0 {
			t.Fatalf("command line shown: %+v", e)
		}
	}
}

func TestFleetSearchesAreAuditedPerOrganizationAndKeptForTheirOwner(t *testing.T) {
	f := newFleetFx(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	other := f.user("other@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	v := f.search(super, logstore.FleetQuery{Codes: []string{"4624"}, Text: "sign-in"})
	// One record under each organization the events came from, and not the text.
	if n := f.mainCount(`SELECT count(*) FROM audit_log WHERE action = 'log.search' AND organization_id = $1`, f.acme); n != 1 {
		t.Fatalf("acme: %d records", n)
	}
	if n := f.mainCount(`SELECT count(*) FROM audit_log WHERE action = 'log.search' AND organization_id = $1`, f.glob); n != 1 {
		t.Fatalf("globex: %d records", n)
	}
	if n := f.mainCount(`SELECT count(*) FROM audit_log WHERE action = 'log.search' AND details::text LIKE '%sign-in%'`); n != 0 {
		t.Fatalf("the audit log holds the searched text: %d", n)
	}
	// Kept for its owner only, paged.
	if got, err := f.svc.Get(f.ctx, super, v.ID, 1, 1); err != nil || len(got.Items) != 1 || got.Total != 3 {
		t.Fatalf("%v %+v", err, got)
	}
	if _, err := f.svc.Get(f.ctx, other, v.ID, 0, 10); err == nil {
		t.Fatal("another person read a search")
	}
	list, err := f.svc.List(f.ctx, super)
	if err != nil || len(list) != 1 || len(list[0].Items) != 0 {
		t.Fatalf("%v %+v", err, list)
	}
	if err := f.svc.Cancel(super, v.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Get(f.ctx, super, v.ID, 0, 10); err == nil {
		t.Fatal("a deleted search is still there")
	}

	// An export is audited too, and gives only what the caller may see.
	kept := f.search(super, logstore.FleetQuery{Codes: []string{"4624"}})
	var got []logstore.ViewEvent
	if err := f.svc.Export(f.ctx, super, kept.ID, func(evs []logstore.ViewEvent, sensitive bool) error {
		got = evs
		if !sensitive {
			return fmt.Errorf("a super administrator may see command lines")
		}
		return nil
	}); err != nil || len(got) != 3 {
		t.Fatalf("%v %d", err, len(got))
	}
	if n := f.mainCount(`SELECT count(*) FROM audit_log WHERE action = 'log.export'`); n != 2 {
		t.Fatalf("%d export records", n)
	}
}

func TestFleetSearchStopsWithItsContext(t *testing.T) {
	f := newFleetFx(t)
	ctx, cancel := context.WithCancel(f.ctx)
	cancel()
	res, err := f.store.Fleet(ctx, database.System, logstore.NewPool(1, 1<<20), logstore.FleetQuery{Since: t0.Add(-time.Hour), Until: t0.Add(time.Hour), Limit: 10},
		logstore.Reach{Sites: []uuid.UUID{f.hq}}, nil)
	if err == nil || res == nil {
		t.Fatalf("a search of a canceled request went on: %v", err)
	}
}

func TestFleetSearchNamesTheCauseOfWhatEasyRMMChanged(t *testing.T) {
	f := newFleetFx(t)
	super := f.user("super-cause@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	// Two audit policy changes; the evaluator explained the first.
	f.ingest(f.device1(), batch(3, sealed(t, "windows.security",
		logblock.Event{Time: t0.Add(10 * time.Minute), Level: "info", ID: "4719", Message: "Audit policy changed by EasyRMM"},
		logblock.Event{Time: t0.Add(40 * time.Minute), Level: "info", ID: "4719", Message: "Audit policy changed by someone"})))
	pending, err := f.store.PendingDetections(f.ctx, 100)
	if err != nil {
		t.Fatal(err)
	}
	var first []int64
	for _, d := range pending {
		if d.Kind == "audit_policy_changed" && d.OccurredAt.Equal(t0.Add(10*time.Minute)) {
			first = append(first, d.ID)
		}
	}
	if len(first) != 1 {
		t.Fatalf("%+v", pending)
	}
	if err := f.store.Explain(f.ctx, first, "Configure logging changed the audit policy"); err != nil {
		t.Fatal(err)
	}
	got := f.search(super, logstore.FleetQuery{Codes: []string{"4719"}})
	if len(got.Items) != 2 {
		t.Fatalf("%s", messages(got))
	}
	// Newest first: the one nobody explained has no cause.
	if got.Items[0].Cause != "" || got.Items[1].Cause != "Configure logging changed the audit policy" {
		t.Fatalf("causes %q and %q", got.Items[0].Cause, got.Items[1].Cause)
	}
}
