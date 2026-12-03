//go:build integration

package docs_test

import (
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

// Password manager references hold where a secret is, never the secret: they
// are read with doc.view, changed with doc.manage, found by their name only,
// linked to the organization's assets, and recorded without their values.
func TestPasswordManagerReferences(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	ro := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.globex})
	hqTech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})
	super := e.super()
	mk := func(site, org uuid.UUID, name string) uuid.UUID {
		var id uuid.UUID
		if err := super.QueryRow(e.ctx, `INSERT INTO assets (organization_id, site_id, name) VALUES ($1, $2, $3) RETURNING id`, org, site, name).Scan(&id); err != nil {
			t.Fatal(err)
		}
		return id
	}
	fw, abroad := mk(e.hq, e.acme, "Edge firewall"), mk(e.plant, e.globex, "Plant PLC")

	in := docs.ReferenceInput{Name: "Firewall admin login", Manager: "bitwarden", Vault: "Customers/Acme", ItemName: "fw01 admin", ItemID: "7f3c-9e21",
		URL: "vault.example.com/#/vault?itemId=7f3c", Notes: "Owner: IT lead", Assets: []uuid.UUID{fw}}
	// The link opens an item: https, no query, no fragment (an item's ID is a field of its own).
	_, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, in)
	e.invalid(err, "url")
	in.URL = "http://vault.example.com/items/7f3c"
	_, err = e.svc.CreateReference(e.ctx, tech, "organization", e.acme, in)
	e.invalid(err, "url")
	in.URL = "https://user:pass@vault.example.com/items/7f3c"
	_, err = e.svc.CreateReference(e.ctx, tech, "organization", e.acme, in)
	e.invalid(err, "url")
	in.URL = "vault.example.com/items/7f3c"
	x, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, in)
	if err != nil {
		t.Fatal(err)
	}
	if x.URL != "https://vault.example.com/items/7f3c" || x.Manager != "bitwarden" || x.ManagerName != "" || !x.CanManage ||
		len(x.Assets) != 1 || x.Assets[0].ID != fw || x.Assets[0].Name != "Edge firewall" {
		t.Fatalf("reference = %+v", x)
	}

	// Validation.
	bad := map[string]struct {
		in    docs.ReferenceInput
		field string
	}{
		"no name":          {docs.ReferenceInput{Manager: "bitwarden"}, "name"},
		"unknown manager":  {docs.ReferenceInput{Name: "x", Manager: "secretly"}, "manager"},
		"other, no name":   {docs.ReferenceInput{Name: "x", Manager: "other"}, "managerName"},
		"long vault":       {docs.ReferenceInput{Name: "x", Manager: "keeper", Vault: strings.Repeat("v", 201)}, "vault"},
		"long item":        {docs.ReferenceInput{Name: "x", Manager: "keeper", ItemName: strings.Repeat("v", 201)}, "itemName"},
		"long item id":     {docs.ReferenceInput{Name: "x", Manager: "keeper", ItemID: strings.Repeat("v", 201)}, "itemId"},
		"long notes":       {docs.ReferenceInput{Name: "x", Manager: "keeper", Notes: strings.Repeat("n", 2001)}, "notes"},
		"other's assets":   {docs.ReferenceInput{Name: "x", Manager: "keeper", Assets: []uuid.UUID{abroad}}, "assets"},
		"assets not there": {docs.ReferenceInput{Name: "x", Manager: "keeper", Assets: []uuid.UUID{uuid.New()}}, "assets"},
	}
	for name, c := range bad {
		_, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, c.in)
		if err == nil {
			t.Errorf("%s was accepted", name)
			continue
		}
		e.invalid(err, c.field)
	}
	other1, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "Wi-Fi", Manager: "other", ManagerName: "Our own vault", Vault: "x"})
	if err != nil || other1.ManagerName != "Our own vault" {
		t.Fatalf("other manager: %+v %v", other1, err)
	}
	// A named manager drops a name left over from "other".
	kept, err := e.svc.CreateReference(e.ctx, tech, "site", e.hq, docs.ReferenceInput{Name: "Site login", Manager: "keepass", ManagerName: "ignored"})
	if err != nil || kept.ManagerName != "" || kept.SiteID == nil || *kept.SiteID != e.hq {
		t.Fatalf("site reference: %+v %v", kept, err)
	}
	if n := e.count(`SELECT count(*) FROM credential_references`); n != 3 {
		t.Fatalf("%d references after the refusals", n)
	}

	// Who sees and changes what.
	if _, err := e.svc.CreateReference(e.ctx, ro, "organization", e.acme, docs.ReferenceInput{Name: "x", Manager: "keeper"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a read-only person made a reference: %v", err)
	}
	if list, err := e.svc.ListReferences(e.ctx, ro, "organization", e.acme); err != nil || len(list) != 2 || list[0].CanManage {
		t.Fatalf("read-only list: %+v %v", list, err)
	}
	if list, _ := e.svc.ListReferences(e.ctx, tech, "organization", e.acme); len(list) != 2 || list[0].Name != "Firewall admin login" || list[1].Name != "Wi-Fi" {
		t.Fatalf("the organization's own, by name: %+v", list)
	}
	if list, err := e.svc.ListReferences(e.ctx, hqTech, "site", e.hq); err != nil || len(list) != 1 {
		t.Fatalf("the site's: %+v %v", list, err)
	}
	if _, err := e.svc.ListReferences(e.ctx, hqTech, "organization", e.acme); err == nil {
		t.Error("a site-scoped person listed the organization's references")
	}
	if _, err := e.svc.GetReference(e.ctx, other, x.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization read a reference: %v", err)
	}
	if _, err := e.svc.UpdateReference(e.ctx, ro, x.ID, docs.ReferencePatch{Vault: ptr("v")}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a read-only person changed one: %v", err)
	}
	if err := e.svc.DeleteReference(e.ctx, other, x.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization deleted one: %v", err)
	}
	if _, err := e.svc.ListReferences(e.ctx, tech, "organization", uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("an organization that is not there: %v", err)
	}
	if _, _, err := docs.ReferenceSubject("page:" + x.ID.String()); err == nil {
		t.Error("a subject that is no level")
	}

	// Found by its name, and by nothing else it holds.
	find := func(q string) int {
		res, err := e.svc.Search(e.ctx, tech, docs.SearchQuery{Q: q})
		if err != nil {
			t.Fatal(err)
		}
		n := 0
		for _, h := range res.Hits {
			if h.Kind == docs.HitReference {
				n++
				if h.ID == uuid.Nil || h.OrganizationID != e.acme {
					t.Errorf("hit = %+v", h)
				}
			}
		}
		return n
	}
	if find("firewall") != 1 || find("admin") != 1 || find("login") != 2 {
		t.Error("a reference is not found by its name")
	}
	for _, q := range []string{"bitwarden", "customers", "7f3c", "fw01", "owner", "vault"} {
		if find(q) != 0 {
			t.Errorf("a reference was found by %q, which is not its name", q)
		}
	}

	// Changes: name and terms, the assets, nothing at all, and what the audit log keeps.
	renamed, err := e.svc.UpdateReference(e.ctx, tech, x.ID, docs.ReferencePatch{Name: ptr("Perimeter gateway")})
	if err != nil || renamed.Name != "Perimeter gateway" {
		t.Fatalf("rename: %+v %v", renamed, err)
	}
	if find("firewall") != 0 || find("gateway") != 1 {
		t.Error("the terms did not follow the name")
	}
	if n := len(e.entries("credential_reference.update")); n != 1 {
		t.Fatalf("%d update records", n)
	}
	if _, err := e.svc.UpdateReference(e.ctx, tech, x.ID, docs.ReferencePatch{Name: ptr("Perimeter gateway"), Assets: &[]uuid.UUID{fw}}); err != nil {
		t.Fatal(err)
	}
	if n := len(e.entries("credential_reference.update")); n != 1 {
		t.Fatalf("a change of nothing was recorded (%d)", n)
	}
	cleared, err := e.svc.UpdateReference(e.ctx, tech, x.ID, docs.ReferencePatch{Assets: &[]uuid.UUID{}})
	if err != nil || len(cleared.Assets) != 0 {
		t.Fatalf("clear the assets: %+v %v", cleared, err)
	}
	if _, err := e.svc.UpdateReference(e.ctx, tech, x.ID, docs.ReferencePatch{Assets: &[]uuid.UUID{abroad}}); err == nil {
		t.Fatal("linked another organization's asset")
	}
	if _, err := super.Exec(e.ctx, `INSERT INTO credential_reference_assets (reference_id, asset_id, organization_id) VALUES ($1, $2, $3)`, x.ID, abroad, e.acme); !database.IsForeignKeyViolation(err) {
		t.Fatalf("the database accepted a link across organizations: %v", err)
	}
	if _, err := e.svc.UpdateReference(e.ctx, tech, x.ID, docs.ReferencePatch{Manager: ptr("other")}); err == nil {
		t.Fatal("manager other with no name")
	} else {
		e.invalid(err, "managerName")
	}
	var logged strings.Builder
	for _, x := range append(append(e.entries("credential_reference.create"), e.entries("credential_reference.update")...), e.entries("credential_reference.delete")...) {
		for k, v := range x.Details {
			logged.WriteString(k + "=" + toString(v) + " ")
		}
	}
	for _, leak := range []string{"Customers", "7f3c", "fw01", "vault.example.com", "Owner", "Perimeter", "Firewall"} {
		if strings.Contains(logged.String(), leak) {
			t.Errorf("the audit log holds %q: %s", leak, logged.String())
		}
	}

	// A secret in the notes warns like one in a page; only new lines warn.
	_, err = e.svc.UpdateReference(e.ctx, tech, x.ID, docs.ReferencePatch{Notes: ptr("Owner: IT lead\nbackup password: hunter2-hunter2")})
	wantSecretLines(t, err, "notes", 2)
	if _, err := e.svc.UpdateReference(e.ctx, tech, x.ID, docs.ReferencePatch{Notes: ptr("Owner: IT lead\nbackup password: hunter2-hunter2"), AcknowledgeSecrets: true}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.UpdateReference(e.ctx, tech, x.ID, docs.ReferencePatch{Notes: ptr("Owner: IT lead\nbackup password: hunter2-hunter2\nsecond line")}); err != nil {
		t.Fatalf("an acknowledged line raised again: %v", err)
	}
	_, err = e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "Another", Manager: "keeper", Notes: "token = abcdef123456"})
	wantSecretLines(t, err, "create", 1)
	if find("hunter2") != 0 {
		t.Error("a secret line was searchable")
	}

	// Delete.
	if err := e.svc.DeleteReference(e.ctx, tech, x.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.GetReference(e.ctx, tech, x.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("after delete: %v", err)
	}
	if n := e.count(`SELECT count(*) FROM doc_search_terms WHERE reference_id = $1`, x.ID); n != 0 {
		t.Errorf("%d terms left", n)
	}
	if find("gateway") != 0 {
		t.Error("a deleted reference is found")
	}
	if n := len(e.entries("credential_reference.delete")); n != 1 {
		t.Errorf("%d delete records", n)
	}
	// References go with their site, and links with their asset.
	if _, err := super.Exec(e.ctx, `DELETE FROM sites WHERE id = $1`, e.hq); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM credential_references WHERE site_id IS NOT NULL`); n != 0 {
		t.Errorf("%d references of a deleted site", n)
	}
}

func toString(v any) string {
	b, _ := json.Marshal(v)
	return string(b)
}
