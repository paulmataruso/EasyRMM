//go:build integration

package app_test

import (
	"net/http"
	"strings"
	"testing"
)

// TestCustomFieldsAndImportAPI drives custom fields and CSV import through
// the console API (ADR-0066, slice 6).
func TestCustomFieldsAndImportAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ"}, &hq)

	type field struct {
		ID        string  `json:"id"`
		Key       string  `json:"key"`
		Shared    bool    `json:"shared"`
		CanManage bool    `json:"canManage"`
		Value     *string `json:"value"`
	}
	var shared, own field
	admin.expect(http.StatusCreated, "POST", "/api/v1/custom-fields", map[string]any{"subject": "site", "label": "Alarm code word", "key": "alarm", "type": "text"}, &shared)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/custom-fields",
		map[string]any{"subject": "site", "label": "Opened", "key": "opened", "type": "date", "required": false, "position": 1}, &own)
	if !shared.Shared || own.Shared || !own.CanManage {
		t.Fatalf("fields %+v %+v", shared, own)
	}
	wantStatus(t, admin.do("POST", "/api/v1/organizations/"+acme+"/custom-fields", map[string]any{"subject": "site", "label": "Again", "key": "alarm", "type": "text"}), http.StatusConflict, "key_in_use")
	wantStatus(t, admin.do("POST", "/api/v1/custom-fields", map[string]any{"subject": "site", "label": "Bad", "key": "Bad Key", "type": "text"}), http.StatusUnprocessableEntity, "validation_failed")
	var list struct {
		Items []field `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/custom-fields", nil, &list)
	if len(list.Items) != 1 {
		t.Fatalf("shared %+v", list)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/organizations/"+acme+"/custom-fields", nil, &list)
	if len(list.Items) != 2 {
		t.Fatalf("acme's %+v", list)
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/custom-fields/"+own.ID, map[string]any{"label": "Opened on", "position": 0}, &own)

	// Values.
	// Values are set through the record's own PATCH: a refused value changes nothing.
	admin.expect(http.StatusOK, "PATCH", "/api/v1/sites/"+hq.ID, map[string]any{"customFields": map[string]any{"opened": "2021-05-01", "alarm": "swordfish"}}, nil)
	admin.expect(http.StatusOK, "GET", "/api/v1/custom-field-values?subject=site:"+hq.ID, nil, &list)
	if len(list.Items) != 2 || list.Items[0].Value == nil {
		t.Fatalf("values %+v", list)
	}
	wantStatus(t, admin.do("PATCH", "/api/v1/sites/"+hq.ID, map[string]any{"customFields": map[string]any{"opened": "someday", "alarm": "changed"}}), http.StatusUnprocessableEntity, "validation_failed")
	admin.expect(http.StatusOK, "GET", "/api/v1/custom-field-values?subject=site:"+hq.ID, nil, &list)
	for _, f := range list.Items {
		if f.Value != nil && *f.Value == "changed" {
			t.Fatalf("a refused PATCH changed a value: %+v", list)
		}
	}
	// The old route is gone, and the values are searched.
	if r := admin.do("PUT", "/api/v1/custom-field-values?subject=site:"+hq.ID, map[string]any{"values": map[string]any{}}); r.status != http.StatusMethodNotAllowed && r.status != http.StatusNotFound {
		t.Errorf("the old PUT route answers %d", r.status)
	}
	var found struct {
		Hits []struct {
			Kind    string `json:"kind"`
			Subject string `json:"subject"`
		} `json:"hits"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/search?q=swordfish", nil, &found)
	if len(found.Hits) != 1 || found.Hits[0].Kind != "field" || found.Hits[0].Subject != "site:"+hq.ID {
		t.Fatalf("search for a custom field value: %+v", found)
	}
	wantStatus(t, admin.do("GET", "/api/v1/custom-field-values?subject=planet:"+hq.ID, nil), http.StatusUnprocessableEntity, "validation_failed")
	admin.expect(http.StatusOK, "GET", "/api/v1/custom-field-values?subject=organization:"+acme, nil, &list)

	// Import: a dry run, the real run, the export, and the refusals.
	csv := "name,site,email,priority\nAnn Example,HQ,ann@example.com,primary\nBea,,bea@example.com,\n"
	do := func(path, body string) response {
		return admin.do("POST", path, nil, rawBody("contacts.csv", []byte(body)))
	}
	var res struct {
		DryRun  bool `json:"dryRun"`
		Applied bool `json:"applied"`
		Created int  `json:"created"`
		Errors  []struct {
			Row int `json:"row"`
		} `json:"errors"`
	}
	r := do("/api/v1/organizations/"+acme+"/contacts/import", csv)
	r.decode(t, &res)
	if r.status != http.StatusOK || !res.DryRun || res.Applied || res.Created != 2 {
		t.Fatalf("dry run %d %s", r.status, r.body)
	}
	r = do("/api/v1/organizations/"+acme+"/contacts/import?dryRun=false", csv)
	res.Created = 0
	r.decode(t, &res)
	if r.status != http.StatusOK || !res.Applied || res.Created != 2 {
		t.Fatalf("import %d %s", r.status, r.body)
	}
	r = do("/api/v1/organizations/"+acme+"/contacts/import?dryRun=false", "name,email\n,x@example.com\n")
	res.Errors = nil
	r.decode(t, &res)
	if res.Applied || len(res.Errors) != 1 || res.Errors[0].Row != 1 {
		t.Fatalf("bad import %d %s", r.status, r.body)
	}
	wantStatus(t, do("/api/v1/organizations/"+acme+"/contacts/import", "shoe\n9\n"), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, do("/api/v1/organizations/"+acme+"/contacts/import?dryRun=maybe", csv), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, do("/api/v1/organizations/"+acme+"/contacts/import", strings.Repeat("a", 5<<20+1)), http.StatusRequestEntityTooLarge, "file_too_large")
	r = do("/api/v1/organizations/"+acme+"/assets/import?dryRun=false", "site,kind,name,serial_number\nHQ,laptop,Ann's laptop,SN-1\n")
	r.decode(t, &res)
	if r.status != http.StatusOK || !res.Applied {
		t.Fatalf("asset import %d %s", r.status, r.body)
	}
	for _, kind := range []string{"contacts", "assets"} {
		r = admin.do("GET", "/api/v1/organizations/"+acme+"/"+kind+"/export", nil)
		if r.status != http.StatusOK || !strings.HasPrefix(r.header.Get("Content-Type"), "text/csv") || !strings.Contains(r.header.Get("Content-Disposition"), kind+".csv") ||
			!strings.HasPrefix(string(r.body), "id,site,") {
			t.Errorf("%s export %d %q", kind, r.status, r.header)
		}
	}

	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/custom-fields/"+own.ID, nil, nil)
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/custom-fields/"+shared.ID, nil, nil)
}
