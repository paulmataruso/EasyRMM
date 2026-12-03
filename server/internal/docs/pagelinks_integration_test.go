//go:build integration

package docs_test

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func linkNames(refs []docs.AssetRef) string {
	out := make([]string, len(refs))
	for i, r := range refs {
		out[i] = r.Name
	}
	return strings.Join(out, ",")
}

// A page links to the assets it is about and an asset lists its pages; the
// links obey the page's visibility, the organization, the trash and the
// cascade, and each change is recorded by IDs.
func TestPagesLinkToAssets(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	ro := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.globex})
	siteAdmin := e.caller(rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: e.acme, SiteID: e.hq})
	super := e.super()
	mk := func(site, org uuid.UUID, name string) uuid.UUID {
		var id uuid.UUID
		if err := super.QueryRow(e.ctx, `INSERT INTO assets (organization_id, site_id, name) VALUES ($1, $2, $3) RETURNING id`, org, site, name).Scan(&id); err != nil {
			t.Fatal(err)
		}
		return id
	}
	core, edge, abroad := mk(e.hq, e.acme, "Core switch"), mk(e.branch, e.acme, "Edge router"), mk(e.plant, e.globex, "Plant PLC")
	page, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "Network runbook", Body: "how it is wired"})
	if err != nil {
		t.Fatal(err)
	}

	// Nothing linked yet.
	if got, err := e.svc.PageAssets(e.ctx, ro, page.ID); err != nil || len(got) != 0 {
		t.Fatalf("links at the start: %v %v", got, err)
	}
	// Making links needs doc.manage.
	if _, err := e.svc.SetPageAssets(e.ctx, ro, page.ID, []uuid.UUID{core}); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a read-only person linked: %v", err)
	}
	got, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{edge, core, core})
	if err != nil || linkNames(got) != "Core switch,Edge router" {
		t.Fatalf("links = %v %v", got, err)
	}
	en := e.entries("doc_page.links_update")
	if len(en) != 1 || len(en[0].Details["added"].([]any)) != 2 || len(en[0].Details["removed"].([]any)) != 0 {
		t.Fatalf("records = %+v", en)
	}
	// The same set again changes and records nothing.
	if _, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{core, edge}); err != nil {
		t.Fatal(err)
	}
	if n := len(e.entries("doc_page.links_update")); n != 1 {
		t.Fatalf("%d records after an unchanged set", n)
	}
	if got, err := e.svc.PageAssets(e.ctx, ro, page.ID); err != nil || linkNames(got) != "Core switch,Edge router" {
		t.Fatalf("a read-only person sees %v %v", got, err)
	}
	// A page does not name a text or an asset's name in its record.
	for _, x := range e.entries("doc_page.links_update") {
		if strings.Contains(strings.ToLower(x.Details["added"].([]any)[0].(string)), "core") {
			t.Fatal("the record holds a name")
		}
	}

	// The asset lists its pages.
	pages, err := e.svc.AssetPages(e.ctx, ro, core)
	if err != nil || len(pages) != 1 || pages[0].ID != page.ID || pages[0].Body != nil {
		t.Fatalf("the asset's pages: %+v %v", pages, err)
	}
	if _, err := e.svc.AssetPages(e.ctx, other, core); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("another organization listed an asset's pages: %v", err)
	}
	if _, err := e.svc.AssetPages(e.ctx, tech, uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("an asset that is not there: %v", err)
	}

	// Refusals: another organization's asset, an asset nobody has, too many, a stranger's page.
	if _, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{core, abroad}); err == nil {
		t.Fatal("linked another organization's asset")
	} else {
		e.invalid(err, "assets")
	}
	if _, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{uuid.New()}); err == nil {
		t.Fatal("linked an asset that is not there")
	}
	many := make([]uuid.UUID, docs.MaxPageAssetLinks+1)
	for i := range many {
		many[i] = uuid.New()
	}
	if _, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, many); err == nil {
		t.Fatal("linked 51 assets")
	} else {
		e.invalid(err, "assets")
	}
	if _, err := e.svc.SetPageAssets(e.ctx, other, page.ID, nil); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("another organization changed the links: %v", err)
	}
	// The database refuses another organization's asset whatever the server sends.
	if _, err := super.Exec(e.ctx, `INSERT INTO doc_page_links (page_id, asset_id, organization_id) VALUES ($1, $2, $3)`, page.ID, abroad, e.acme); !database.IsForeignKeyViolation(err) {
		t.Fatalf("a link across organizations: %v", err)
	}
	if n := e.count(`SELECT count(*) FROM doc_page_links`); n != 2 {
		t.Fatalf("%d links after the refusals", n)
	}

	// Removing one removes it, and says which.
	if got, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{core}); err != nil || linkNames(got) != "Core switch" {
		t.Fatalf("after removal: %v %v", got, err)
	}
	en = e.entries("doc_page.links_update")
	if len(en) != 2 || len(en[0].Details["removed"].([]any)) != 1 || en[0].Details["removed"].([]any)[0] != edge.String() {
		t.Fatalf("records = %+v", en)
	}

	// A restricted page and its links are hidden from those who cannot read it.
	hr, err := e.svc.CreatePage(e.ctx, siteAdmin, docs.PageSubjectSite, e.hq, docs.PageInput{Title: "Switch passwords policy", Restricted: true})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.SetPageAssets(e.ctx, siteAdmin, hr.ID, []uuid.UUID{core}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.PageAssets(e.ctx, tech, hr.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("a restricted page's links: %v", err)
	}
	if pages, err := e.svc.AssetPages(e.ctx, tech, core); err != nil || len(pages) != 1 || pages[0].ID != page.ID {
		t.Fatalf("a restricted page listed for the asset: %+v %v", pages, err)
	}
	// A site administrator reads their site's pages (this one), not the organization's.
	if pages, err := e.svc.AssetPages(e.ctx, siteAdmin, core); err != nil || len(pages) != 1 || pages[0].ID != hr.ID {
		t.Fatalf("the site administrator sees %+v %v", pages, err)
	}
	if pages, err := e.svc.AssetPages(e.ctx, e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme}), core); err != nil || len(pages) != 2 {
		t.Fatalf("the organization administrator sees %+v %v", pages, err)
	}

	// The documentation export names the assets each page links to.
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	e.mustUpload(tech, docs.SubjectAsset, core, "switch-config.txt", []byte("vlan 10"))
	var buf bytes.Buffer
	if _, err := e.svc.Export(e.ctx, admin, e.acme, &buf); err != nil {
		t.Fatal(err)
	}
	zr, err := zip.NewReader(bytes.NewReader(buf.Bytes()), int64(buf.Len()))
	if err != nil {
		t.Fatal(err)
	}
	var assetFile bool
	for _, f := range zr.File {
		if strings.HasSuffix(f.Name, "/files/switch-config.txt") {
			assetFile = true
		}
	}
	if !assetFile {
		t.Fatal("an asset's file is not in the archive")
	}
	for _, f := range zr.File {
		if f.Name != "manifest.json" {
			continue
		}
		rc, _ := f.Open()
		var man struct {
			Attachments []struct {
				Subject   string
				SubjectID string
				Name      string
				File      string
			}
			Pages []struct {
				Title  string
				Assets []string
			}
		}
		if err := json.NewDecoder(rc).Decode(&man); err != nil {
			t.Fatal(err)
		}
		rc.Close()
		if len(man.Attachments) != 1 || man.Attachments[0].Subject != docs.SubjectAsset || man.Attachments[0].SubjectID != core.String() || man.Attachments[0].Name != "switch-config.txt" {
			t.Fatalf("an asset's file is not in the manifest: %+v", man.Attachments)
		}
		linked := map[string][]string{}
		for _, p := range man.Pages {
			linked[p.Title] = p.Assets
		}
		if got := linked["Network runbook"]; len(got) != 1 || got[0] != core.String() {
			t.Fatalf("the manifest's links: %+v", man.Pages)
		}
	}

	// A page in the trash is not listed and cannot be linked; restoring brings it back.
	if err := e.svc.DeletePage(e.ctx, tech, page.ID); err != nil {
		t.Fatal(err)
	}
	if pages, _ := e.svc.AssetPages(e.ctx, tech, core); len(pages) != 0 {
		t.Fatalf("a trashed page is listed: %+v", pages)
	}
	if _, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{core, edge}); err == nil {
		t.Fatal("a trashed page was linked")
	}
	if err := e.svc.RestorePage(e.ctx, tech, page.ID); err != nil {
		t.Fatal(err)
	}
	if pages, _ := e.svc.AssetPages(e.ctx, tech, core); len(pages) != 1 {
		t.Fatalf("a restored page is not listed: %+v", pages)
	}

	// Links go with the asset and with the page.
	if _, err := super.Exec(e.ctx, `DELETE FROM assets WHERE id = $1`, core); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM doc_page_links`); n != 0 {
		t.Fatalf("%d links after the asset went", n)
	}
	if _, err := e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{edge}); err != nil {
		t.Fatal(err)
	}
	if _, err := super.Exec(e.ctx, `DELETE FROM doc_pages WHERE id = $1`, page.ID); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM doc_page_links`); n != 0 {
		t.Fatalf("%d links after the page went", n)
	}
}
