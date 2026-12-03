//go:build integration

package app_test

import (
	"net/http"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// TestEventlogManageAPI: the endpoint that changes a Windows event log
// (ADR-0068, slices 4 and 6) refuses what it must at the door: no session, an
// operation it does not know, a channel it cannot name, a person who may not
// change logs and a device that is not there. The change itself is tested in
// the jobs package.
func TestEventlogManageAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	accepts := []string{agentproto.CapJobPwsh, agentproto.CapJobParams, agentproto.CapJobStructured, agentproto.CapBuiltin("eventlog", 1), agentproto.CapBuiltin("eventlog", 2)}
	pc := windowsAt(t, h, admin, hq.ID, "win-01", accepts)
	invite(t, h, admin, "rory@acme.example", []map[string]any{{"role": "read_only", "organizationId": acme}})
	viewer := h.client()
	viewer.signIn("rory@acme.example", "a long and unusual passphrase", "")

	path := "/api/v1/devices/" + pc.id + "/eventlog/manage"
	wantStatus(t, h.client().do("POST", path, map[string]any{"op": "configure"}), http.StatusUnauthorized, "")
	wantStatus(t, viewer.do("POST", path, map[string]any{"op": "configure", "channel": "System"}), http.StatusForbidden, "forbidden")
	wantStatus(t, admin.do("POST", path, map[string]any{"op": "frobnicate", "channel": "System"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", path, map[string]any{"op": "configure", "channel": "a|b"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/devices/nope/eventlog/manage", map[string]any{"op": "configure", "channel": "System"}), http.StatusNotFound, "not_found")

	// A run that has not started has no live output to tail; one that is not there is not found.
	var run struct {
		RunID string `json:"runId"`
	}
	admin.expect(http.StatusAccepted, "POST", "/api/v1/devices/"+pc.id+"/eventlog", map[string]any{"op": "query", "channels": []string{"System"}, "levels": []int{2}}, &run)
	var live struct {
		Running bool `json:"running"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/job-runs/"+run.RunID+"/live-output", nil, &live)
	if live.Running {
		t.Error("a run that has not started is shown as running")
	}
	wantStatus(t, admin.do("GET", "/api/v1/job-runs/nope/live-output", nil), http.StatusNotFound, "not_found")
	wantStatus(t, h.client().do("GET", "/api/v1/job-runs/"+run.RunID+"/live-output", nil), http.StatusUnauthorized, "")
}
