//go:build integration

package app_test

import (
	"net/http"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// TestJobTargetsAPI: the endpoint that counts an organization, site or group
// before a job (ADR-0064, Targets) and the doors of the bulk registry change
// and Undo on all: who may ask, the counts with the reasons, and the second
// factor that a bulk change and its undo need.
func TestJobTargetsAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	accepts := []string{agentproto.CapJobPwsh, agentproto.CapJobParams, agentproto.CapJobStructured, agentproto.CapBuiltin("registry", 1), agentproto.CapBuiltin("registry", 2)}
	pc1 := windowsAt(t, h, admin, hq.ID, "win-01", accepts)
	windowsAt(t, h, admin, hq.ID, "win-02", accepts)
	windowsAt(t, h, admin, hq.ID, "win-old", []string{agentproto.CapJobPwsh})
	invite(t, h, admin, "tess@acme.example", []map[string]any{{"role": "technician", "organizationId": acme, "siteId": hq.ID}})
	tech := h.client()
	tech.signIn("tess@acme.example", "a long and unusual passphrase", "")

	path := "/api/v1/job-targets/preview"
	site := map[string]any{"kind": "site", "id": hq.ID}
	wantStatus(t, h.client().do("POST", path, map[string]any{"selection": site, "purpose": "registry"}), http.StatusUnauthorized, "")
	wantStatus(t, tech.do("POST", path, map[string]any{"selection": site, "purpose": "nothing"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, tech.do("POST", path, map[string]any{"selection": map[string]any{"kind": "site", "id": "00000000-0000-0000-0000-000000000001"}, "purpose": "registry"}), http.StatusUnprocessableEntity, "validation_failed")

	var counts struct {
		Label    string `json:"label"`
		Selected int    `json:"selected"`
		WillRun  int    `json:"willRun"`
		Summary  string `json:"summary"`
		Devices  []struct {
			Name    string `json:"name"`
			WillRun bool   `json:"willRun"`
			Reason  string `json:"reason"`
			Why     string `json:"why"`
		} `json:"devices"`
	}
	tech.expect(http.StatusOK, "POST", path, map[string]any{"selection": site, "purpose": "registry"}, &counts)
	if counts.Label != "Site HQ" || counts.Selected != 3 || counts.WillRun != 2 || !strings.Contains(counts.Summary, "1 has an agent that cannot") {
		t.Errorf("%+v", counts)
	}
	// Each device with what happens to it, in name order.
	if len(counts.Devices) != 3 || counts.Devices[0].Name != "win-01" || !counts.Devices[0].WillRun || counts.Devices[2].Name != "win-old" ||
		counts.Devices[2].WillRun || counts.Devices[2].Reason != "old_agent" || !strings.HasPrefix(counts.Devices[2].Why, "has an agent that cannot") {
		t.Errorf("devices: %+v", counts.Devices)
	}

	// A bulk change and its undo need the second factor, and the number typed.
	change := map[string]any{"selection": site, "hive": "HKLM", "confirmCount": 2,
		"items": []map[string]any{{"action": "create_key", "path": []string{"SOFTWARE", "Vendor"}}}}
	wantStatus(t, h.client().do("POST", "/api/v1/registry/bulk-change", change), http.StatusUnauthorized, "")
	wantStatus(t, tech.do("POST", "/api/v1/registry/bulk-change", change), http.StatusUnauthorized, "step_up_required")
	wantStatus(t, tech.do("POST", "/api/v1/jobs/"+pc1.id+"/registry/undo-all", map[string]any{"confirmCount": 2}), http.StatusUnauthorized, "step_up_required")
}
