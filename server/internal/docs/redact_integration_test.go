//go:build integration

package docs_test

import (
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestRedactHistoryAndSearchScopes(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	p, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectSite, e.hq, docs.PageInput{Title: "Zebra notes", Body: "v1 zebra"})
	if err != nil {
		t.Fatal(err)
	}
	for i, who := range []access.Caller{other, tech, other} {
		cur, _ := e.svc.GetPage(e.ctx, who, p.ID)
		body := strings.Repeat("v", i+2) + " zebra"
		if p, err = e.svc.UpdatePage(e.ctx, who, p.ID, docs.PagePatch{Body: &body, BaseVersion: &cur.Version}); err != nil {
			t.Fatal(err)
		}
	}
	if p.Revision != 4 {
		t.Fatalf("revision %d", p.Revision)
	}
	_, err = e.svc.RedactHistory(e.ctx, tech, e.acme, nil, true, "erasure request")
	wantCode(t, err, apperr.KindForbidden, "", "technician redacting history")
	if _, err := e.svc.RedactHistory(e.ctx, admin, e.acme, nil, false, "x"); err == nil {
		t.Error("neither pages nor all accepted")
	}
	if _, err := e.svc.RedactHistory(e.ctx, admin, e.acme, []uuid.UUID{p.ID}, true, "x"); err == nil {
		t.Error("both pages and all accepted")
	}
	if _, err := e.svc.RedactHistory(e.ctx, admin, e.acme, []uuid.UUID{p.ID}, false, ""); err == nil {
		t.Error("no reason accepted")
	}
	n, err := e.svc.RedactHistory(e.ctx, admin, e.acme, []uuid.UUID{p.ID}, false, "erasure request")
	if err != nil || n != 3 {
		t.Fatalf("redacted %d %v", n, err)
	}
	revs, _ := e.svc.ListRevisions(e.ctx, admin, p.ID)
	for _, r := range revs {
		if r.Current == r.Redacted {
			t.Errorf("revision %d: current %v redacted %v", r.Number, r.Current, r.Redacted)
		}
	}
	if n, _ := e.svc.RedactHistory(e.ctx, admin, e.acme, nil, true, "again"); n != 0 {
		t.Errorf("redacted %d again", n)
	}
	if len(e.entries("doc_page.redact_history")) != 2 {
		t.Error("the bulk redactions are not recorded once each")
	}

	// Search narrowed by a site and by an organization, and refused outside the caller's reach.
	if res, err := e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: "zebra", SiteID: &e.hq}); err != nil || len(res.Hits) != 1 {
		t.Errorf("site search: %+v %v", res, err)
	}
	if res, err := e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: "zebra", SiteID: &e.branch}); err != nil || len(res.Hits) != 0 {
		t.Errorf("other site's search: %+v %v", res, err)
	}
	if res, err := e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: "zebra", OrgID: &e.acme}); err != nil || len(res.Hits) != 1 {
		t.Errorf("organization search: %+v %v", res, err)
	}
	if _, err := e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: "zebra", SiteID: &e.plant}); err == nil {
		t.Error("searched another organization's site")
	}
	if _, err := e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: "zebra", Offset: 9999}); err == nil {
		t.Error("an offset past the limit was accepted")
	}
	nobody := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.globex})
	if res, _ := e.svc.Search(e.ctx, nobody, docs.SearchQuery{Q: "zebra"}); len(res.Hits) != 0 {
		t.Errorf("another organization's reader found %+v", res.Hits)
	}
}
