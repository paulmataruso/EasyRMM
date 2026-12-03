//go:build integration

package docs_test

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// When the database fails under a link or a reference, the caller gets an
// error and nothing half-written is kept: each table is taken away in turn.
func TestLinksAndReferencesWhenTheDatabaseFails(t *testing.T) {
	rename := func(e *env, table string) {
		t.Helper()
		if _, err := e.super().Exec(e.ctx, `ALTER TABLE `+table+` RENAME TO `+table+`_gone`); err != nil {
			t.Fatal(err)
		}
	}
	t.Run("the terms table", func(t *testing.T) {
		e := newEnv(t)
		tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
		ref, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "R", Manager: "keeper"})
		if err != nil {
			t.Fatal(err)
		}
		rename(e, "doc_search_terms")
		if _, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "S", Manager: "keeper"}); err == nil {
			t.Error("a reference was made with no terms table")
		}
		if _, err := e.svc.UpdateReference(e.ctx, tech, ref.ID, docs.ReferencePatch{Name: ptr("Renamed")}); err == nil {
			t.Error("a rename went through with no terms table")
		}
		if n := e.count(`SELECT count(*) FROM credential_references`); n != 1 {
			t.Errorf("%d references kept after the failures", n)
		}
	})
	t.Run("the reference assets table", func(t *testing.T) {
		e := newEnv(t)
		tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
		asset := e.asset(e.hq, e.acme)
		ref, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "R", Manager: "keeper", Assets: []uuid.UUID{asset}})
		if err != nil {
			t.Fatal(err)
		}
		rename(e, "credential_reference_assets")
		if _, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "S", Manager: "keeper"}); err == nil {
			t.Error("a reference was made with no assets table")
		}
		if _, err := e.svc.GetReference(e.ctx, tech, ref.ID); err == nil {
			t.Error("a reference was read with no assets table")
		}
		if _, err := e.svc.ListReferences(e.ctx, tech, "organization", e.acme); err == nil {
			t.Error("references were listed with no assets table")
		}
		if n := e.count(`SELECT count(*) FROM credential_references`); n != 1 {
			t.Errorf("%d references kept after the failure", n)
		}
	})
	t.Run("the references table", func(t *testing.T) {
		e := newEnv(t)
		tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
		ref, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "R", Manager: "keeper"})
		if err != nil {
			t.Fatal(err)
		}
		// Not found, then the writes: a column the update names is gone.
		if _, err := e.super().Exec(e.ctx, `ALTER TABLE credential_references RENAME COLUMN vault TO vault_gone`); err != nil {
			t.Fatal(err)
		}
		if _, err := e.svc.ListReferences(e.ctx, tech, "organization", e.acme); err == nil {
			t.Error("a list with a column missing")
		}
		if _, err := e.svc.UpdateReference(e.ctx, tech, ref.ID, docs.ReferencePatch{Vault: ptr("v")}); err == nil {
			t.Error("an update with a column missing")
		}
		if err := e.svc.DeleteReference(e.ctx, tech, ref.ID); err == nil {
			t.Error("a delete with a column missing")
		}
	})
	t.Run("the page links table", func(t *testing.T) {
		e := newEnv(t)
		tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
		asset := e.asset(e.hq, e.acme)
		page, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "P", Body: "b"})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{asset}); err != nil {
			t.Fatal(err)
		}
		rename(e, "doc_page_links")
		if _, err := e.svc.PageAssets(e.ctx, tech, page.ID); err == nil {
			t.Error("links were read with no table")
		}
		if _, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, nil); err == nil {
			t.Error("links were set with no table")
		}
		if _, err := e.svc.AssetPages(e.ctx, tech, asset); err == nil {
			t.Error("an asset's pages were listed with no table")
		}
	})
	t.Run("the contacts table", func(t *testing.T) {
		e := newEnv(t)
		admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
		c, err := e.svc.CreateContact(e.ctx, admin, e.acme, docs.ContactInput{Name: "Ann", Priority: "primary"})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := e.super().Exec(e.ctx, `ALTER TABLE contacts RENAME COLUMN job_title TO job_title_gone`); err != nil {
			t.Fatal(err)
		}
		if _, err := e.svc.CreateContact(e.ctx, admin, e.acme, docs.ContactInput{Name: "Bea"}); err == nil {
			t.Error("a contact was made with a column missing")
		}
		if _, err := e.svc.UpdateContact(e.ctx, admin, c.ID, docs.ContactPatch{Name: ptr("Ann B")}); err == nil {
			t.Error("a contact was changed with a column missing")
		}
		if _, _, err := e.svc.ListContacts(e.ctx, admin, e.acme, docs.ContactQuery{Limit: 10}); err == nil {
			t.Error("contacts were listed with a column missing")
		}
		if err := e.svc.DeleteContact(e.ctx, admin, c.ID); err == nil {
			t.Error("a contact was deleted with a column missing")
		}
		if res, err := e.svc.ImportContacts(e.ctx, admin, e.acme, []byte("name\nCy\n"), false, false); err == nil && res.Applied {
			t.Error("contacts were imported with a column missing")
		}
	})
}
