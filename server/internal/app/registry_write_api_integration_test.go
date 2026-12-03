//go:build integration

package app_test

import (
	"encoding/base64"
	"net/http"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// TestRegistryWriteEndpoints: the console's endpoints for changing a Windows
// computer's registry (ADR-0067, slices 2 to 7): a change, the list of
// changes, an import with its preview, an undo, the bulk change and its
// undo, the reveal of a masked value, and the removal of kept data. The
// service's rules are tested in the jobs package; this checks that each
// route decodes its body, answers the way the console expects and refuses
// what it must: a person who may not edit, a body of another shape, a run
// that does not exist.
func TestRegistryWriteEndpoints(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	accepts := []string{agentproto.CapJobPwsh, agentproto.CapJobParams, agentproto.CapJobStructured,
		agentproto.CapBuiltin(agentproto.BuiltinRegistry, agentproto.RegistryWriteVersion)}
	pc := windowsAt(t, h, admin, hq.ID, "win-write", accepts)
	invite(t, h, admin, "rory@acme.example", []map[string]any{{"role": "read_only", "organizationId": acme}})
	viewer := h.client()
	viewer.signIn("rory@acme.example", "a long and unusual passphrase", "")
	missing := uuid.NewString()
	base := "/api/v1/devices/" + pc.id

	// A person who may not edit the registry is refused at every route.
	for _, r := range []struct{ method, path string }{
		{"POST", base + "/registry/change"},
		{"POST", base + "/registry/import"},
		{"POST", base + "/registry/import/preview"},
		{"POST", "/api/v1/job-runs/" + missing + "/registry/undo"},
		{"POST", "/api/v1/registry/bulk-change"},
		{"POST", "/api/v1/jobs/" + missing + "/registry/undo-all"},
		{"POST", "/api/v1/registry/masked/" + missing + "/reveal"},
		{"POST", "/api/v1/jobs/" + missing + "/registry/remove-data"},
	} {
		if resp := viewer.do(r.method, r.path, map[string]any{}); resp.status < 400 || resp.status >= 500 {
			t.Errorf("%s %s by a read-only person: status %d", r.method, r.path, resp.status)
		}
	}

	// A change: a key made under software, which asks for no step-up.
	var run struct {
		JobID string `json:"jobId"`
		RunID string `json:"runId"`
	}
	admin.expect(http.StatusAccepted, "POST", base+"/registry/change", map[string]any{
		"hive": "HKLM", "view": "64",
		"items": []map[string]any{{"action": "create_key", "path": []string{"SOFTWARE", "EasyRMMApiTest"}}},
	}, &run)
	if run.RunID == "" {
		t.Fatalf("a change gave no run: %+v", run)
	}
	var changes []map[string]any
	admin.expect(http.StatusOK, "GET", base+"/registry/changes", nil, &changes)

	// A body of another shape, and a path that is not a path, are refused.
	wantStatus(t, admin.do("POST", base+"/registry/change", map[string]any{"bogus": 1}), http.StatusUnprocessableEntity, "")
	if resp := admin.do("POST", base+"/registry/change", map[string]any{"hive": "HKLM", "view": "64", "items": []map[string]any{}}); resp.status < 400 || resp.status >= 500 {
		t.Errorf("a change of nothing: status %d", resp.status)
	}
	if resp := admin.do("POST", base+"/registry/change", "not an object"); resp.status < 400 || resp.status >= 500 {
		t.Errorf("a change that is not an object: status %d", resp.status)
	}

	// An import: the preview says what the file would do, the import itself
	// is one change. A file that is not a .reg file is refused.
	file := base64.StdEncoding.EncodeToString([]byte("Windows Registry Editor Version 5.00\r\n\r\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\EasyRMMApiTest]\r\n\"Answer\"=dword:0000002a\r\n"))
	var preview map[string]any
	admin.expect(http.StatusOK, "POST", base+"/registry/import/preview", map[string]any{"file": file, "view": "64"}, &preview)
	admin.expect(http.StatusAccepted, "POST", base+"/registry/import", map[string]any{"file": file, "view": "64"}, nil)
	for _, p := range []string{"/registry/import/preview", "/registry/import"} {
		if resp := admin.do("POST", base+p, map[string]any{"file": base64.StdEncoding.EncodeToString([]byte("not a registry file")), "view": "64"}); resp.status < 400 || resp.status >= 500 {
			t.Errorf("%s of a file that is not a .reg file: status %d", p, resp.status)
		}
		if resp := admin.do("POST", base+p, map[string]any{"bogus": 1}); resp.status < 400 || resp.status >= 500 {
			t.Errorf("%s with a body of another shape: status %d", p, resp.status)
		}
	}

	// Undo, undo of a whole bulk change, reveal and removal of kept data
	// name runs and values that do not exist, so each answers a refusal and
	// not an error of the server.
	for _, r := range []struct {
		path string
		body any
	}{
		{"/api/v1/job-runs/" + missing + "/registry/undo", map[string]any{"anyway": false}},
		{"/api/v1/job-runs/not-an-id/registry/undo", map[string]any{}},
		{"/api/v1/jobs/" + missing + "/registry/undo-all", map[string]any{}},
		{"/api/v1/registry/masked/" + missing + "/reveal", map[string]any{}},
		{"/api/v1/jobs/" + missing + "/registry/remove-data", map[string]any{}},
		{"/api/v1/registry/bulk-change", map[string]any{"bogus": 1}},
		{"/api/v1/registry/bulk-change", map[string]any{"deviceIds": []string{missing}, "hive": "HKLM", "view": "64",
			"items": []map[string]any{{"action": "create_key", "path": []string{"SOFTWARE", "EasyRMMApiTest"}}}}},
	} {
		if resp := admin.do("POST", r.path, r.body); resp.status < 400 || resp.status >= 500 {
			t.Errorf("POST %s: status %d, want a refusal", r.path, resp.status)
		}
	}
}
