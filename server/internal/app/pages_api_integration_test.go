//go:build integration

package app_test

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

// TestPagesAPI drives pages through the console API (ADR-0066, slice 1): the
// secret warning with line numbers and no text, a save from an old version,
// search with excerpts that mark matches by control characters, the ZIP
// export and its headers, and a credential route with no keystore behind it.
func TestPagesAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ"}, &hq)
	pages := "/api/v1/pages?subject=site:" + hq.ID

	// The warning names the lines, never their text, and passes once acknowledged.
	body := map[string]any{"title": "Router notes", "body": "uplink: wan1\npassword: hunter2hunter2\n<script>alert(1)</script>"}
	r := admin.do("POST", pages, body)
	wantStatus(t, r, http.StatusConflict, "secret_like_text")
	var warn struct {
		Error struct {
			Lines   []int  `json:"lines"`
			Message string `json:"message"`
		} `json:"error"`
	}
	r.decode(t, &warn)
	if len(warn.Error.Lines) != 1 || warn.Error.Lines[0] != 2 || strings.Contains(string(r.body), "hunter2") {
		t.Fatalf("warning = %s", r.body)
	}
	body["acknowledgeSecrets"] = true
	type pageView struct {
		ID        string  `json:"id"`
		Title     string  `json:"title"`
		Body      *string `json:"body"`
		Version   int     `json:"version"`
		Revision  int     `json:"revision"`
		CanManage bool    `json:"canManage"`
	}
	var p pageView
	admin.expect(http.StatusCreated, "POST", pages, body, &p)
	if p.Version != 1 || p.Body == nil || !strings.Contains(*p.Body, "<script>") || !p.CanManage {
		t.Fatalf("page = %+v", p)
	}
	// The source comes back as text: never rendered, never as HTML.
	r = admin.do("GET", "/api/v1/pages/"+p.ID, nil)
	if ct := r.header.Get("Content-Type"); !strings.HasPrefix(ct, "application/json") || r.header.Get("Cache-Control") == "" {
		t.Errorf("page headers: %v", r.header)
	}

	// A save names its version; one from an old version is refused.
	admin.expect(http.StatusOK, "PATCH", "/api/v1/pages/"+p.ID, map[string]any{"body": "uplink: wan2\nsecond", "baseVersion": 1}, &p)
	if p.Version != 2 {
		t.Fatalf("version = %d", p.Version)
	}
	wantStatus(t, admin.do("PATCH", "/api/v1/pages/"+p.ID, map[string]any{"body": "stale", "baseVersion": 1}), http.StatusConflict, "page_changed")
	wantStatus(t, admin.do("PATCH", "/api/v1/pages/"+p.ID, map[string]any{"body": "no version"}), http.StatusUnprocessableEntity, "validation_failed")

	var revs struct {
		Items []struct{ Number int } `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/pages/"+p.ID+"/revisions", nil, &revs)
	if len(revs.Items) != 1 {
		t.Errorf("a quick second save is one revision: %+v", revs)
	}

	// Search: the excerpt marks the match with control characters.
	var found struct {
		Hits []struct {
			Kind    string `json:"kind"`
			ID      string `json:"id"`
			Excerpt string `json:"excerpt"`
		} `json:"hits"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/search?q=uplink&organizationId="+acme, nil, &found)
	if len(found.Hits) != 1 || found.Hits[0].ID != p.ID || !strings.Contains(found.Hits[0].Excerpt, "\x02uplink\x03") {
		t.Fatalf("search = %+v", found)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/search?q=hunter2hunter2", nil, &found)
	if len(found.Hits) != 0 {
		t.Errorf("a secret was found by search: %+v", found)
	}
	wantStatus(t, admin.do("GET", "/api/v1/search?q=ab", nil), http.StatusUnprocessableEntity, "validation_failed")

	// The export is a ZIP sent as a download, with the page and a manifest.
	r = admin.do("GET", "/api/v1/organizations/"+acme+"/documentation/export", nil)
	if r.status != http.StatusOK || r.header.Get("Content-Type") != "application/zip" || !strings.HasPrefix(r.header.Get("Content-Disposition"), "attachment") ||
		r.header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("export: %d %v", r.status, r.header)
	}
	zr, err := zip.NewReader(bytes.NewReader(r.body), int64(len(r.body)))
	if err != nil {
		t.Fatal(err)
	}
	names := map[string]bool{}
	for _, f := range zr.File {
		names[f.Name] = true
	}
	if !names["manifest.json"] || !names["sites/HQ/Router notes.md"] {
		t.Errorf("export holds %v", names)
	}
	var man map[string]any
	for _, f := range zr.File {
		if f.Name == "manifest.json" {
			rc, _ := f.Open()
			if err := json.NewDecoder(rc).Decode(&man); err != nil {
				t.Fatal(err)
			}
			rc.Close()
		}
	}
	if man["format"] == nil {
		t.Errorf("manifest = %v", man)
	}

	// Trash and restore.
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/pages/"+p.ID, nil, nil)
	admin.expect(http.StatusNoContent, "POST", "/api/v1/pages/"+p.ID+"/restore", nil, nil)

	// Credentials with no keystore behind the server: stated plainly, nothing stored.
	r = admin.do("POST", "/api/v1/credentials?subject=site:"+hq.ID, map[string]any{"name": "Firewall", "secret": "s3cret"})
	wantStatus(t, r, http.StatusServiceUnavailable, "keystore_unavailable")
	if strings.Contains(string(r.body), "s3cret") {
		t.Error("an error answer holds the secret")
	}
	var creds struct {
		Items []any `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/credentials?subject=site:"+hq.ID, nil, &creds)
	if len(creds.Items) != 0 {
		t.Errorf("credentials = %+v", creds)
	}
}

// TestPageAssetLinksAPI drives the links between pages and assets through the
// console API: set, read, listed on the asset, refused for an asset that is
// not the organization's, and gone with the asset.
func TestPageAssetLinksAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var gx idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations", map[string]string{"name": "Globex"}, &gx)
	globex := gx.ID
	var hq, plant idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ"}, &hq)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+globex+"/sites", map[string]string{"name": "Plant"}, &plant)
	var sw, plc idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/assets", map[string]any{"siteId": hq.ID, "kind": "switch", "fields": map[string]string{"name": "Core switch"}}, &sw)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+globex+"/assets", map[string]any{"siteId": plant.ID, "kind": "other", "fields": map[string]string{"name": "Plant PLC"}}, &plc)
	var p idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/pages?subject=organization:"+acme, map[string]any{"title": "Network runbook", "body": "wiring"}, &p)

	type links struct {
		Assets []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
		} `json:"assets"`
	}
	var got links
	admin.expect(http.StatusOK, "GET", "/api/v1/pages/"+p.ID+"/links", nil, &got)
	if len(got.Assets) != 0 {
		t.Fatalf("links at the start: %+v", got)
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/pages/"+p.ID+"/links", map[string]any{"assets": []string{sw.ID}}, &got)
	if len(got.Assets) != 1 || got.Assets[0].ID != sw.ID || got.Assets[0].Name != "Core switch" {
		t.Fatalf("links = %+v", got)
	}
	wantStatus(t, admin.do("PUT", "/api/v1/pages/"+p.ID+"/links", map[string]any{"assets": []string{plc.ID}}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("PUT", "/api/v1/pages/"+p.ID+"/links", map[string]any{"assets": []string{sw.ID}, "extra": 1}), http.StatusUnprocessableEntity, "validation_failed")
	var onAsset struct {
		Items []struct {
			ID    string `json:"id"`
			Title string `json:"title"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/assets/"+sw.ID+"/pages", nil, &onAsset)
	if len(onAsset.Items) != 1 || onAsset.Items[0].ID != p.ID || onAsset.Items[0].Title != "Network runbook" {
		t.Fatalf("the asset's pages: %+v", onAsset)
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/pages/"+p.ID+"/links", map[string]any{"assets": []string{}}, &got)
	admin.expect(http.StatusOK, "GET", "/api/v1/assets/"+sw.ID+"/pages", nil, &onAsset)
	if len(got.Assets) != 0 || len(onAsset.Items) != 0 {
		t.Fatalf("after unlinking: %+v %+v", got, onAsset)
	}
}

// TestPasswordManagerReferencesAPI drives references through the console API:
// made at a level, listed with their assets, found by name, the secret warning
// on the notes, and the refusals of a link that is not an https address.
func TestPasswordManagerReferencesAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq, sw idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ"}, &hq)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/assets", map[string]any{"siteId": hq.ID, "kind": "firewall", "fields": map[string]string{"name": "Edge firewall"}}, &sw)

	wantStatus(t, admin.do("POST", "/api/v1/credential-references", map[string]any{"name": "x"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/credential-references?subject=organization:"+acme, map[string]any{"name": "Firewall login", "manager": "1password", "url": "http://x.example.com"}), http.StatusUnprocessableEntity, "validation_failed")
	body := map[string]any{"name": "Firewall login", "manager": "1password", "vault": "Customers", "itemName": "fw01", "itemId": "abc123", "url": "https://acme.1password.com/items/abc123",
		"notes": "owner: it\npassword: hunter2-hunter2", "assets": []string{sw.ID}}
	r := admin.do("POST", "/api/v1/credential-references?subject=organization:"+acme, body)
	wantStatus(t, r, http.StatusConflict, "secret_like_text")
	if strings.Contains(string(r.body), "hunter2") {
		t.Fatalf("the warning holds the text: %s", r.body)
	}
	body["acknowledgeSecrets"] = true
	var ref struct {
		ID     string `json:"id"`
		Name   string `json:"name"`
		URL    string `json:"url"`
		Assets []struct {
			Name string `json:"name"`
		} `json:"assets"`
		CanManage bool `json:"canManage"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/credential-references?subject=organization:"+acme, body, &ref)
	if ref.Name != "Firewall login" || len(ref.Assets) != 1 || ref.Assets[0].Name != "Edge firewall" || !ref.CanManage {
		t.Fatalf("reference = %+v", ref)
	}
	var list struct {
		Items []struct {
			ID string `json:"id"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/credential-references?subject=organization:"+acme, nil, &list)
	if len(list.Items) != 1 || list.Items[0].ID != ref.ID {
		t.Fatalf("list = %+v", list)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/credential-references?subject=site:"+hq.ID, nil, &list)
	if len(list.Items) != 0 {
		t.Fatalf("the site's own list = %+v", list)
	}
	var found struct {
		Hits []struct{ Kind string } `json:"hits"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/search?q=firewall", nil, &found)
	if len(found.Hits) != 1 || found.Hits[0].Kind != "reference" {
		t.Fatalf("search by name: %+v", found)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/search?q=customers", nil, &found)
	if len(found.Hits) != 0 {
		t.Fatalf("a vault was searched: %+v", found)
	}
	admin.expect(http.StatusOK, "PATCH", "/api/v1/credential-references/"+ref.ID, map[string]any{"vault": "Customers/Acme", "assets": []string{}}, &ref)
	if len(ref.Assets) != 0 {
		t.Fatalf("after the patch: %+v", ref)
	}
	wantStatus(t, admin.do("PATCH", "/api/v1/credential-references/"+ref.ID, map[string]any{"nonsense": 1}), http.StatusUnprocessableEntity, "validation_failed")
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/credential-references/"+ref.ID, nil, nil)
	wantStatus(t, admin.do("GET", "/api/v1/credential-references/"+ref.ID, nil), http.StatusNotFound, "not_found")
}
