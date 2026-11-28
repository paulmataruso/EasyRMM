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
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fakeJobs struct{ got []jobs.SoftwareInput }

func (f *fakeJobs) CreateSoftwareJob(_ context.Context, _ access.Caller, in jobs.SoftwareInput) (*jobs.Job, error) {
	f.got = append(f.got, in)
	return &jobs.Job{ID: uuid.New()}, nil
}

func TestCatalogAndPolicies(t *testing.T) {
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
	acme := exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	globex := exec(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	hq := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, acme)
	grp := exec(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Servers') RETURNING id`, acme, hq)
	device := func(name, platform string, group *uuid.UUID) uuid.UUID {
		key := make([]byte, 32)
		_, _ = rand.Read(key)
		return exec(`INSERT INTO devices (organization_id, site_id, device_group_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, $3, $4, $4, $5, $6, now(), now()) RETURNING id`, acme, hq, group, name, platform, key)
	}
	has := device("has-jq", "linux", &grp)
	lacks := device("lacks-jq", "linux", nil)
	win := device("win", "windows", nil)
	for _, d := range []uuid.UUID{has, lacks} {
		exec(`INSERT INTO device_inventory (device_id, hash, data, package_manager) VALUES ($1, repeat('a', 64), '{}', 'dpkg') RETURNING device_id`, d)
	}
	exec(`INSERT INTO device_software (device_id, name, version) VALUES ($1, 'jq', '1.6') RETURNING device_id`, has)
	_ = win

	userID := exec(`INSERT INTO users (email, display_name) VALUES ('admin@acme.test', 'Admin') RETURNING id`)
	p, _ := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: acme}})
	c := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: userID, Label: "admin"})
	viewer := exec(`INSERT INTO users (email, display_name) VALUES ('v@acme.test', 'V') RETURNING id`)
	vp, _ := rbac.NewPrincipal(viewer, []rbac.Assignment{{Role: rbac.RoleReadOnly, OrganizationID: acme}})
	vc := access.User(vp, auth.DataScope(vp), audit.Actor{Type: audit.ActorUser, ID: viewer, Label: "viewer"})

	fj := &fakeJobs{}
	s := New(db, audit.New(db, nil), fj)

	in := EntryInput{OrganizationID: acme, Name: "jq", Identifier: "jq", Source: SourceApt}
	if _, err := s.CreateEntry(ctx, vc, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("viewer create: %v", err)
	}
	other := in
	other.OrganizationID = globex
	if _, err := s.CreateEntry(ctx, c, other); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("other organization: %v", err)
	}
	e, err := s.CreateEntry(ctx, c, in)
	if err != nil || !e.Enabled {
		t.Fatalf("create: %v %+v", err, e)
	}
	if _, err := s.CreateEntry(ctx, c, in); err == nil {
		t.Error("duplicate entry accepted")
	}
	if l, _ := s.ListEntries(ctx, vc, uuid.Nil); len(l) != 0 {
		t.Errorf("viewer lists %d", len(l))
	}
	e, err = s.UpdateEntry(ctx, c, e.ID, EntryInput{Name: "jq tool", Identifier: "jq", Source: SourceApt, Notes: "n"})
	if err != nil || e.Name != "jq tool" {
		t.Fatalf("update: %v", err)
	}

	pol, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: e.ID, Scope: ScopeOrg, Action: ActionInstall})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: e.ID, Scope: ScopeOrg, Action: ActionInstall}); err == nil {
		t.Error("duplicate policy accepted")
	}
	if _, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: e.ID, Scope: ScopeSite, SiteID: &globex, Action: ActionInstall}); err == nil {
		t.Error("site of another organization accepted")
	}

	res, err := s.ApplyPolicy(ctx, c, pol.ID)
	if err != nil {
		t.Fatal(err)
	}
	if res.Devices != 1 || res.Compliant != 1 || len(fj.got) != 1 || len(fj.got[0].DeviceIDs) != 1 || fj.got[0].DeviceIDs[0] != lacks ||
		fj.got[0].Action != jobs.ActionInstall || fj.got[0].Manager != jobs.ManagerSystem {
		t.Fatalf("apply: %+v %+v", res, fj.got)
	}
	if got, _ := s.GetPolicy(ctx, c, pol.ID); got.LastAppliedAt == nil || *got.LastAppliedDevices != 1 {
		t.Errorf("last applied not recorded: %+v", got)
	}

	// A group policy to remove jq reaches only the group's device.
	rm, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: e.ID, Scope: ScopeGroup, SiteID: &hq, GroupID: &grp, Action: ActionRemove})
	if err != nil {
		t.Fatal(err)
	}
	fj.got = nil
	if res, err = s.ApplyPolicy(ctx, c, rm.ID); err != nil || res.Devices != 1 || fj.got[0].DeviceIDs[0] != has || fj.got[0].Action != jobs.ActionUninstall {
		t.Fatalf("group apply: %v %+v %+v", err, res, fj.got)
	}

	dp, err := s.DevicePolicies(ctx, c, has)
	if err != nil || len(dp) != 2 {
		t.Fatalf("device policies: %v %+v", err, dp)
	}
	if dp, _ = s.DevicePolicies(ctx, c, win); len(dp) != 0 {
		t.Errorf("windows device matches apt policies: %+v", dp)
	}

	off := false
	if _, err := s.UpdatePolicy(ctx, c, rm.ID, PolicyInput{CatalogEntryID: e.ID, Scope: ScopeOrg, Action: ActionRemove, Enabled: &off}); err != nil {
		t.Fatal(err)
	}
	if _, err := s.ApplyPolicy(ctx, c, rm.ID); !errors.Is(err, apperr.Conflict("software_policy_disabled", "")) {
		t.Errorf("disabled policy applied: %v", err)
	}
	if err := s.DeleteEntry(ctx, c, e.ID); err != nil {
		t.Fatal(err)
	}
	if l, _ := s.ListPolicies(ctx, c, uuid.Nil); len(l) != 0 {
		t.Errorf("policies survive their entry: %d", len(l))
	}
}
