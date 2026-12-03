//go:build integration

package docs_test

import (
	"bytes"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// What is refused when a request names nothing, or asks for nothing sensible.
func TestDocumentationRefusals(t *testing.T) {
	e := newEnv(t)
	root := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	nobody := e.caller()
	none := uuid.New()

	// Quotas and the server's limit.
	if err := e.svc.SetQuota(e.ctx, root, e.acme, -1); err == nil {
		t.Error("a negative quota")
	}
	if err := e.svc.SetQuota(e.ctx, root, none, 10); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a quota for nothing: %v", err)
	}
	if err := e.svc.SetStorageLimit(e.ctx, root, -1); err == nil {
		t.Error("a negative limit")
	}
	if err := e.svc.SetStorageLimit(e.ctx, admin, 10); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("an organization administrator set the server's limit: %v", err)
	}
	if _, err := e.svc.GetUsage(e.ctx, root, none); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("usage of nothing: %v", err)
	}
	// A setting that is not a size falls back to the default, and does not stop uploads.
	for _, v := range []string{`"lots"`, `-5`} {
		if _, err := e.super().Exec(e.ctx, `INSERT INTO settings (key, value) VALUES ($1, $2::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value`, docs.StorageLimitSetting, v); err != nil {
			t.Fatal(err)
		}
		if _, err := e.upload(admin, docs.SubjectOrganization, e.acme, "a.txt", []byte("a"), nil); err != nil {
			t.Errorf("upload with the limit set to %s: %v", v, err)
		}
	}
	if _, err := e.svc.ListAttachments(e.ctx, admin, docs.SubjectAsset, none, false); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("files of a missing asset: %v", err)
	}
	if _, err := e.svc.GetAttachment(e.ctx, admin, none); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a missing file: %v", err)
	}
	if err := e.svc.RestoreAttachment(e.ctx, admin, none); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("restoring a missing file: %v", err)
	}
	a := e.mustUpload(admin, docs.SubjectOrganization, e.acme, "b.txt", []byte("b"))
	if err := e.svc.RestoreAttachment(e.ctx, admin, a.ID); !isConflict(err, "wrong_state") {
		t.Errorf("restoring a file that is not in the trash: %v", err)
	}
	if _, err := e.upload(admin, docs.SubjectOrganization, e.acme, "b.txt", bytes.Repeat([]byte("x"), docs.MaxAttachmentSize+1), nil); err == nil {
		t.Error("a file over 25 MiB")
	}
	if _, err := e.upload(admin, docs.SubjectOrganization, e.acme, "%ff", []byte("x"), nil); err == nil {
		t.Error("a name that is not UTF-8")
	}

	// Custom fields.
	if _, err := e.svc.ListSharedFields(e.ctx, nobody); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("shared fields for someone with no role: %v", err)
	}
	d, err := e.svc.CreateField(e.ctx, admin, &e.acme, docs.FieldDefInput{Subject: "site", Label: "Alarm", Key: "alarm", Type: "text"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.UpdateField(e.ctx, admin, d.ID, docs.FieldDefInput{Label: ""}); err == nil {
		t.Error("a field with no label")
	}
	if _, err := e.svc.UpdateField(e.ctx, admin, none, docs.FieldDefInput{Label: "x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("updating a missing field: %v", err)
	}
	if _, err := e.svc.CreateField(e.ctx, admin, &none, docs.FieldDefInput{Subject: "site", Label: "x", Key: "x", Type: "text"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a field for a missing organization: %v", err)
	}
	if _, err := e.svc.GetFieldValues(e.ctx, admin, "device", uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("fields of a kind of record there is not: %v", err)
	}

	// Network documentation.
	v, err := e.svc.CreateVLAN(e.ctx, admin, e.acme, docs.VLANInput{SiteID: e.hq, Number: 5, Name: "Five"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.CreateVLAN(e.ctx, admin, e.acme, docs.VLANInput{SiteID: e.hq, Number: 6, Name: "Six"}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.UpdateVLAN(e.ctx, admin, v.ID, docs.VLANInput{Number: 6, Name: "Clash"}); !isConflict(err, "vlan_exists") {
		t.Errorf("a VLAN renumbered onto another: %v", err)
	}
	if _, err := e.svc.UpdateVLAN(e.ctx, admin, v.ID, docs.VLANInput{Number: 0, Name: "x"}); err == nil {
		t.Error("VLAN 0")
	}
	if _, err := e.svc.UpdateVLAN(e.ctx, admin, none, docs.VLANInput{Number: 7, Name: "x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("updating a missing VLAN: %v", err)
	}
	if err := e.svc.DeleteVLAN(e.ctx, admin, none); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("deleting a missing VLAN: %v", err)
	}
	if _, err := e.svc.UpdateSubnet(e.ctx, admin, none, docs.SubnetInput{CIDR: "10.0.0.0/24", Addressing: "static"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("updating a missing subnet: %v", err)
	}
	if err := e.svc.DeleteSubnet(e.ctx, admin, none); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("deleting a missing subnet: %v", err)
	}
	if _, err := e.svc.UpdateAssignment(e.ctx, admin, none, docs.AssignmentInput{Address: "10.0.0.1", Kind: "static", Description: "x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("updating a missing address: %v", err)
	}
	if err := e.svc.DeleteAssignment(e.ctx, admin, none); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("deleting a missing address: %v", err)
	}
	if _, err := e.svc.CreateAssignment(e.ctx, admin, docs.AssignmentInput{SubnetID: none, Address: "10.0.0.1", Kind: "static", Description: "x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("an address in a missing subnet: %v", err)
	}
	if _, err := e.svc.SubnetDevices(e.ctx, admin, none); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("devices in a missing subnet: %v", err)
	}
	if _, err := e.svc.SetConnection(e.ctx, admin, none, docs.ConnectionInput{}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a missing connection: %v", err)
	}
}
