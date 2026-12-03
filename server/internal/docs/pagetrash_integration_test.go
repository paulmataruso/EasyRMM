//go:build integration

package docs_test

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A page deleted goes to the trash and can be taken out of it, by the people
// who may edit it and no others; a page that is not there is not found.
func TestPageTrashAndRestore(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	viewer := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	p, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Runbook", Body: "steps"})
	if err != nil {
		t.Fatal(err)
	}
	if err := e.svc.DeletePage(e.ctx, viewer, p.ID); err == nil {
		t.Fatal("a read-only person deleted a page")
	}
	if err := e.svc.DeletePage(e.ctx, tech, p.ID); err != nil {
		t.Fatal(err)
	}
	live, err := e.svc.ListPages(e.ctx, tech, docs.PageSubjectOrganization, e.acme, false)
	if err != nil || len(live) != 0 {
		t.Fatalf("live pages after a delete: %+v %v", live, err)
	}
	trash, err := e.svc.ListPages(e.ctx, tech, docs.PageSubjectOrganization, e.acme, true)
	if err != nil || len(trash) != 1 || trash[0].ID != p.ID {
		t.Fatalf("the trash: %+v %v", trash, err)
	}
	if err := e.svc.RestorePage(e.ctx, viewer, p.ID); err == nil {
		t.Fatal("a read-only person restored a page")
	}
	if err := e.svc.RestorePage(e.ctx, tech, p.ID); err != nil {
		t.Fatal(err)
	}
	live, err = e.svc.ListPages(e.ctx, tech, docs.PageSubjectOrganization, e.acme, false)
	if err != nil || len(live) != 1 {
		t.Fatalf("live pages after a restore: %+v %v", live, err)
	}
	wantCode(t, e.svc.DeletePage(e.ctx, tech, uuid.New()), apperr.KindNotFound, "", "a page that is not there")
	wantCode(t, e.svc.RestorePage(e.ctx, tech, uuid.New()), apperr.KindNotFound, "", "a page that is not there")
}

// The deployment's limit for files is changed by who manages settings, and by
// no one with a nonsense size.
func TestStorageLimitIsChangedBySettingsManagers(t *testing.T) {
	e := newEnv(t)
	super := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	org := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	if err := e.svc.SetStorageLimit(e.ctx, org, 1<<30); err == nil {
		t.Error("an organization's administrator changed the deployment's limit")
	}
	if err := e.svc.SetStorageLimit(e.ctx, super, -1); err == nil {
		t.Error("a negative limit was accepted")
	}
	if err := e.svc.SetStorageLimit(e.ctx, super, 1<<60); err == nil {
		t.Error("a limit beyond a petabyte was accepted")
	}
	if err := e.svc.SetStorageLimit(e.ctx, super, 5<<30); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.SetStorageLimit(e.ctx, super, 5<<30); err != nil {
		t.Fatal(err)
	}
}
