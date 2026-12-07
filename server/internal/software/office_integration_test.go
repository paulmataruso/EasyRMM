//go:build integration

package software

import (
	"context"
	"crypto/rand"
	"errors"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Office entries and policies (ADR-0105 D9): the constraint, two entries of one
// product under different names, the unattended rule, a policy that makes an
// Office job from a saved choice, and the blocked-not-retried rule.
func TestOfficeCatalogAndPolicies(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	exec := func(sql string, args ...any) (id uuid.UUID) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&id) }); err != nil {
			t.Fatal(err)
		}
		return id
	}
	run := func(sql string, args ...any) error {
		return db.InTx(ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(ctx, sql, args...); return err })
	}
	acme := exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	globex := exec(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	hq := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, acme)
	win := func(name string) uuid.UUID {
		key := make([]byte, 32)
		_, _ = rand.Read(key)
		id := exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, $3, $3, 'windows', $4, now(), now()) RETURNING id`, acme, hq, name, key)
		exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), '{}') RETURNING device_id`, id)
		return id
	}
	bare, has, stuck := win("bare"), win("has-office"), win("stuck")
	exec(`INSERT INTO device_software (device_id, name, version) VALUES ($1, 'Microsoft Office LTSC Professional Plus 2024 - en-us', '16.0') RETURNING device_id`, has)

	userID := exec(`INSERT INTO users (email, display_name) VALUES ('admin@acme.test', 'Admin') RETURNING id`)
	p, _ := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: acme}})
	c := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: userID, Label: "admin"})
	fj := &fakeJobs{}
	s := New(db, audit.New(db, nil), fj)

	req := func(mut func(*office.Request)) *office.Request {
		r := &office.Request{Products: []string{"ProPlus2024Volume"}, Languages: []string{"en-us"}, Edition: "64",
			Activation: office.Activation{Mode: office.ModeKMS, KMSHost: "kms.acme.test"}, AcceptEULA: true}
		if mut != nil {
			mut(r)
		}
		return r
	}
	entry := func(name string, r *office.Request) EntryInput {
		return EntryInput{OrganizationID: acme, Name: name, Identifier: name, Source: SourceOffice, Office: r}
	}

	// Unattended rule on save, and nothing is stored when it fails.
	for _, bad := range []*office.Request{
		req(func(r *office.Request) { r.CloseApps = true }),
		req(func(r *office.Request) { r.RemoveOld = office.RemoveC2R }),
	} {
		if _, err := s.CreateEntry(ctx, c, entry("Bad", bad)); !errors.Is(err, apperr.ErrInvalid) {
			t.Fatalf("data-losing choice saved: %v", err)
		}
	}
	if l, _ := s.ListEntries(ctx, c, uuid.Nil); len(l) != 0 {
		t.Fatalf("a refused entry was stored: %d", len(l))
	}

	// The same product under two names; the same name twice is a duplicate.
	a, err := s.CreateEntry(ctx, c, entry("Office LTSC 2024 Pro Plus (64-bit)", req(nil)))
	if err != nil || a.OfficeConfig == nil || a.OfficeConfig.Activation.KMSHost != "kms.acme.test" || a.OfficeConfig.RemoveOld != office.RemoveNone {
		t.Fatalf("create: %v %+v", err, a)
	}
	if _, err := s.CreateEntry(ctx, c, entry("Office LTSC 2024 Pro Plus (German)", req(func(r *office.Request) { r.Languages = []string{"de-de"} }))); err != nil {
		t.Fatalf("second name: %v", err)
	}
	if _, err := s.CreateEntry(ctx, c, entry("office ltsc 2024 pro plus (64-bit)", req(nil))); err == nil {
		t.Error("same name (any case) accepted twice")
	}

	// Another organization may use the same name; its entry is isolated.
	other := entry("Office LTSC 2024 Pro Plus (64-bit)", req(nil))
	other.OrganizationID = globex
	if _, err := s.CreateEntry(ctx, c, other); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("other organization: %v", err)
	}

	// The constraint: office_config exactly when source is office.
	if err := run(`INSERT INTO software_catalog (organization_id, name, identifier, source) VALUES ($1, 'x', 'x', 'office')`, acme); err == nil {
		t.Error("office entry without a config accepted")
	}
	if err := run(`INSERT INTO software_catalog (organization_id, name, identifier, source, office_config) VALUES ($1, 'x', 'x', 'winget', '{}')`, acme); err == nil {
		t.Error("config on a winget entry accepted")
	}

	// Editing keeps the rule and can change the choices.
	ed, err := s.UpdateEntry(ctx, c, a.ID, entry("Office LTSC 2024 Pro Plus (64-bit)", req(func(r *office.Request) { r.ExcludeApps = []string{"OneNote"} })))
	if err != nil || len(ed.OfficeConfig.ExcludeApps) != 1 {
		t.Fatalf("update: %v %+v", err, ed)
	}
	if _, err := s.UpdateEntry(ctx, c, a.ID, entry("Office LTSC 2024 Pro Plus (64-bit)", req(func(r *office.Request) { r.CloseApps = true }))); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("update to a data-losing choice: %v", err)
	}
	// Turning an entry into a winget one clears the config.
	w, err := s.CreateEntry(ctx, c, entry("Temp (x)", req(nil)))
	if err != nil {
		t.Fatal(err)
	}
	if w, err = s.UpdateEntry(ctx, c, w.ID, EntryInput{Name: "7zip", Identifier: "7zip", Source: SourceChoco}); err != nil || w.OfficeConfig != nil {
		t.Fatalf("to choco: %v %+v", err, w)
	}

	// A policy makes one Office job for the computers that lack it, from the
	// saved choice, unattended, with the entry as its savedFrom.
	pol, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: a.ID, Scope: ScopeOrg, Action: ActionInstall})
	if err != nil {
		t.Fatal(err)
	}
	res, err := s.ApplyPolicy(ctx, c, pol.ID)
	if err != nil {
		t.Fatal(err)
	}
	if res.Devices != 3-1 || res.Compliant != 1 || len(fj.got) != 1 || len(fj.got[0].DeviceIDs) != 2 {
		t.Fatalf("apply: %+v %+v", res, fj.got)
	}
	got := fj.got[0]
	if got.Manager != jobs.ManagerOffice || got.Action != "install" || !got.Unattended || got.Office == nil ||
		got.Office.Activation.SavedFrom != a.ID.String() || got.Office.CloseApps || got.Office.RemoveOld == office.RemoveBoth {
		t.Fatalf("job: %+v %+v", got, got.Office)
	}
	_ = bare

	// A refused (exit 2) run is blocked, not retried, until the device reports
	// again; a run that succeeded or another entry's does not block.
	job := exec(`INSERT INTO jobs (id, script_name, shell, body, body_sha256, timeout_seconds, expires_at, kind, software)
		VALUES (gen_random_uuid(), 'Install Office', 'powershell', 'x', decode(repeat('00', 32), 'hex'), 60, now() + interval '1 day', 'software',
		jsonb_build_object('manager', 'office', 'action', 'install', 'office', jsonb_build_object('activation', jsonb_build_object('savedFrom', $1::text)))) RETURNING id`, a.ID.String())
	exec(`INSERT INTO job_runs (job_id, organization_id, site_id, device_id, status, expires_at, finished_at, exit_code)
		VALUES ($1, $2, $3, $4, 'failed', now() + interval '1 day', now(), 2) RETURNING id`, job, acme, hq, stuck)
	fj.got = nil
	if res, err = s.ApplyPolicy(ctx, c, pol.ID); err != nil || res.Blocked != 1 || res.Devices != 1 || len(fj.got) != 1 || len(fj.got[0].DeviceIDs) != 1 {
		t.Fatalf("blocked apply: %v %+v %+v", err, res, fj.got)
	}
	dp, err := s.DevicePolicies(ctx, c, stuck)
	if err != nil || len(dp) != 1 || dp[0].Status != StatusBlocked || dp[0].Note == "" {
		t.Fatalf("device policy: %v %+v", err, dp)
	}
	if dp, _ = s.DevicePolicies(ctx, c, has); len(dp) != 1 || dp[0].Status != StatusCompliant {
		t.Errorf("device with Office: %+v", dp)
	}
	// New inventory lifts the block.
	if err := run(`UPDATE device_inventory SET received_at = now() + interval '1 minute' WHERE device_id = $1`, stuck); err != nil {
		t.Fatal(err)
	}
	fj.got = nil
	if res, err = s.ApplyPolicy(ctx, c, pol.ID); err != nil || res.Blocked != 0 || res.Devices != 2 {
		t.Fatalf("unblocked apply: %v %+v", err, res)
	}

	// A remove policy asks for an uninstall of the computers that have it.
	rm, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: a.ID, Scope: ScopeOrg, Action: ActionRemove})
	if err != nil {
		t.Fatal(err)
	}
	fj.got = nil
	if res, err = s.ApplyPolicy(ctx, c, rm.ID); err != nil || res.Devices != 1 || fj.got[0].Action != "uninstall" || fj.got[0].DeviceIDs[0] != has {
		t.Fatalf("remove apply: %v %+v %+v", err, res, fj.got)
	}
}
