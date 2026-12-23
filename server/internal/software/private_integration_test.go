//go:build integration

package software

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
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

// TestPrivatePackageLifecycle covers upload, list, download, use in a policy
// and delete (ADR-0092).
func TestPrivatePackageLifecycle(t *testing.T) {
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
	count := func(sql string, args ...any) (n int) {
		t.Helper()
		if err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&n) }); err != nil {
			t.Fatal(err)
		}
		return n
	}
	acme := exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	globex := exec(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	hq := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, acme)
	gsite := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Main') RETURNING id`, globex)
	device := func(org, site uuid.UUID, name, platform string) uuid.UUID {
		key := make([]byte, 32)
		_, _ = rand.Read(key)
		return exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, $3, $3, $4, $5, now(), now()) RETURNING id`, org, site, name, platform, key)
	}
	lnx := device(acme, hq, "lnx", "linux")
	win := device(acme, hq, "win", "windows")
	foreign := device(globex, gsite, "foreign", "linux")

	userID := exec(`INSERT INTO users (email, display_name) VALUES ('admin@acme.test', 'Admin') RETURNING id`)
	p, _ := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: acme}})
	admin := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: userID, Label: "admin"})
	viewerID := exec(`INSERT INTO users (email, display_name) VALUES ('v@acme.test', 'V') RETURNING id`)
	vp, _ := rbac.NewPrincipal(viewerID, []rbac.Assignment{{Role: rbac.RoleReadOnly, OrganizationID: acme}})
	viewer := access.User(vp, auth.DataScope(vp), audit.Actor{Type: audit.ActorUser, ID: viewerID, Label: "viewer"})

	fj := &fakeJobs{}
	s := New(db, audit.New(db, nil), fj)
	dir := t.TempDir()
	s.UsePackages(dir)

	deb := append([]byte("!<arch>\n"), bytes.Repeat([]byte("acme-agent"), 500)...)
	sum := sha256.Sum256(deb)
	wantSum := hex.EncodeToString(sum[:])
	meta := PackageMeta{Filename: "acme-agent_1.0_amd64.deb", Name: "Acme Agent", Identifier: "acme-agent", Version: "1.0", SHA256: wantSum}

	// Who may upload, and what.
	if _, err := s.UploadPackage(ctx, viewer, acme, bytes.NewReader(deb), meta); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("viewer upload: %v", err)
	}
	if _, err := s.UploadPackage(ctx, admin, globex, bytes.NewReader(deb), meta); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("upload to another organization: %v", err)
	}
	bad := meta
	bad.SHA256 = strings.Repeat("0", 64)
	if _, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(deb), bad); err == nil {
		t.Error("an upload that does not match its SHA-256 was accepted")
	}
	if _, err := s.UploadPackage(ctx, admin, acme, strings.NewReader("#!/bin/sh\nrm -rf /"), meta); err == nil {
		t.Error("a script uploaded as a .deb was accepted")
	}
	if _, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(deb), PackageMeta{Filename: "a.zip", Name: "n", Identifier: "n"}); err == nil {
		t.Error("a .zip was accepted")
	}
	if n := count(`SELECT count(*) FROM software_catalog`); n != 0 {
		t.Fatalf("refused uploads left %d entries", n)
	}

	e, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(deb), meta)
	if err != nil {
		t.Fatal(err)
	}
	if e.Source != SourcePrivate || e.SHA256 != wantSum || e.FileSize != int64(len(deb)) || e.InstallerType != "deb" ||
		e.VersionConstraint != "1.0" || !e.Enabled || e.OrganizationID != acme {
		t.Fatalf("entry %+v", e)
	}
	onDisk := filepath.Join(dir, "blobs", wantSum[:2], wantSum)
	if got, err := os.ReadFile(onDisk); err != nil || !bytes.Equal(got, deb) {
		t.Fatalf("stored file: %v", err)
	}
	if st, _ := os.Stat(onDisk); st.Mode().Perm() != 0o600 {
		t.Errorf("file mode %v", st.Mode().Perm())
	}
	if n := count(`SELECT count(*) FROM audit_log WHERE action = 'software.package.upload' AND details->>'sha256' = $1`, wantSum); n != 1 {
		t.Errorf("%d upload audit rows", n)
	}

	// The same program twice is a conflict and leaves no file behind.
	if _, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(deb), meta); !errors.Is(err, apperr.Conflict("software_duplicate", "")) {
		t.Errorf("duplicate upload: %v", err)
	}
	if ents, _ := os.ReadDir(filepath.Join(dir, "incoming")); len(ents) != 0 {
		t.Errorf("%d temporary files left after a duplicate", len(ents))
	}
	if _, err := os.Stat(onDisk); err != nil {
		t.Fatalf("a refused duplicate removed the stored file: %v", err)
	}

	// It is listed with the catalog, to those who manage software only.
	if l, _ := s.ListEntries(ctx, admin, acme); len(l) != 1 || l[0].Source != SourcePrivate {
		t.Errorf("list %+v", l)
	}
	if l, _ := s.ListEntries(ctx, viewer, uuid.Nil); len(l) != 0 {
		t.Errorf("viewer lists %d", len(l))
	}
	if _, err := s.CreateEntry(ctx, admin, EntryInput{OrganizationID: acme, Name: "x", Identifier: "x", Source: SourcePrivate}); err == nil {
		t.Error("a private entry without a file was created")
	}
	if got, err := s.UpdateEntry(ctx, admin, e.ID, EntryInput{Name: "Acme Agent 2", Identifier: "other", Source: SourceApt, Notes: "n"}); err != nil ||
		got.Source != SourcePrivate || got.Identifier != "acme-agent" || got.SHA256 != wantSum || got.Name != "Acme Agent 2" {
		t.Errorf("update changed what it must not: %+v, %v", got, err)
	}

	// A person downloads it; an agent of the same organization does too.
	pk, err := s.DownloadPackage(ctx, admin, e.ID)
	if err != nil {
		t.Fatal(err)
	}
	_ = pk.Close()
	if _, err := s.DownloadPackage(ctx, viewer, e.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("viewer download: %v", err)
	}
	if _, err := s.ServePackage(ctx, lnx, e.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("served with no job: %v", err)
	}
	job := exec(`INSERT INTO jobs (id, script_name, shell, body, body_sha256, timeout_seconds, expires_at, kind, software, params, params_sha256, requires)
		VALUES (gen_random_uuid(), 'Install acme-agent', 'native', 'software.private', sha256('x'), 60, now() + interval '1 hour', 'software', '{}',
			jsonb_build_object('packageId', $1::text, 'action', 'install'), sha256('y'), '{}') RETURNING id`, e.ID.String())
	for _, d := range []uuid.UUID{lnx, win} {
		exec(`INSERT INTO job_runs (job_id, organization_id, site_id, device_id, status, expires_at)
			VALUES ($1, $2, $3, $4, 'sent', now() + interval '1 hour') RETURNING id`, job, acme, hq, d)
	}
	for _, d := range []uuid.UUID{lnx, win} {
		pk, err := s.ServePackage(ctx, d, e.ID)
		if err != nil {
			t.Fatalf("serve to %s: %v", d, err)
		}
		_ = pk.Close()
	}
	if _, err := s.ServePackage(ctx, foreign, e.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's device: %v", err)
	}
	if _, err := s.ServePackage(ctx, lnx, uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("unknown package: %v", err)
	}
	// A file that changed on disk is not served.
	if err := os.WriteFile(onDisk, []byte("!<arch>\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := s.ServePackage(ctx, lnx, e.ID); !errors.Is(err, apperr.Conflict("package_file_changed", "")) {
		t.Errorf("changed file: %v", err)
	}
	if err := os.WriteFile(onDisk, deb, 0o600); err != nil {
		t.Fatal(err)
	}

	// Used in a policy like any other source: only Linux devices get it, with
	// the file's hash in the action.
	pol, err := s.CreatePolicy(ctx, admin, PolicyInput{CatalogEntryID: e.ID, Scope: ScopeOrg, Action: ActionInstall})
	if err != nil {
		t.Fatal(err)
	}
	res, err := s.ApplyPolicy(ctx, admin, pol.ID)
	if err != nil {
		t.Fatal(err)
	}
	if res.Devices != 1 || len(fj.got) != 1 || len(fj.got[0].DeviceIDs) != 1 || fj.got[0].DeviceIDs[0] != lnx {
		t.Fatalf("apply: %+v %+v", res, fj.got)
	}
	sw := fj.got[0].Software
	if sw.Manager != jobs.ManagerPrivate || sw.Action != jobs.ActionInstall || sw.Package != "acme-agent" || sw.PackageID != e.ID.String() ||
		sw.SHA256 != wantSum || sw.InstallerType != "deb" || sw.Size != int64(len(deb)) {
		t.Errorf("action %+v", sw)
	}
	if dp, err := s.DevicePolicies(ctx, admin, lnx); err != nil || len(dp) != 1 || dp[0].Source != SourcePrivate || dp[0].Status != StatusPending {
		t.Errorf("linux device policies: %+v, %v", dp, err)
	}
	if dp, _ := s.DevicePolicies(ctx, admin, win); len(dp) != 0 {
		t.Errorf("a .deb policy covers a Windows device: %+v", dp)
	}

	// Delete: the entry, its policies and its file go; the audit row stays.
	if err := s.DeletePackage(ctx, viewer, e.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("viewer delete: %v", err)
	}
	apt, err := s.CreateEntry(ctx, admin, EntryInput{OrganizationID: acme, Name: "jq", Identifier: "jq", Source: SourceApt})
	if err != nil {
		t.Fatal(err)
	}
	if err := s.DeletePackage(ctx, admin, apt.ID); err == nil {
		t.Error("DeletePackage removed a public entry")
	}

	// Where it went: the latest job of each device.
	deps, err := s.Deployments(ctx, admin, e.ID)
	if err != nil || len(deps) != 2 || deps[0].DeviceID != lnx || deps[0].Status != DeployPending || deps[0].Action != "install" {
		t.Fatalf("deployments: %+v, %v", deps, err)
	}
	// Deploying: the Windows computer is left out of a .deb, and so is one
	// whose agent has not said it takes native jobs.
	fj.got = nil
	exec(`UPDATE devices SET agent_accepts = '{job.native,job.params}', agent_version = '1', agent_accepts_build = '1' WHERE id = $1 RETURNING id`, lnx)
	out, err := s.Deploy(ctx, admin, e.ID, DeployInput{Action: jobs.ActionInstall, SiteID: &hq})
	if err != nil || out.Devices != 1 || len(out.Skipped) != 1 || out.Skipped[0].DeviceID != win || out.Skipped[0].Reason != SkipPlatform {
		t.Fatalf("deploy: %+v, %v", out, err)
	}
	if len(fj.got) != 1 || fj.got[0].PackageID != e.ID.String() || fj.got[0].DeviceIDs[0] != lnx {
		t.Fatalf("deploy job: %+v", fj.got)
	}
	if _, err := s.Deploy(ctx, viewer, e.ID, DeployInput{Action: jobs.ActionInstall, SiteID: &hq}); err == nil {
		t.Error("a viewer deployed")
	}
	if _, err := s.Deploy(ctx, admin, e.ID, DeployInput{Action: jobs.ActionInstall, DeviceIDs: []uuid.UUID{foreign}}); err == nil {
		t.Error("deployed to another organization's device")
	}
	if _, err := s.Deploy(ctx, admin, e.ID, DeployInput{Action: jobs.ActionInstall}); err == nil {
		t.Error("deployed with no target")
	}

	// The same bytes uploaded by another entry are stored once.
	twinMeta := meta
	twinMeta.Name, twinMeta.Identifier = "Twin", "twin"
	twin, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(deb), twinMeta)
	if err != nil {
		t.Fatal(err)
	}
	if n := count(`SELECT count(DISTINCT file_path) FROM software_catalog WHERE source = 'private'`); n != 1 {
		t.Errorf("%d stored files for one hash", n)
	}

	// Delete is refused while a policy or an unfinished job deploys it.
	err = s.DeletePackage(ctx, admin, e.ID)
	if !errors.Is(err, apperr.Conflict("package_in_use", "")) || !strings.Contains(err.Error(), "1 software policy") || !strings.Contains(err.Error(), "2 installs") {
		t.Fatalf("delete in use: %v", err)
	}
	if err := s.DeletePolicy(ctx, admin, pol.ID); err != nil {
		t.Fatal(err)
	}
	exec(`UPDATE job_runs SET status = 'succeeded', finished_at = now() WHERE job_id = $1 RETURNING id`, job)
	if err := s.DeletePackage(ctx, admin, e.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(onDisk); err != nil {
		t.Errorf("the file another entry names was removed: %v", err)
	}
	if err := s.DeletePackage(ctx, admin, twin.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(onDisk); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the file survived its last entry: %v", err)
	}
	if n := count(`SELECT count(*) FROM audit_log WHERE action = 'software.package.delete'`); n != 2 {
		t.Errorf("%d delete audit rows", n)
	}
	if _, err := s.ServePackage(ctx, lnx, e.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("deleted package: %v", err)
	}

	// Install settings: kept, checked against the type, masked in the audit.
	exe := append([]byte("MZ"), bytes.Repeat([]byte("e"), 100)...)
	xm := PackageMeta{Filename: "s.exe", Name: "S", Identifier: "S", InstallArgs: "/VERYSILENT LICENSEKEY=abc123",
		UninstallRun: `"C:\Program Files\S\un.exe" /S`, DetectKind: "file", DetectValue: `C:\Program Files\S\s.exe`}
	x, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(exe), xm)
	if err != nil {
		t.Fatal(err)
	}
	if x.InstallArgs != xm.InstallArgs || x.UninstallRun != xm.UninstallRun || x.DetectKind != "file" || x.SignerState != SignerUnknown && x.SignerState != SignerUnsigned {
		t.Errorf("entry %+v", x)
	}
	if n := count(`SELECT count(*) FROM audit_log WHERE action = 'software.package.upload' AND details->>'installArgs' LIKE '%abc123%'`); n != 0 {
		t.Error("a licence key is in the audit log")
	}
	bad2 := `C:\x.exe /S`
	if _, err := s.UpdateEntry(ctx, admin, x.ID, EntryInput{Name: "S", Identifier: "S", InstallArgs: new(string), UninstallRun: &bad2, DetectKind: new(string)}); err != nil {
		t.Fatal(err)
	}
	wrong := `un.exe`
	if _, err := s.UpdateEntry(ctx, admin, x.ID, EntryInput{Name: "S", Identifier: "S", UninstallRun: &wrong}); err == nil {
		t.Error("a relative uninstall command was saved")
	}
	if got, err := s.UpdateEntry(ctx, admin, x.ID, EntryInput{Name: "S2", Identifier: "S"}); err != nil || got.UninstallRun != bad2 || got.InstallArgs != "" || got.DetectKind != "" {
		t.Errorf("an update without settings changed them: %+v, %v", got, err)
	}

	// The database refuses a private row without its file, and a public row
	// with one.
	for name, sql := range map[string]string{
		"private without file": `INSERT INTO software_catalog (organization_id, name, identifier, source) VALUES ($1, 'a', 'a', 'private') RETURNING id`,
		"public with file": `INSERT INTO software_catalog (organization_id, name, identifier, source, file_path, file_size, sha256, installer_type)
			VALUES ($1, 'b', 'b', 'apt', 'x', 1, repeat('a', 64), 'deb') RETURNING id`,
		"oversize": `INSERT INTO software_catalog (organization_id, name, identifier, source, file_path, file_size, sha256, installer_type)
			VALUES ($1, 'c', 'c', 'private', 'x', 524288001, repeat('a', 64), 'deb') RETURNING id`,
	} {
		err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			var id uuid.UUID
			return tx.QueryRow(ctx, sql, acme).Scan(&id)
		})
		if err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}
