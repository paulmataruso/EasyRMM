//go:build integration

package docs_test

import (
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Pages are allowed on to 110% of an organization's quota, where an upload is
// refused at 100%; the deployment's limit holds back files and not pages; and
// what frees space (the trash emptied) is never refused.
func TestPageSavesGoOnToOneHundredAndTenPercentOfTheQuota(t *testing.T) {
	e := newEnv(t)
	root := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	if err := e.svc.SetQuota(e.ctx, root, e.acme, 1000); err != nil {
		t.Fatal(err)
	}
	page := func(title string, n int) error {
		_, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: title, Body: strings.Repeat("x", n)})
		return err
	}
	if err := page("one", 900); err != nil {
		t.Fatal(err)
	}
	// 900 + 150 is 1,050: past the quota, inside 110%.
	if err := page("two", 150); err != nil {
		t.Fatalf("a page past 100%% of the quota: %v", err)
	}
	// An upload is refused at 100%.
	_, err := e.upload(tech, docs.SubjectSite, e.hq, "a.txt", []byte("a"), nil)
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Code != "quota_exceeded" {
		t.Fatalf("an upload past 100%%: %v", err)
	}
	// 1,050 + 51 is 1,101: past 110%.
	err = page("three", 51)
	if !errors.As(err, &ae) || ae.Code != "quota_exceeded" || !strings.Contains(ae.Message, "pages cannot be saved") {
		t.Fatalf("a page past 110%%: %v", err)
	}
	// Exactly 110% is allowed.
	if err := page("three", 50); err != nil {
		t.Fatalf("a page to exactly 110%%: %v", err)
	}
	if n := e.count(`SELECT used_bytes FROM doc_storage_usage WHERE organization_id = $1`, e.acme); n != 1100 {
		t.Fatalf("used = %d", n)
	}
	// A longer save of an existing page is refused by what it adds; a shorter one frees room.
	pages, _ := e.svc.ListPages(e.ctx, tech, docs.PageSubjectOrganization, e.acme, false)
	var big docs.Page
	for _, p := range pages {
		if p.Title == "one" {
			big = p
		}
	}
	grown := strings.Repeat("y", 1000)
	_, err = e.svc.UpdatePage(e.ctx, tech, big.ID, docs.PagePatch{Body: &grown, BaseVersion: &big.Version})
	if !errors.As(err, &ae) || ae.Code != "quota_exceeded" {
		t.Fatalf("a save that adds past 110%%: %v", err)
	}
	// Emptying the trash frees space and is never refused.
	if err := e.svc.DeletePage(e.ctx, admin, big.ID); err != nil {
		t.Fatalf("trashing a page over the quota: %v", err)
	}
	if _, err := e.svc.EmptyPageTrash(e.ctx, admin, e.acme); err != nil {
		t.Fatalf("emptying the trash over the quota: %v", err)
	}
	if err := page("four", 100); err != nil {
		t.Fatalf("a page after space was freed: %v", err)
	}

	// The deployment's limit holds back files, not pages.
	if err := e.svc.SetStorageLimit(e.ctx, root, 10); err != nil {
		t.Fatal(err)
	}
	if err := page("five", 10); err != nil {
		t.Fatalf("a page over the deployment's limit: %v", err)
	}
	_, err = e.upload(tech, docs.SubjectSite, e.hq, "b.txt", []byte("b"), nil)
	if !errors.As(err, &ae) || ae.Code != "storage_full" {
		t.Fatalf("an upload over the deployment's limit: %v", err)
	}
}
