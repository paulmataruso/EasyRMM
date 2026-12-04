//go:build integration

package docs_test

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrettext"
)

// explain returns the plan of a query run as the application role in the caller's scope.
func (e *env) explain(c access.Caller, sql string, args ...any) string {
	e.t.Helper()
	var out []string
	err := e.db.ReadTx(e.ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(e.ctx, "EXPLAIN (COSTS OFF) "+sql, args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var l string
			if err := rows.Scan(&l); err != nil {
				return err
			}
			out = append(out, l)
		}
		return rows.Err()
	})
	if err != nil {
		e.t.Fatal(err)
	}
	return strings.Join(out, "\n")
}

func TestPageSaveRevisionsAndCoalescing(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})

	p, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Network\x01 map", Body: "line one\r\nline two", Note: "first"})
	if err != nil {
		t.Fatal(err)
	}
	if p.Title != "Network map" || *p.Body != "line one\nline two" || p.Format != docs.FormatMarkdown || p.Version != 1 || p.Revision != 1 {
		t.Fatalf("page = %+v", p)
	}

	// A second save by the same person within ten minutes replaces the revision.
	body := "line one\nline two\nline three"
	p2, err := e.svc.UpdatePage(e.ctx, tech, p.ID, docs.PagePatch{Body: &body, BaseVersion: &p.Version})
	if err != nil || p2.Revision != 1 || p2.Version != 2 || *p2.Body != body {
		t.Fatalf("coalesced save: %+v %v", p2, err)
	}
	if n := e.count(`SELECT count(*) FROM doc_page_revisions WHERE page_id = $1`, p.ID); n != 1 {
		t.Fatalf("%d revisions, want 1", n)
	}
	var coalesced bool
	for _, en := range e.entries("doc_page.update") {
		if en.Details["coalesced"] == true {
			coalesced = true
		}
	}
	if !coalesced {
		t.Error("the audit record does not say the save was coalesced")
	}

	// A colleague's save is a new revision, and ends the window.
	body3 := body + "\nline four"
	p3, err := e.svc.UpdatePage(e.ctx, other, p.ID, docs.PagePatch{Body: &body3, BaseVersion: &p2.Version})
	if err != nil || p3.Revision != 2 || p3.Version != 3 {
		t.Fatalf("colleague's save: %+v %v", p3, err)
	}
	body4 := body3 + "\nline five"
	p4, err := e.svc.UpdatePage(e.ctx, tech, p.ID, docs.PagePatch{Body: &body4, BaseVersion: &p3.Version})
	if err != nil || p4.Revision != 3 {
		t.Fatalf("save after a colleague's: %+v %v", p4, err)
	}

	// A save from an old version is refused and nothing is merged.
	_, err = e.svc.UpdatePage(e.ctx, tech, p.ID, docs.PagePatch{Body: ptr("stale"), BaseVersion: &p.Version})
	wantCode(t, err, apperr.KindConflict, "page_changed", "stale save")
	_, err = e.svc.UpdatePage(e.ctx, tech, p.ID, docs.PagePatch{Body: ptr("no base")})
	wantField(t, err, "baseVersion", "save without a version")

	revs, err := e.svc.ListRevisions(e.ctx, tech, p.ID)
	if err != nil || len(revs) != 3 || revs[0].Number != 3 || !revs[0].Current || revs[2].Number != 1 {
		t.Fatalf("revisions = %+v %v", revs, err)
	}
	r, err := e.svc.GetRevision(e.ctx, tech, p.ID, 1)
	if err != nil || len(r.SHA256) != 64 || *r.Body != body {
		t.Fatalf("revision 1 = %+v %v", r, err)
	}

	// Restore revision 1: a new revision with its text.
	cur, _ := e.svc.GetPage(e.ctx, tech, p.ID)
	rest, err := e.svc.RestoreRevision(e.ctx, other, p.ID, 1, cur.Version)
	if err != nil || rest.Revision != 4 || *rest.Body != body {
		t.Fatalf("restore: %+v %v", rest, err)
	}

	// Redaction: not the current revision, only Organization Administrators.
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	wantCode(t, e.svc.RedactRevision(e.ctx, tech, p.ID, 2, "oops"), apperr.KindForbidden, "", "technician redacting")
	wantCode(t, e.svc.RedactRevision(e.ctx, admin, p.ID, 4, "oops"), apperr.KindConflict, "current_revision", "redacting the current revision")
	if err := e.svc.RedactRevision(e.ctx, admin, p.ID, 2, "a password was pasted"); err != nil {
		t.Fatal(err)
	}
	r2, _ := e.svc.GetRevision(e.ctx, tech, p.ID, 2)
	if !r2.Redacted || *r2.Body != "" || r2.SHA256 != "" || r2.Title != "" {
		t.Fatalf("redacted revision = %+v", r2)
	}
	wantCode(t, e.svc.RedactRevision(e.ctx, admin, p.ID, 2, "again"), apperr.KindConflict, "revision_redacted", "redacting twice")

	// The runtime role cannot change a revision itself.
	if _, err := e.db.Pool.Exec(e.ctx, `UPDATE doc_page_revisions SET body = 'x'`); err == nil {
		t.Error("the runtime role updated a revision")
	}
	// The audit log holds no title or text, nor a hash.
	for _, en := range e.entries("doc_page.") {
		b, _ := json.Marshal(en.Details)
		if strings.Contains(string(b), "line") || strings.Contains(string(b), "Network") {
			t.Errorf("%s record holds page text: %s", en.Action, b)
		}
	}
}

func TestPageSecretWarning(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	in := docs.PageInput{Title: "Router", Body: "host: r1\npassword: hunter2hunter2\nok"}
	_, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectSite, e.hq, in)
	wantCode(t, err, apperr.KindConflict, "secret_like_text", "page with a password")
	ae, _ := apperr.As(err)
	if len(ae.Lines) != 1 || ae.Lines[0] != 2 || strings.Contains(ae.Message, "hunter2") {
		t.Fatalf("conflict = %+v", ae)
	}
	in.AcknowledgeSecrets = true
	p, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectSite, e.hq, in)
	if err != nil {
		t.Fatal(err)
	}
	// Not indexed: the secret's words are not terms.
	if n := e.count(`SELECT count(*) FROM doc_search_terms WHERE page_id = $1 AND term LIKE 'hunter%'`, p.ID); n != 0 {
		t.Errorf("%d terms from a secret line", n)
	}
	if n := e.count(`SELECT count(*) FROM doc_search_terms WHERE page_id = $1 AND term = 'router'`, p.ID); n != 1 {
		t.Errorf("title term missing")
	}
	// The same line is not raised again at the next save.
	body := *p.Body + "\nmore"
	if _, err := e.svc.UpdatePage(e.ctx, tech, p.ID, docs.PagePatch{Body: &body, BaseVersion: &p.Version}); err != nil {
		t.Fatalf("unchanged secret line raised again: %v", err)
	}
	if got := secrettext.Lines("", "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\nert_0123456789abcdef0123\nplain"); len(got) != 4 {
		t.Errorf("secret lines = %v", got)
	}
}

func TestPageScopesTrashAndMove(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	siteTech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})
	globexAdmin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})

	orgPage, err := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Contract notes", Body: "terms", Pinned: true})
	if err != nil {
		t.Fatal(err)
	}
	sitePage, err := e.svc.CreatePage(e.ctx, siteTech, docs.PageSubjectSite, e.hq, docs.PageInput{Title: "HQ wiring", Body: "cables", Section: "Network"})
	if err != nil {
		t.Fatal(err)
	}
	// Site-scoped people read their sites' pages, not the organization's.
	if _, err := e.svc.GetPage(e.ctx, siteTech, orgPage.ID); err == nil {
		t.Error("a site-scoped person read an organization page")
	}
	if _, err := e.svc.CreatePage(e.ctx, siteTech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "x"}); err == nil {
		t.Error("a site-scoped person made an organization page")
	}
	// Another organization sees nothing.
	if _, err := e.svc.GetPage(e.ctx, globexAdmin, sitePage.ID); err == nil {
		t.Error("another organization read a page")
	}
	if _, err := e.svc.ListPages(e.ctx, globexAdmin, docs.PageSubjectSite, e.hq, false); err == nil {
		t.Error("another organization listed a site's pages")
	}
	list, err := e.svc.ListPages(e.ctx, admin, docs.PageSubjectOrganization, e.acme, false)
	if err != nil || len(list) != 1 || list[0].ID != orgPage.ID || list[0].Body != nil {
		t.Fatalf("organization list = %+v %v", list, err)
	}

	// Move the site page to the organization and back.
	moved, err := e.svc.MovePage(e.ctx, admin, sitePage.ID, nil)
	if err != nil || moved.SiteID != nil {
		t.Fatalf("move: %+v %v", moved, err)
	}
	if n := e.count(`SELECT count(*) FROM doc_search_terms WHERE page_id = $1 AND site_id IS NOT NULL`, sitePage.ID); n != 0 {
		t.Error("terms stayed at the site")
	}
	if _, err := e.svc.MovePage(e.ctx, admin, sitePage.ID, &e.plant); err == nil {
		t.Error("a page moved to another organization's site")
	}
	if _, err := e.svc.MovePage(e.ctx, admin, sitePage.ID, &e.branch); err != nil {
		t.Fatal(err)
	}

	// Trash and restore.
	if err := e.svc.DeletePage(e.ctx, admin, orgPage.ID); err != nil {
		t.Fatal(err)
	}
	if l, _ := e.svc.ListPages(e.ctx, admin, docs.PageSubjectOrganization, e.acme, false); len(l) != 0 {
		t.Error("a trashed page is listed")
	}
	if l, _ := e.svc.ListPages(e.ctx, admin, docs.PageSubjectOrganization, e.acme, true); len(l) != 1 {
		t.Error("the trash does not list it")
	}
	if res, _ := e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: "contract"}); len(res.Hits) != 0 {
		t.Error("a trashed page is found")
	}
	if err := e.svc.RestorePage(e.ctx, admin, orgPage.ID); err != nil {
		t.Fatal(err)
	}
	// Empty the trash, then the sweeper takes pages older than 30 days.
	if err := e.svc.DeletePage(e.ctx, admin, orgPage.ID); err != nil {
		t.Fatal(err)
	}
	wantCode(t, mustErr(e.svc.EmptyPageTrash(e.ctx, siteTech, e.acme)), apperr.KindForbidden, "", "empty by site person")
	if n, err := e.svc.EmptyPageTrash(e.ctx, admin, e.acme); err != nil || n != 1 {
		t.Fatalf("empty trash = %d %v", n, err)
	}
	old, _ := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Old", Body: "stale"})
	if err := e.svc.DeletePage(e.ctx, admin, old.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := e.super().Exec(e.ctx, `UPDATE doc_pages SET deleted_at = now() - interval '31 days' WHERE title = 'Old'`); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.PurgePages(e.ctx); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM doc_pages WHERE title = 'Old'`); n != 0 {
		t.Error("the sweeper left an old page")
	}
	// The usage came back with the pages and the revisions.
	if n := e.count(`SELECT used_bytes FROM doc_storage_usage WHERE organization_id = $1`, e.acme); n != len("cables") {
		t.Errorf("usage = %d, want %d", n, len("cables"))
	}
}

func mustErr[T any](_ T, err error) error { return err }

func TestPageOnADevice(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	var dev uuid.UUID
	if err := e.super().QueryRow(e.ctx, `INSERT INTO devices (organization_id, site_id, name) VALUES ($1, $2, 'srv1') RETURNING id`, e.acme, e.hq).Scan(&dev); err != nil {
		t.Fatal(err)
	}
	p, err := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectDevice, dev, docs.PageInput{Title: "Runbook", Body: "reboot nightly"})
	if err != nil || p.DeviceID == nil || p.SiteID == nil || *p.SiteID != e.hq {
		t.Fatalf("device page = %+v %v", p, err)
	}
	if l, _ := e.svc.ListPages(e.ctx, admin, docs.PageSubjectDevice, dev, false); len(l) != 1 {
		t.Error("the device's list does not hold it")
	}
	if l, _ := e.svc.ListPages(e.ctx, admin, docs.PageSubjectSite, e.hq, false); len(l) != 0 {
		t.Error("a device page is listed at its site")
	}
	if _, err := e.svc.MovePage(e.ctx, admin, p.ID, nil); err == nil {
		t.Error("a device page moved")
	}
	// A page that names another organization's device is refused by the database.
	if _, err := e.super().Exec(e.ctx, `INSERT INTO doc_pages (organization_id, device_id, title, format) VALUES ($1, $2, 't', 'text')`, e.globex, dev); err == nil {
		t.Error("the database accepted a device page of another organization")
	}
}

func TestPageSearch(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	globexAdmin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})
	siteTech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})
	a, _ := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Firewall rules", Body: "The firewall allows https and vpn traffic."})
	_, _ = e.svc.CreatePage(e.ctx, admin, docs.PageSubjectSite, e.branch, docs.PageInput{Title: "Printers", Body: "Firewall exceptions for the printers."})
	_, _ = e.svc.CreatePage(e.ctx, globexAdmin, docs.PageSubjectOrganization, e.globex, docs.PageInput{Title: "Globex firewall", Body: "secret plans"})
	_, _ = e.svc.CreatePage(e.ctx, siteTech, docs.PageSubjectSite, e.hq, docs.PageInput{Title: "Rack", Body: "firewall in rack two"})

	res, err := e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: "firew"})
	if err != nil || len(res.Hits) != 3 {
		t.Fatalf("hits = %+v %v", res, err)
	}
	if res.Hits[0].ID != a.ID {
		t.Errorf("title match not first: %+v", res.Hits[0])
	}
	if !strings.Contains(res.Hits[0].Excerpt, docs.ExcerptStart+"firewall"+docs.ExcerptStop) {
		t.Errorf("excerpt = %q", res.Hits[0].Excerpt)
	}
	// Every word must match.
	if res, _ = e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: "firewall vpn"}); len(res.Hits) != 1 {
		t.Errorf("two words: %d hits", len(res.Hits))
	}
	// Scopes: another organization's pages are never found; a site person finds their site's.
	if res, _ = e.svc.Search(e.ctx, globexAdmin, docs.SearchQuery{Q: "firewall"}); len(res.Hits) != 1 || res.Hits[0].OrganizationID != e.globex {
		t.Errorf("globex hits = %+v", res.Hits)
	}
	if res, _ = e.svc.Search(e.ctx, siteTech, docs.SearchQuery{Q: "firewall"}); len(res.Hits) != 1 || *res.Hits[0].SiteID != e.hq {
		t.Errorf("site person hits = %+v", res.Hits)
	}
	if _, err := e.svc.Search(e.ctx, globexAdmin, docs.SearchQuery{Q: "firewall", OrgID: &e.acme}); err == nil {
		t.Error("searched another organization by naming it")
	}
	// Super administrators search across the platform.
	sup := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	if res, _ = e.svc.Search(e.ctx, sup, docs.SearchQuery{Q: "firewall"}); len(res.Hits) != 4 {
		t.Errorf("platform hits = %d", len(res.Hits))
	}
	// Query rules.
	for _, q := range []string{"", "ab", "firewall ab", "  ", strings.Repeat("a", 201), "a1b2c3d4 a1b2c3d5 a1b2c3d6 a1b2c3d7 a1b2c3d8 a1b2c3d9 a1b2c3da a1b2c3db a1b2c3dc"} {
		if _, err := e.svc.Search(e.ctx, admin, docs.SearchQuery{Q: q}); err == nil {
			t.Errorf("query %q accepted", q)
		}
	}
	// The terms query uses an index and never scans the table.
	plan := e.explain(admin, `SELECT page_id FROM doc_search_terms t WHERE t.organization_id = ANY ($1) AND t.term >= $2 AND t.term < $3`,
		[]uuid.UUID{e.acme}, "firew", "firew\U0010FFFF")
	if strings.Contains(plan, "Seq Scan on doc_search_terms") {
		t.Errorf("sequential scan of the terms table:\n%s", plan)
	}
}

func TestRestrictedPages(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	siteAdmin := e.caller(rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: e.acme, SiteID: e.hq})
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	siteTech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})

	// A technician cannot restrict, and cannot create a restricted page.
	_, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "HR", Restricted: true})
	wantCode(t, err, apperr.KindForbidden, "", "technician restricting")

	hr, err := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Incident hrmatter", Body: "personnel issue", Restricted: true})
	if err != nil || !hr.Restricted || !hr.CanRestrict {
		t.Fatalf("restricted page = %+v %v", hr, err)
	}
	hq, err := e.svc.CreatePage(e.ctx, siteAdmin, docs.PageSubjectSite, e.hq, docs.PageInput{Title: "Site hrmatter", Body: "site personnel", Restricted: true})
	if err != nil {
		t.Fatal(err)
	}
	// Invisible: through the page, the list, search, revisions, attachments.
	pdf := []byte("%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n")
	att, err := e.upload(admin, docs.SubjectPage, hr.ID, "case.pdf", pdf, nil)
	if err != nil {
		t.Fatal(err)
	}
	if att.Subject != docs.SubjectPage || att.PageID == nil {
		t.Fatalf("page attachment = %+v", att)
	}
	wantCode(t, mustErr(e.svc.GetPage(e.ctx, tech, hr.ID)), apperr.KindNotFound, "", "technician reading restricted page")
	if l, _ := e.svc.ListPages(e.ctx, tech, docs.PageSubjectOrganization, e.acme, false); len(l) != 0 {
		t.Error("restricted page listed to a technician")
	}
	if res, _ := e.svc.Search(e.ctx, tech, docs.SearchQuery{Q: "hrmatter"}); len(res.Hits) != 0 {
		t.Errorf("restricted pages found by a technician: %+v", res.Hits)
	}
	if _, err := e.svc.ListRevisions(e.ctx, tech, hr.ID); err == nil {
		t.Error("revisions of a restricted page listed")
	}
	if _, err := e.svc.ListAttachments(e.ctx, tech, docs.SubjectPage, hr.ID, false); err == nil {
		t.Error("attachments of a restricted page listed")
	}
	if _, err := e.download(tech, att.ID, false); err == nil {
		t.Error("attachment of a restricted page downloaded by a technician")
	}
	if _, err := e.upload(tech, docs.SubjectPage, hr.ID, "x.pdf", pdf, nil); err == nil {
		t.Error("a technician attached to a restricted page")
	}
	if n := e.count(`SELECT count(*) FROM doc_pages WHERE restricted`); n != 2 {
		t.Fatalf("superuser sees %d", n)
	}
	// The site technician, site admin: only the site's, with the permission.
	if res, _ := e.svc.Search(e.ctx, siteTech, docs.SearchQuery{Q: "hrmatter"}); len(res.Hits) != 0 {
		t.Error("a site technician found restricted pages")
	}
	res, _ := e.svc.Search(e.ctx, siteAdmin, docs.SearchQuery{Q: "hrmatter"})
	if len(res.Hits) != 1 || res.Hits[0].ID != hq.ID {
		t.Errorf("site admin hits = %+v", res.Hits)
	}
	if _, err := e.svc.GetPage(e.ctx, siteAdmin, hr.ID); err == nil {
		t.Error("a site administrator read an organization-level restricted page")
	}
	// Each read is audited.
	if _, err := e.svc.ReadPage(e.ctx, admin, hr.ID); err != nil {
		t.Fatal(err)
	}
	if n := len(e.entries("doc_page.view_restricted")); n != 1 {
		t.Errorf("%d view records, want 1", n)
	}
	// Unrestricting needs the permission too, and is audited.
	if _, err := e.svc.UpdatePage(e.ctx, tech, hr.ID, docs.PagePatch{Restricted: ptr(false)}); err == nil {
		t.Error("technician unrestricted")
	}
	if _, err := e.svc.UpdatePage(e.ctx, admin, hr.ID, docs.PagePatch{Restricted: ptr(false)}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.GetPage(e.ctx, tech, hr.ID); err != nil {
		t.Errorf("unrestricted page unreadable: %v", err)
	}
	if res, _ := e.svc.Search(e.ctx, tech, docs.SearchQuery{Q: "personnel"}); len(res.Hits) != 1 {
		t.Error("unrestricted page not found")
	}
	if len(e.entries("doc_page.unrestrict")) != 1 {
		t.Error("unrestricting not audited")
	}
}

func TestPageAttachmentsAndExport(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	p, _ := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectSite, e.hq, docs.PageInput{Title: "Wiring/diagram", Body: "# Wiring\nsee file", Format: docs.FormatMarkdown})
	orgPage, _ := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Plain", Body: "just text", Format: docs.FormatText})
	_, _ = e.svc.CreatePage(e.ctx, admin, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Secret HR", Body: "hr", Restricted: true})
	img := pngBytes(40, 30)
	a := e.mustUpload(admin, docs.SubjectPage, p.ID, "rack.png", img)
	e.mustUpload(admin, docs.SubjectOrganization, e.acme, "contract.txt", []byte("terms"))
	// The page's file is listed on the page, not at its site or organization.
	if l, _ := e.svc.ListAttachments(e.ctx, admin, docs.SubjectPage, p.ID, false); len(l) != 1 || l[0].ID != a.ID {
		t.Errorf("page files = %+v", l)
	}
	if l, _ := e.svc.ListAttachments(e.ctx, admin, docs.SubjectSite, e.hq, false); len(l) != 0 {
		t.Errorf("site files hold the page's: %+v", l)
	}
	if l, _ := e.svc.ListAttachments(e.ctx, admin, docs.SubjectOrganization, e.acme, false); len(l) != 1 {
		t.Errorf("organization files = %d", len(l))
	}
	if got, err := e.download(admin, a.ID, true); err != nil || !bytes.Equal(got, img) {
		t.Errorf("preview of a page's picture: %v", err)
	}

	// A page that goes takes its files, and their space, with it.
	before := e.count(`SELECT used_bytes FROM doc_storage_usage WHERE organization_id = $1`, e.acme)
	if err := e.svc.DeletePage(e.ctx, admin, orgPage.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.EmptyPageTrash(e.ctx, admin, e.acme); err != nil {
		t.Fatal(err)
	}
	if after := e.count(`SELECT used_bytes FROM doc_storage_usage WHERE organization_id = $1`, e.acme); after != before-len("just text") {
		t.Errorf("usage %d -> %d", before, after)
	}

	// Export: org administrators only; a ZIP with the pages the caller can read, files, manifest.
	if _, err := e.svc.Export(e.ctx, tech, e.acme, &bytes.Buffer{}); err == nil {
		t.Fatal("a technician exported")
	}
	var buf bytes.Buffer
	plan, err := e.svc.Export(e.ctx, admin, e.acme, &buf)
	if err != nil || plan.Pages != 2 || plan.Attachments != 2 {
		t.Fatalf("export plan = %+v %v", plan, err)
	}
	zr, err := zip.NewReader(bytes.NewReader(buf.Bytes()), int64(buf.Len()))
	if err != nil {
		t.Fatal(err)
	}
	have := map[string][]byte{}
	for _, f := range zr.File {
		rc, _ := f.Open()
		var b bytes.Buffer
		_, _ = b.ReadFrom(rc)
		rc.Close()
		have[f.Name] = b.Bytes()
		if strings.Contains(f.Name, "..") || strings.HasPrefix(f.Name, "/") {
			t.Errorf("unsafe entry name %q", f.Name)
		}
	}
	if string(have["sites/HQ/Wiring_diagram.md"]) != "# Wiring\nsee file" || !bytes.Equal(have["sites/HQ/files/rack.png"], img) ||
		string(have["organization/files/contract.txt"]) != "terms" {
		var ns []string
		for n := range have {
			ns = append(ns, n)
		}
		t.Fatalf("archive holds %v", ns)
	}
	var man struct {
		Format      string
		Pages       []map[string]any
		Credentials string
	}
	if err := json.Unmarshal(have["manifest.json"], &man); err != nil || man.Format == "" || len(man.Pages) != 2 || man.Credentials == "" {
		t.Fatalf("manifest = %s %v", have["manifest.json"], err)
	}
	if n := len(e.entries("doc.export")); n != 1 {
		t.Errorf("%d export records", n)
	}
}
