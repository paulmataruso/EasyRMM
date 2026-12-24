//go:build integration

package docs_test

import (
	"archive/zip"
	"bytes"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func (e *env) device(org, site uuid.UUID, name string) uuid.UUID {
	e.t.Helper()
	var id uuid.UUID
	if err := e.super().QueryRow(e.ctx, `INSERT INTO devices (organization_id, site_id, name, platform, agent_last_seen_at, agent_public_key, enrolled_at)
		VALUES ($1, $2, $3, 'linux', now(), sha256($3::text::bytea), now()) RETURNING id`, org, site, name).Scan(&id); err != nil {
		e.t.Fatal(err)
	}
	return id
}

func kind(err error) apperr.Kind {
	var a *apperr.Error
	if errors.As(err, &a) {
		return a.Kind
	}
	return 0
}

// A device's files (ADR-0066): kept, versioned and trashed like the others,
// seen only where the device is, counted against the organization's quota,
// in the export, and gone with the device.
func TestDeviceFiles(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	hqTech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})
	branchTech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.branch})
	viewer := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})
	dev := e.device(e.acme, e.hq, "db-01")

	v1 := e.mustUpload(hqTech, docs.SubjectDevice, dev, "setup.txt", []byte("one"))
	if v1.Subject != docs.SubjectDevice || v1.DeviceID == nil || *v1.DeviceID != dev || v1.SiteID == nil || *v1.SiteID != e.hq {
		t.Fatalf("device file = %+v", v1)
	}
	v2, err := e.upload(admin, docs.SubjectDevice, dev, "setup.txt", []byte("two!"), &v1.ID)
	if err != nil || v2.ReplacesID == nil || *v2.ReplacesID != v1.ID {
		t.Fatalf("new version = %+v %v", v2, err)
	}
	// A new version names a file of the same device.
	siteFile := e.mustUpload(admin, docs.SubjectSite, e.hq, "site.txt", []byte("site"))
	if _, err := e.upload(admin, docs.SubjectDevice, dev, "x.txt", []byte("x"), &siteFile.ID); err == nil {
		t.Error("a site's file was replaced by a device's")
	}
	if _, err := e.upload(admin, docs.SubjectSite, e.hq, "x.txt", []byte("x"), &v2.ID); err == nil {
		t.Error("a device's file was replaced by a site's")
	}
	// Listed at the device only.
	list, err := e.svc.ListAttachments(e.ctx, hqTech, docs.SubjectDevice, dev, false)
	if err != nil || len(list) != 2 || !list[0].CanManage {
		t.Fatalf("device list = %+v %v", list, err)
	}
	if l, err := e.svc.ListAttachments(e.ctx, admin, docs.SubjectSite, e.hq, false); err != nil || len(l) != 1 || l[0].ID != siteFile.ID {
		t.Errorf("the site's list = %+v %v", l, err)
	}
	if l, err := e.svc.ListAttachments(e.ctx, admin, docs.SubjectOrganization, e.acme, false); err != nil || len(l) != 0 {
		t.Errorf("the organization's list = %+v %v", l, err)
	}
	if got, err := e.download(hqTech, v2.ID, false); err != nil || string(got) != "two!" {
		t.Errorf("download = %q %v", got, err)
	}

	// Another site's and another organization's people do not see them.
	for name, c := range map[string]int{"another site": 0, "another organization": 1} {
		who := branchTech
		if c == 1 {
			who = other
		}
		if _, err := e.svc.ListAttachments(e.ctx, who, docs.SubjectDevice, dev, false); kind(err) != apperr.KindNotFound {
			t.Errorf("%s lists: %v", name, err)
		}
		if _, err := e.svc.UploadTarget(e.ctx, who, docs.SubjectDevice, dev); kind(err) != apperr.KindNotFound {
			t.Errorf("%s uploads: %v", name, err)
		}
		if _, err := e.download(who, v2.ID, false); kind(err) != apperr.KindNotFound {
			t.Errorf("%s downloads: %v", name, err)
		}
		if err := e.svc.DeleteAttachment(e.ctx, who, v2.ID); kind(err) != apperr.KindNotFound {
			t.Errorf("%s deletes: %v", name, err)
		}
	}
	// doc.view reads; changing needs doc.manage.
	if l, err := e.svc.ListAttachments(e.ctx, viewer, docs.SubjectDevice, dev, false); err != nil || len(l) != 2 || l[0].CanManage {
		t.Errorf("a viewer's list = %+v %v", l, err)
	}
	if _, err := e.svc.UploadTarget(e.ctx, viewer, docs.SubjectDevice, dev); kind(err) != apperr.KindForbidden {
		t.Errorf("a viewer uploads: %v", err)
	}
	if err := e.svc.DeleteAttachment(e.ctx, viewer, v2.ID); kind(err) != apperr.KindForbidden {
		t.Errorf("a viewer deletes: %v", err)
	}
	// The database refuses a file that names another organization's device.
	if _, err := e.super().Exec(e.ctx, `INSERT INTO doc_attachments (organization_id, site_id, device_id, name, content_type, size_bytes, sha256, chunk_count)
		VALUES ($1, $2, $3, 'x', 'text/plain', 0, sha256(''), 0)`, e.globex, e.plant, dev); err == nil {
		t.Error("the database accepted a device file of another organization")
	}

	// The trash.
	if err := e.svc.DeleteAttachment(e.ctx, hqTech, v1.ID); err != nil {
		t.Fatal(err)
	}
	if l, err := e.svc.ListAttachments(e.ctx, admin, docs.SubjectDevice, dev, true); err != nil || len(l) != 1 || l[0].ID != v1.ID {
		t.Errorf("trash = %+v %v", l, err)
	}
	if err := e.svc.RestoreAttachment(e.ctx, hqTech, v1.ID); err != nil {
		t.Fatal(err)
	}

	// The export holds them under the site's devices.
	var buf bytes.Buffer
	if _, err := e.svc.Export(e.ctx, admin, e.acme, &buf); err != nil {
		t.Fatal(err)
	}
	zr, err := zip.NewReader(bytes.NewReader(buf.Bytes()), int64(buf.Len()))
	if err != nil {
		t.Fatal(err)
	}
	var found int
	for _, f := range zr.File {
		if f.Name == "sites/HQ/devices/files/setup.txt" || f.Name == "sites/HQ/devices/files/setup (2).txt" {
			found++
		}
	}
	if found != 2 {
		t.Errorf("the export holds %d of the device's files", found)
	}

	// They count against the quota, and go with the device.
	used := func() int {
		return e.count(`SELECT used_bytes FROM doc_storage_usage WHERE organization_id = $1`, e.acme)
	}
	if n := used(); n != len("one")+len("two!")+len("site") {
		t.Errorf("used = %d", n)
	}
	if err := e.svc.SetQuota(e.ctx, e.sys, e.acme, int64(used())); err != nil {
		t.Fatal(err)
	}
	if _, err := e.upload(admin, docs.SubjectDevice, dev, "more.txt", []byte("more"), nil); kind(err) != apperr.KindConflict {
		t.Errorf("an upload past the quota: %v", err)
	}
	if _, err := e.super().Exec(e.ctx, `DELETE FROM devices WHERE id = $1`, dev); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM doc_attachments WHERE device_id IS NOT NULL`); n != 0 {
		t.Errorf("%d files outlived their device", n)
	}
	if n := used(); n != len("site") {
		t.Errorf("used after the device went = %d", n)
	}
}
