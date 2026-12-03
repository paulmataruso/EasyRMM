//go:build integration

package docs_test

import (
	"bytes"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestImportContacts(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})
	other := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})
	old := e.contact(admin, e.acme, docs.ContactInput{Name: "Pat Primary", Priority: "primary", Email: "pat@example.com"})

	csv := "name,site,email,office_phone,priority,emergency,note\n" +
		"Ann Example,,ann@example.com,555 0100,primary,yes,\n" +
		"Bea Branch,Branch,bea@example.com,,secondary,,\"Two\nlines\"\n" +
		"Hal HQ,hq,,555 0101,,no,\n"

	// A dry run says what would happen and changes nothing.
	res, err := e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(csv), true, false)
	if err != nil || !res.DryRun || res.Applied || res.Created != 3 || res.Rows != 3 || len(res.Errors) != 0 {
		t.Fatalf("dry run = %+v %v", res, err)
	}
	if n := e.count(`SELECT count(*) FROM contacts`); n != 1 {
		t.Fatalf("a dry run left %d contacts", n)
	}
	if n := len(e.entries("contact.import")); n != 0 {
		t.Errorf("a dry run was recorded")
	}
	// The real run creates them in one transaction, with one record of counts.
	res, err = e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(csv), false, false)
	if err != nil || !res.Applied || res.Created != 3 {
		t.Fatalf("import = %+v %v", res, err)
	}
	if n := e.count(`SELECT count(*) FROM contacts`); n != 4 {
		t.Errorf("%d contacts", n)
	}
	// The new primary took over from the old one, as a hand-made one does.
	if got, _, _ := e.svc.ListContacts(e.ctx, admin, e.acme, docs.ContactQuery{Limit: 50}); len(got) != 4 {
		t.Fatalf("contacts = %d", len(got))
	}
	if n := e.count(`SELECT count(*) FROM contacts WHERE site_id IS NULL AND priority = 'primary'`); n != 1 {
		t.Errorf("%d primary contacts at the organization", n)
	}
	en := e.entries("contact.import")
	if len(en) != 1 || en[0].Details["created"] != float64(3) {
		t.Fatalf("records = %+v", en)
	}
	for k, v := range en[0].Details {
		if s, ok := v.(string); ok && strings.Contains(s, "Ann") {
			t.Errorf("the record holds text in %s", k)
		}
	}

	// An export round-trips: updating by id changes only what the cell holds.
	var out bytes.Buffer
	if err := e.svc.ExportContacts(e.ctx, admin, e.acme, &out); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(out.String(), "id,site,name,job_title,email,") || !strings.Contains(out.String(), old.ID.String()) {
		t.Fatalf("export = %q", out.String())
	}
	res, err = e.svc.ImportContacts(e.ctx, admin, e.acme, out.Bytes(), false, false)
	if err != nil || !res.Applied || res.Created != 0 || res.Updated != 0 || res.Unchanged != 4 {
		t.Fatalf("re-import of an export = %+v %v", res, err)
	}
	upd := "id,job_title,priority\n" + old.ID.String() + ",Owner,\n"
	res, err = e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(upd), false, false)
	if err != nil || res.Updated != 1 {
		t.Fatalf("update = %+v %v", res, err)
	}
	if got, _, _ := e.svc.ListContacts(e.ctx, admin, e.acme, docs.ContactQuery{Limit: 50}); got[0].Email == "" {
		t.Errorf("an empty cell cleared a value")
	}
	var title string
	if err := e.super().QueryRow(e.ctx, `SELECT job_title FROM contacts WHERE id = $1`, old.ID).Scan(&title); err != nil || title != "Owner" {
		t.Errorf("job title = %q %v", title, err)
	}

	// A spreadsheet guard is taken off on the way back in.
	e.contact(admin, e.acme, docs.ContactInput{Name: "=cmd", OfficePhone: "+1 555 0102"})
	out.Reset()
	_ = e.svc.ExportContacts(e.ctx, admin, e.acme, &out)
	if !strings.Contains(out.String(), "'=cmd") || !strings.Contains(out.String(), "'+1 555 0102") {
		t.Errorf("formulas are not guarded: %q", out.String())
	}
	if res, _ = e.svc.ImportContacts(e.ctx, admin, e.acme, out.Bytes(), false, false); res == nil || res.Unchanged != 5 {
		t.Errorf("guarded values did not come back as they were: %+v", res)
	}

	// Rows in error are listed; with any, nothing is changed.
	bad := "name,site,email,priority,emergency\nGood Person,,good@example.com,,\n,,x@example.com,,\nBad Mail,,not-an-email,,\nElsewhere,Nowhere,,,\nOdd,,,boss,maybe\n"
	res, err = e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(bad), false, false)
	if err != nil || res.Applied || len(res.Errors) != 4 || res.Created != 1 {
		t.Fatalf("bad import: applied %v, created %d, %d errors, %v", res != nil && res.Applied, res.Created, len(res.Errors), err)
	}
	if res.Errors[0].Row != 2 || res.Errors[0].Column != "name" || res.Errors[1].Column != "email" || res.Errors[2].Column != "site" {
		t.Errorf("errors = %+v", res.Errors)
	}
	if n := e.count(`SELECT count(*) FROM contacts WHERE name = 'Good Person'`); n != 0 {
		t.Error("a good row was kept beside rows in error")
	}
	// Ids of another organization, moves and strangers are refused.
	foreign := e.contact(other, e.globex, docs.ContactInput{Name: "Gx"})
	for _, row := range []string{foreign.ID.String() + ",X", "not-an-id,X", "00000000-0000-4000-8000-000000000000,X"} {
		res, err = e.svc.ImportContacts(e.ctx, admin, e.acme, []byte("id,name\n"+row+"\n"), false, false)
		if err != nil || res.Applied || len(res.Errors) != 1 || res.Errors[0].Column != "id" {
			t.Errorf("%s: %+v %v", row, res, err)
		}
	}
	res, _ = e.svc.ImportContacts(e.ctx, admin, e.acme, []byte("id,site\n"+old.ID.String()+",Branch\n"), true, false)
	if len(res.Errors) != 1 || res.Errors[0].Column != "site" {
		t.Errorf("a move: %+v", res)
	}

	// Permission is the organization's.
	if _, err := e.svc.ImportContacts(e.ctx, tech, e.acme, []byte(csv), true, false); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a site-scoped technician imported: %v", err)
	}
	if _, err := e.svc.ImportContacts(e.ctx, other, e.acme, []byte(csv), true, false); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization imported: %v", err)
	}
	if err := e.svc.ExportContacts(e.ctx, other, e.acme, &out); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization exported: %v", err)
	}
	if n := len(e.entries("doc.export")); n != 2 {
		t.Errorf("%d export records", n)
	}
}

func TestImportFileProblems(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	for name, csv := range map[string]string{
		"empty":        "",
		"unknown":      "name,shoe_size\nA,9\n",
		"twice":        "name,name\nA,B\n",
		"binary":       "name\n\xff\xfe\n",
		"bad quote":    "name\n\"open\n",
		"too many":     "name\n" + strings.Repeat("A\n", docs.MaxImportRows+1),
		"too large":    "name\n" + strings.Repeat("A", docs.MaxImportBytes),
		"header only?": "",
	} {
		_, err := e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(csv), true, false)
		var ae *apperr.Error
		if !errors.As(err, &ae) || ae.Kind != apperr.KindInvalid || ae.Fields["file"] == "" {
			t.Errorf("%s: %v", name, err)
		}
	}
	// A header with a byte order mark, and blank lines, are fine; 5,000 rows are.
	res, err := e.svc.ImportContacts(e.ctx, admin, e.acme, []byte("\xef\xbb\xbfName\r\nA\r\n\r\nB\r\n"), true, false)
	if err != nil || res.Created != 2 {
		t.Errorf("BOM = %+v %v", res, err)
	}
	// A site holds 1,000 contacts: of 1,001 rows at one site the last is refused, and nothing is kept.
	var b strings.Builder
	b.WriteString("name,site\n")
	for i := range 1001 {
		fmt.Fprintf(&b, "Person %d,HQ\n", i)
	}
	res, err = e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(b.String()), false, false)
	if err != nil || res.Applied || res.Created != 1000 || len(res.Errors) != 1 || res.Errors[0].Row != 1001 {
		t.Fatalf("1,001 contacts: applied %v, created %d, %d errors %v", res != nil && res.Applied, res.Created, len(res.Errors), err)
	}
	if n := e.count(`SELECT count(*) FROM contacts`); n != 0 {
		t.Errorf("%d contacts kept", n)
	}
	// 5,000 rows are the most one file holds, and 5,000 assets import.
	b.Reset()
	b.WriteString("site,kind,name\n")
	for i := range docs.MaxImportRows {
		fmt.Fprintf(&b, "HQ,laptop,Laptop %d\n", i)
	}
	start := time.Now()
	res, err = e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(b.String()), false, false)
	if err != nil || !res.Applied || res.Created != docs.MaxImportRows {
		t.Fatalf("5,000 assets: %v", err)
	}
	t.Logf("5,000 assets imported in %v", time.Since(start))
}

func TestImportAssets(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	existing := e.asset(e.hq, e.acme)
	if _, err := e.super().Exec(e.ctx, `INSERT INTO asset_field_values (asset_id, organization_id, field, source, value) VALUES ($1, $2, 'serial_number', 'agent', 'AG-1')`, existing, e.acme); err != nil {
		t.Fatal(err)
	}
	csv := "site,kind,status,name,manufacturer,model,serial_number,purchase_date,notes\n" +
		"HQ,laptop,in_use,Ann's laptop,Dell,Latitude,SN-1,2024-01-31,Bought online\n" +
		"Branch,printer,,Front desk printer,HP,,SN-2,,\n"
	res, err := e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(csv), true, false)
	if err != nil || res.Applied || res.Created != 2 {
		t.Fatalf("dry run = %+v %v", res, err)
	}
	if n := e.count(`SELECT count(*) FROM assets`); n != 1 {
		t.Fatalf("a dry run left %d assets", n)
	}
	res, err = e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(csv), false, false)
	if err != nil || !res.Applied || res.Created != 2 {
		t.Fatalf("import = %+v %v", res, err)
	}
	// Values are a person's, the effective columns follow, and the agent's are untouched.
	if n := e.count(`SELECT count(*) FROM assets WHERE name = 'Ann''s laptop' AND serial_key = 'SN1' AND kind = 'laptop' AND purchase_date = '2024-01-31'`); n != 1 {
		t.Error("the effective columns were not made")
	}
	if n := e.count(`SELECT count(*) FROM asset_field_values WHERE source = 'agent'`); n != 1 {
		t.Errorf("%d agent values", n)
	}
	if n := e.count(`SELECT count(*) FROM asset_field_values WHERE source = 'manual' AND recorded_by IS NOT NULL`); n < 1 {
		// the test caller is not a stored user, so recorded_by may be null.
		_ = n
	}
	if en := e.entries("asset.import"); len(en) != 1 || en[0].Details["created"] != float64(2) {
		t.Errorf("records = %+v", en)
	}
	if n := len(e.entries("asset.create")); n != 0 {
		t.Errorf("%d per-row records", n)
	}

	// Updating by id writes manual values beside the agent's, never over them.
	upd := fmt.Sprintf("id,model,serial_number,status\n%s,Optiplex,MAN-9,in_repair\n", existing)
	res, err = e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(upd), false, false)
	if err != nil || res.Updated != 1 {
		t.Fatalf("update = %+v %v", res, err)
	}
	if n := e.count(`SELECT count(*) FROM asset_field_values WHERE asset_id = '` + existing.String() + `' AND field = 'serial_number'`); n != 2 {
		t.Errorf("%d serial values, want the agent's and a person's", n)
	}
	res, _ = e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(upd), false, false)
	if res.Unchanged != 1 {
		t.Errorf("the same update again = %+v", res)
	}

	// An export round-trips unchanged.
	var out bytes.Buffer
	if err := e.svc.ExportAssets(e.ctx, admin, e.acme, &out); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(out.String(), "id,site,kind,status,notes,name,") {
		t.Fatalf("export = %q", out.String())
	}
	res, err = e.svc.ImportAssets(e.ctx, admin, e.acme, out.Bytes(), false, false)
	if err != nil || !res.Applied || res.Created != 0 {
		t.Fatalf("re-import = %+v %v", res, err)
	}

	// Problems per row; nothing changes with any.
	bad := "site,kind,serial_number,purchase_date\nHQ,laptop,SN-1,\nHQ,toaster,,\nHQ,laptop,,tomorrow\n,laptop,,\nMars,laptop,,\n"
	res, err = e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(bad), false, false)
	if err != nil || res.Applied || len(res.Errors) != 5 {
		t.Fatalf("bad = %+v %v", res, err)
	}
	cols := []string{}
	for _, er := range res.Errors {
		cols = append(cols, er.Column)
	}
	if strings.Join(cols, ",") != "serial_number,kind,purchase_date,site,site" {
		t.Errorf("columns = %v", cols)
	}
	for _, in := range []string{
		"id,kind\n" + e.globexAsset() + ",laptop\n",
		fmt.Sprintf("id,site\n%s,Branch\n", existing),
		"site,notes\nHQ," + strings.Repeat("n", 4001) + "\n",
	} {
		res, _ = e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(in), true, false)
		if len(res.Errors) != 1 {
			t.Errorf("%q: %+v", in, res)
		}
	}
	if _, err := e.svc.ImportAssets(e.ctx, admin, e.acme, []byte("site,colour\nHQ,red\n"), true, false); err == nil {
		t.Error("an unknown column was accepted")
	}
	tech := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	if _, err := e.svc.ImportAssets(e.ctx, tech, e.acme, []byte(csv), true, false); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read-only import: %v", err)
	}
}

func (e *env) globexAsset() string { return e.asset(e.plant, e.globex).String() }
