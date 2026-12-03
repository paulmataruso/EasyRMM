//go:build integration

package docs_test

import (
	"bytes"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestPageErrorPaths(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	reader := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	globex := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})
	nothing := uuid.New()

	for _, s := range []string{"", "site", "site:nope", "asset:" + nothing.String(), "page:" + nothing.String()} {
		if _, _, err := docs.ParsePageSubject(s); err == nil {
			t.Errorf("ParsePageSubject(%q) accepted", s)
		}
	}
	if k, id, err := docs.ParsePageSubject("device:" + nothing.String()); err != nil || k != docs.PageSubjectDevice || id != nothing {
		t.Errorf("ParsePageSubject = %s %s %v", k, id, err)
	}

	p, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Page", Body: "text"})
	if err != nil {
		t.Fatal(err)
	}
	// Validation.
	for _, in := range []docs.PageInput{{Title: ""}, {Title: strings.Repeat("t", 201)}, {Title: "t", Format: "html"}, {Title: "t", Section: strings.Repeat("s", 101)},
		{Title: "t", Note: strings.Repeat("n", 501)}, {Title: "t", Body: strings.Repeat("b", docs.MaxPageBody+1)}} {
		if _, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, in); err == nil {
			t.Errorf("accepted %+v", in)
		}
	}
	// A reader reads and cannot write; another organization sees nothing; nothing named is not found.
	if _, err := e.svc.ReadPage(e.ctx, reader, p.ID); err != nil {
		t.Error(err)
	}
	if _, err := e.svc.CreatePage(e.ctx, reader, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "x"}); err == nil {
		t.Error("a reader made a page")
	}
	body := "changed"
	one := 1
	if _, err := e.svc.UpdatePage(e.ctx, reader, p.ID, docs.PagePatch{Body: &body, BaseVersion: &one}); err == nil {
		t.Error("a reader changed a page")
	}
	for _, err := range []error{
		mustErr(e.svc.ReadPage(e.ctx, globex, p.ID)),
		mustErr(e.svc.UpdatePage(e.ctx, globex, p.ID, docs.PagePatch{Body: &body, BaseVersion: &one})),
		e.svc.DeletePage(e.ctx, globex, p.ID),
		mustErr(e.svc.MovePage(e.ctx, globex, p.ID, nil)),
		mustErr(e.svc.ListRevisions(e.ctx, globex, p.ID)),
		mustErr(e.svc.GetRevision(e.ctx, globex, p.ID, 1)),
		e.svc.RedactRevision(e.ctx, globex, p.ID, 1, "x"),
		mustErr(e.svc.CreatePage(e.ctx, globex, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "x"})),
		mustErr(e.svc.ListPages(e.ctx, globex, docs.PageSubjectOrganization, e.acme, false)),
		mustErr(e.svc.GetPage(e.ctx, admin, nothing)),
		mustErr(e.svc.ListPages(e.ctx, admin, docs.PageSubjectDevice, nothing, false)),
	} {
		if err == nil {
			t.Error("an unreachable page was reachable")
		}
	}
	if _, err := e.svc.GetRevision(e.ctx, admin, p.ID, 9); err == nil {
		t.Error("a revision that does not exist was found")
	}
	if _, err := e.svc.RestoreRevision(e.ctx, admin, p.ID, 9, 1); err == nil {
		t.Error("restored a revision that does not exist")
	}
	if err := e.svc.RedactRevision(e.ctx, admin, p.ID, 9, "x"); err == nil {
		t.Error("redacted a revision that does not exist")
	}
	if err := e.svc.RedactRevision(e.ctx, admin, p.ID, 1, ""); err == nil {
		t.Error("redacted with no reason")
	}

	// A trashed page cannot be changed, moved twice or trashed twice; restoring one that is not trashed is not found.
	if err := e.svc.RestorePage(e.ctx, admin, p.ID); err == nil {
		t.Error("restored a page that is not in the trash")
	}
	if err := e.svc.DeletePage(e.ctx, admin, p.ID); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.DeletePage(e.ctx, admin, p.ID); err == nil {
		t.Error("trashed twice")
	}
	if _, err := e.svc.UpdatePage(e.ctx, admin, p.ID, docs.PagePatch{Body: &body, BaseVersion: &one}); err == nil {
		wantCode(t, err, apperr.KindConflict, "page_deleted", "changing a trashed page")
	}
	// A page may not be attached to a restricted page's trash, nor to a trashed page.
	if _, err := e.upload(admin, docs.SubjectPage, p.ID, "a.txt", []byte("hi"), nil); err == nil {
		t.Error("attached a file to a trashed page")
	}

	// Exports need an Organization Administrator and refuse another organization.
	if _, err := e.svc.Export(e.ctx, globex, e.acme, &bytes.Buffer{}); err == nil {
		t.Error("exported another organization")
	}
	if _, err := e.svc.Export(e.ctx, admin, nothing, &bytes.Buffer{}); err == nil {
		t.Error("exported an organization that does not exist")
	}
	// The sweeper takes nothing that is not old.
	if err := e.svc.PurgePages(e.ctx); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM doc_pages WHERE id = $1`, p.ID); n != 1 {
		t.Error("the sweeper took a page trashed today")
	}
}
