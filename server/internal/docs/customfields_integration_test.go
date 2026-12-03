//go:build integration

package docs_test

import (
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// setValues sets values the way a subject's PATCH does: checked, then written.
func (e *env) setValues(c access.Caller, kind string, id uuid.UUID, v map[string]*string) ([]docs.FieldValue, error) {
	fc, err := e.svc.PrepareFieldValues(e.ctx, c, kind, id, v)
	if err != nil {
		return nil, err
	}
	if err := fc.Apply(e.ctx, c); err != nil {
		return nil, err
	}
	return e.svc.GetFieldValues(e.ctx, c, kind, id)
}

func TestCustomFieldDefinitions(t *testing.T) {
	e := newEnv(t)
	root := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})

	// A shared definition is the platform's: only settings.manage makes one.
	shared, err := e.svc.CreateField(e.ctx, root, nil, docs.FieldDefInput{Subject: "asset", Label: "Cost centre", Key: "cost_centre", Type: "text", AssetKinds: []string{"laptop"}})
	if err != nil || !shared.Shared || !shared.CanManage {
		t.Fatalf("shared = %+v %v", shared, err)
	}
	if _, err := e.svc.CreateField(e.ctx, admin, nil, docs.FieldDefInput{Subject: "site", Label: "X", Key: "x", Type: "text"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("an organization administrator made a shared field: %v", err)
	}
	// An organization's own: org.manage there, not a technician, not another organization.
	mine, err := e.svc.CreateField(e.ctx, admin, &e.acme, docs.FieldDefInput{Subject: "contact", Label: "Birthday", Key: "birthday", Type: "date", Position: 2})
	if err != nil || mine.Shared || *mine.OrganizationID != e.acme {
		t.Fatalf("own = %+v %v", mine, err)
	}
	if _, err := e.svc.CreateField(e.ctx, tech, &e.acme, docs.FieldDefInput{Subject: "contact", Label: "X", Key: "x", Type: "text"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a technician made a field: %v", err)
	}
	if _, err := e.svc.CreateField(e.ctx, other, &e.acme, docs.FieldDefInput{Subject: "contact", Label: "X", Key: "x", Type: "text"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization made a field: %v", err)
	}
	choice, err := e.svc.CreateField(e.ctx, admin, &e.acme, docs.FieldDefInput{Subject: "organization", Label: "Tier", Key: "tier", Type: "choice", Choices: []string{"Gold", " Silver ", "Gold", ""}, Required: true})
	if err != nil || strings.Join(choice.Choices, ",") != "Gold,Silver" {
		t.Fatalf("choice = %+v %v", choice, err)
	}
	for _, bad := range []docs.FieldDefInput{
		{Subject: "site", Label: "", Key: "a", Type: "text"}, {Subject: "device", Label: "A", Key: "a", Type: "text"}, {Subject: "site", Label: "A", Key: "Bad Key", Type: "text"},
		{Subject: "site", Label: "A", Key: "a", Type: "secret"}, {Subject: "site", Label: "A", Key: "a", Type: "choice"},
		{Subject: "asset", Label: "A", Key: "a", Type: "text", AssetKinds: []string{"toaster"}},
	} {
		if _, err := e.svc.CreateField(e.ctx, admin, &e.acme, bad); err == nil {
			t.Errorf("accepted %+v", bad)
		}
	}
	// A key is one thing: not twice, and not a shared key again in an organization.
	if _, err := e.svc.CreateField(e.ctx, admin, &e.acme, docs.FieldDefInput{Subject: "contact", Label: "Again", Key: "birthday", Type: "text"}); !isConflict(err, "key_in_use") {
		t.Errorf("duplicate key: %v", err)
	}
	if _, err := e.svc.CreateField(e.ctx, admin, &e.acme, docs.FieldDefInput{Subject: "asset", Label: "Mine", Key: "cost_centre", Type: "text"}); !isConflict(err, "key_in_use") {
		t.Errorf("a shared key reused: %v", err)
	}
	if _, err := e.svc.CreateField(e.ctx, root, nil, docs.FieldDefInput{Subject: "contact", Label: "Shared birthday", Key: "birthday", Type: "text"}); !isConflict(err, "key_in_use") {
		t.Errorf("a shared key over an organization's: %v", err)
	}

	// Who reads what: the shared ones everywhere, an organization's own only there.
	list, err := e.svc.ListFields(e.ctx, admin, e.acme)
	if err != nil || len(list) != 3 {
		t.Fatalf("acme's fields = %+v %v", list, err)
	}
	gx, err := e.svc.ListFields(e.ctx, other, e.globex)
	if err != nil || len(gx) != 1 || !gx[0].Shared || gx[0].CanManage {
		t.Fatalf("globex's fields = %+v %v", gx, err)
	}
	if _, err := e.svc.ListFields(e.ctx, other, e.acme); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's list: %v", err)
	}
	if sh, err := e.svc.ListSharedFields(e.ctx, tech); err != nil || len(sh) != 1 {
		t.Errorf("shared for a technician = %v %v", sh, err)
	}

	// Changing: label, choices, requirement; never the key or type.
	up, err := e.svc.UpdateField(e.ctx, admin, mine.ID, docs.FieldDefInput{Label: "Birth date", Key: "changed", Type: "text", Subject: "site", Required: true, Position: 1})
	if err != nil || up.Label != "Birth date" || up.Key != "birthday" || up.Type != "date" || up.Subject != "contact" || !up.Required {
		t.Fatalf("updated = %+v %v", up, err)
	}
	if _, err := e.svc.UpdateField(e.ctx, admin, shared.ID, docs.FieldDefInput{Label: "x"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("an organization administrator changed a shared field: %v", err)
	}
	if err := e.svc.DeleteField(e.ctx, other, mine.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization deleted a field: %v", err)
	}
	if err := e.svc.DeleteField(e.ctx, admin, choice.ID); err != nil {
		t.Fatal(err)
	}
	if n := len(e.entries("custom_field.create")); n != 3 {
		t.Errorf("%d create records, want 3", n)
	}
	for _, en := range e.entries("custom_field") {
		for k, v := range en.Details {
			if s, _ := v.(string); strings.Contains(s, "Gold") || strings.Contains(s, "Birth") || strings.Contains(s, "centre") {
				t.Errorf("%s holds a label in %s", en.Action, k)
			}
		}
	}
}

func TestCustomFieldValues(t *testing.T) {
	e := newEnv(t)
	root := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	ro := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	hqTech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})
	mk := func(org *uuid.UUID, in docs.FieldDefInput) docs.FieldDef {
		d, err := e.svc.CreateField(e.ctx, root, org, in)
		if err != nil {
			t.Fatal(err)
		}
		return *d
	}
	mk(nil, docs.FieldDefInput{Subject: "asset", Label: "Cost centre", Key: "cost_centre", Type: "text", AssetKinds: []string{"laptop"}})
	mk(&e.acme, docs.FieldDefInput{Subject: "asset", Label: "Rack units", Key: "rack_units", Type: "number"})
	mk(&e.acme, docs.FieldDefInput{Subject: "site", Label: "Opened", Key: "opened", Type: "date"})
	mk(&e.acme, docs.FieldDefInput{Subject: "site", Label: "Wi-Fi portal", Key: "portal", Type: "url"})
	mk(&e.acme, docs.FieldDefInput{Subject: "site", Label: "Alarm", Key: "alarm", Type: "boolean"})
	mk(&e.acme, docs.FieldDefInput{Subject: "organization", Label: "Tier", Key: "tier", Type: "choice", Choices: []string{"Gold", "Silver"}, Required: true})
	mk(&e.acme, docs.FieldDefInput{Subject: "contact", Label: "Nickname", Key: "nickname", Type: "text"})
	pt := func(s string) *string { return &s }

	// The organization's own value, a required choice.
	vals, err := e.setValues(admin, "organization", e.acme, map[string]*string{"tier": pt("Gold")})
	if err != nil || len(vals) != 1 || vals[0].Value == nil || *vals[0].Value != "Gold" || !vals[0].CanManage {
		t.Fatalf("organization values = %+v %v", vals, err)
	}
	if _, err := e.setValues(admin, "organization", e.acme, map[string]*string{"tier": pt("Bronze")}); err == nil {
		t.Error("a choice outside the list was accepted")
	}
	if _, err := e.setValues(admin, "organization", e.acme, map[string]*string{"tier": nil}); err == nil {
		t.Error("a required field was cleared")
	}

	// A site: each type normalizes, and nothing is written if one is refused.
	vals, err = e.setValues(admin, "site", e.hq, map[string]*string{"opened": pt("2020-02-29"), "portal": pt("wifi.example.com/login"), "alarm": pt("Yes")})
	if err != nil || len(vals) != 3 {
		t.Fatalf("site values = %+v %v", vals, err)
	}
	got := map[string]string{}
	for _, v := range vals {
		if v.Value != nil {
			got[v.Key] = *v.Value
		}
	}
	if got["opened"] != "2020-02-29" || got["portal"] != "https://wifi.example.com/login" || got["alarm"] != "true" {
		t.Errorf("stored = %v", got)
	}
	_, err = e.setValues(admin, "site", e.hq, map[string]*string{"opened": pt("2021-02-30"), "alarm": pt("no")})
	if err == nil || len(e.entries("custom_field.values_update")) != 2 {
		t.Errorf("a refused set: %v (%d records)", err, len(e.entries("custom_field.values_update")))
	}
	again, _ := e.svc.GetFieldValues(e.ctx, admin, "site", e.hq)
	for _, v := range again {
		if v.Key == "alarm" && *v.Value != "true" {
			t.Error("one value was written beside a refused one")
		}
	}
	// Clearing removes the value; an unknown key is refused.
	vals, err = e.setValues(admin, "site", e.hq, map[string]*string{"alarm": nil})
	if err != nil || e.count(`SELECT count(*) FROM custom_field_values WHERE site_id IS NOT NULL`) != 2 {
		t.Errorf("clearing: %v", err)
	}
	if _, err := e.setValues(admin, "site", e.hq, map[string]*string{"nope": pt("x")}); err == nil {
		t.Error("an unknown key was accepted")
	}

	// An asset sees the shared field only for its kind.
	laptop := e.asset(e.hq, e.acme)
	if _, err := e.super().Exec(e.ctx, `UPDATE assets SET kind = 'laptop' WHERE id = $1`, laptop); err != nil {
		t.Fatal(err)
	}
	router := e.asset(e.hq, e.acme)
	av, _ := e.svc.GetFieldValues(e.ctx, admin, "asset", laptop)
	rv, _ := e.svc.GetFieldValues(e.ctx, admin, "asset", router)
	if len(av) != 2 || len(rv) != 1 || rv[0].Key != "rack_units" {
		t.Errorf("asset fields: laptop %d, router %d (%+v)", len(av), len(rv), rv)
	}
	if _, err := e.setValues(admin, "asset", router, map[string]*string{"cost_centre": pt("A1")}); err == nil {
		t.Error("a laptop's field was set on a router")
	}
	num, err := e.setValues(admin, "asset", router, map[string]*string{"rack_units": pt(" 04.50 ")})
	if err != nil || *num[0].Value != "4.5" {
		t.Errorf("number = %v %v", num, err)
	}
	for _, bad := range []string{"abc", "NaN", "1e999", "0x10", "1_000"} {
		if _, err := e.setValues(admin, "asset", router, map[string]*string{"rack_units": pt(bad)}); err == nil {
			t.Errorf("number %q accepted", bad)
		}
	}

	// A contact.
	ct := e.contact(admin, e.acme, docs.ContactInput{SiteID: &e.hq, Name: "Ann"})
	if _, err := e.setValues(hqTech, "contact", ct.ID, map[string]*string{"nickname": pt("Annie")}); err != nil {
		t.Errorf("a site-scoped technician at their site: %v", err)
	}
	orgContact := e.contact(admin, e.acme, docs.ContactInput{Name: "Org person"})
	if _, err := e.svc.GetFieldValues(e.ctx, hqTech, "contact", orgContact.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a site-scoped technician read an organization contact's fields: %v", err)
	}
	// Read-only people read and cannot write; others see nothing.
	rov, err := e.svc.GetFieldValues(e.ctx, ro, "site", e.hq)
	if err != nil || len(rov) != 3 || rov[0].CanManage {
		t.Errorf("read-only read = %+v %v", rov, err)
	}
	if _, err := e.setValues(ro, "site", e.hq, map[string]*string{"alarm": pt("yes")}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read-only write: %v", err)
	}
	other := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})
	if _, err := e.svc.GetFieldValues(e.ctx, other, "site", e.hq); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization read: %v", err)
	}
	// The database keeps a value inside its organization, whatever the server asks.
	var fid uuid.UUID
	if err := e.super().QueryRow(e.ctx, `SELECT id FROM custom_field_definitions WHERE key = 'opened'`).Scan(&fid); err != nil {
		t.Fatal(err)
	}
	if _, err := e.super().Exec(e.ctx, `INSERT INTO custom_field_values (field_id, organization_id, site_id, value) VALUES ($1, $2, $3, 'x')`, fid, e.globex, e.hq); err == nil {
		t.Error("the database took a site of another organization")
	}
	// Deleting a definition takes its values; no record holds a value.
	for _, en := range e.entries("custom_field") {
		for k, v := range en.Details {
			if s, _ := v.(string); strings.Contains(s, "Annie") || strings.Contains(s, "wifi") || strings.Contains(s, "Gold") {
				t.Errorf("%s holds a value in %s", en.Action, k)
			}
		}
	}
	if err := e.svc.DeleteField(e.ctx, admin, fid); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM custom_field_values WHERE field_id = '` + fid.String() + `'`); n != 0 {
		t.Errorf("%d values of a deleted field", n)
	}
}

func TestNormalizeFieldValue(t *testing.T) {
	d := func(typ string, choices ...string) docs.FieldDef {
		return docs.FieldDef{Key: "k", Type: typ, Choices: choices}
	}
	for _, tc := range []struct {
		def       docs.FieldDef
		in, want  string
		wantError bool
	}{
		{d("text"), "  hello  ", "hello", false}, {d("text"), strings.Repeat("x", 501), "", true}, {d("text"), "", "", false},
		{d("number"), "1,5", "", true}, {d("number"), "-3.10", "-3.1", false}, {d("number"), "1e3", "1000", false},
		{d("date"), "2024-12-31", "2024-12-31", false}, {d("date"), "31/12/2024", "", true},
		{d("boolean"), "NO", "false", false}, {d("boolean"), "maybe", "", true},
		{d("choice", "A", "B"), "B", "B", false}, {d("choice", "A", "B"), "b", "", true},
		{d("url"), "example.com", "https://example.com", false}, {d("url"), "javascript:alert(1)", "", true}, {d("url"), "ftp://x.example", "", true},
	} {
		got, err := docs.NormalizeFieldValue(tc.def, tc.in)
		if (err != nil) != tc.wantError || got != tc.want {
			t.Errorf("%s %q = %q, %v; want %q (error %v)", tc.def.Type, tc.in, got, err, tc.want, tc.wantError)
		}
	}
}
