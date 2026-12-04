//go:build integration

package docs_test

import (
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// What search refuses (a word too long, none at all, a level the caller may
// not read), a page of hits that overflows, and a read-only person's delete of
// a reference.
func TestSearchLimitsAndRefusals(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	ro := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	stranger := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.globex})

	if _, err := e.svc.Search(e.ctx, tech, docs.SearchQuery{Q: strings.Repeat("a", 65)}); err == nil {
		t.Error("a word of 65 letters")
	} else {
		e.invalid(err, "q")
	}
	if _, err := e.svc.Search(e.ctx, tech, docs.SearchQuery{Q: "  "}); err == nil {
		t.Error("an empty search")
	}
	acme, hq := e.acme, e.hq
	if _, err := e.svc.Search(e.ctx, stranger, docs.SearchQuery{Q: "router", OrgID: &acme}); err == nil {
		t.Errorf("another organization's search: %v", err)
	}
	if _, err := e.svc.Search(e.ctx, stranger, docs.SearchQuery{Q: "router", SiteID: &hq}); err == nil {
		t.Error("another organization's site was searched")
	}

	for i := range docs.SearchPage + 1 {
		if _, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: fmt.Sprintf("Runbook %d", i), Body: "routers"}); err != nil {
			t.Fatal(err)
		}
	}
	res, err := e.svc.Search(e.ctx, tech, docs.SearchQuery{Q: "runbook"})
	if err != nil || !res.More || len(res.Hits) != docs.SearchPage {
		t.Fatalf("a full page: %v %d %v", res != nil && res.More, len(res.Hits), err)
	}

	ref, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "R", Manager: "keeper"})
	if err != nil {
		t.Fatal(err)
	}
	if err := e.svc.DeleteReference(e.ctx, ro, ref.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a read-only person deleted a reference: %v", err)
	}
}
