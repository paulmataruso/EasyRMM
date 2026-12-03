//go:build integration

package easypatch

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// TestForceRestart: a restart outside the policy needs its own permission, a confirmation and a reason; it
// restarts whether or not a restart is pending, with a countdown for people signed in, and has its own audit.
func TestForceRestart(t *testing.T) {
	f := newPatching(t)
	ctx := f.ctx
	f.ep.Set(func() { f.e2.IsServer = true })
	orgAdmin := f.user("olga@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	in := ForceRestartInput{DeviceIDs: []uuid.UUID{f.web}, Reason: "A hung service", Confirm: true}

	// Technicians may not force a restart.
	_, err := f.svc.ForceRestart(ctx, f.tech, in)
	wantErr(t, err, apperr.KindForbidden, "")

	bad := in
	bad.Confirm = false
	_, err = f.svc.ForceRestart(ctx, orgAdmin, bad)
	wantField(t, err, "confirm", "Confirm")
	bad = in
	bad.Reason = " "
	_, err = f.svc.ForceRestart(ctx, orgAdmin, bad)
	wantField(t, err, "reason", "Say why")
	bad = in
	bad.CountdownMinutes = new(int)
	_, err = f.svc.ForceRestart(ctx, orgAdmin, bad)
	wantField(t, err, "countdownMinutes", "1 to 60")
	// A server is restarted only when ticked by name.
	bad = in
	bad.DeviceIDs = []uuid.UUID{f.web, f.db}
	_, err = f.svc.ForceRestart(ctx, orgAdmin, bad)
	wantField(t, err, "confirmServers", "db-01")
	if n := len(f.ep.RequestsTo("POST", "/api/v1/endpoints/bulk/restart")); n != 0 {
		t.Fatalf("a refused forced restart sent %d requests", n)
	}

	// No restart is pending on web-01: it restarts anyway, with a countdown.
	res, err := f.svc.ForceRestart(ctx, orgAdmin, in)
	if err != nil || res.Succeeded != 1 {
		t.Fatalf("forced restart: %+v, %v", res, err)
	}
	reqs := f.ep.RequestsTo("POST", "/api/v1/endpoints/bulk/restart")
	if len(reqs) != 1 {
		t.Fatalf("requests: %+v", reqs)
	}
	p := reqs[0].Body["restart"].(map[string]any)
	if p["mode"] != "Countdown" || p["condition"] != "Always" || p["force"] != true {
		t.Fatalf("forced restart's preset: %+v", p)
	}
	if got := f.audits("patch.force_restart"); len(got) != 1 || got[0].Details["reason"] != "A hung service" ||
		got[0].Details["outsidePolicy"] != true || got[0].Details["condition"] != "always" {
		t.Fatalf("audit: %+v", got)
	}
	if got := f.audits("patch.restart"); len(got) != 0 {
		t.Fatalf("a forced restart also recorded as a policy restart: %+v", got)
	}
}
