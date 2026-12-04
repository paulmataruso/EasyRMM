//go:build integration

package engine_test

import (
	"context"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/engine"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// chosenFake is the Active Directory module's choice of controller, which the server wires in.
type chosenFake []uuid.UUID

func (c chosenFake) Chosen(context.Context, uuid.UUID) ([]uuid.UUID, error) { return c, nil }

// The winmod executor reads the result a module stored, for the controller chosen for the domain, and judges one fact
// of it; a computer that is not chosen has no such result (ADR-0078, section 4).
func TestScanReadsTheWinmodControlsOfTheChosenController(t *testing.T) {
	f := newFixture(t).loaded()
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	dc1 := f.device(f.acme, f.hq, "DC1", "windows")
	dc2 := f.device(f.acme, f.hq, "DC2", "windows")
	f.store(dc1, "dc", "in_place", `{}`)
	f.store(dc2, "dc", "in_place", `{}`)
	f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data)
		VALUES ($1, 'active_directory', 'active_directory.health_read', '', now() - interval '2 hours',
		'{"checks":[{"name":"fsmo","state":"critical"},{"name":"services","state":"ok"}]}'::jsonb)`, dc1)

	// With no source of controllers the winmod controls are not read.
	sc, err := f.svc.StartScan(f.ctx, tech, f.acme, engine.ScanInput{Profile: "win-domain-controller"})
	if err != nil {
		t.Fatal(err)
	}
	if got := f.results(sc.ID, dc1); got["win.ad.fsmo-roles"] != "" {
		t.Fatalf("a winmod control was read without a chosen controller: %v", got)
	}

	f.svc.SetControllers(chosenFake{dc1})
	sc, err = f.svc.StartScan(f.ctx, tech, f.acme, engine.ScanInput{Profile: "win-domain-controller"})
	if err != nil {
		t.Fatal(err)
	}
	if sc.State != "done" {
		t.Fatalf("scan state %s", sc.State)
	}
	got := f.results(sc.ID, dc1)
	if got["win.ad.fsmo-roles"] != "not_in_place" || got["win.ad.services-running"] != "in_place" {
		t.Errorf("winmod results on the chosen controller: %v", got)
	}
	if got := f.results(sc.ID, dc2); got["win.ad.fsmo-roles"] != "" {
		t.Errorf("a controller that was not chosen has a winmod result: %v", got)
	}
	// The result is stamped with when the module read it, not when the scan ran.
	if f.n(`SELECT count(*) FROM compliance_results_history WHERE scan_id = $1 AND control_id = 'win.ad.fsmo-roles' AND checked_at < now() - interval '1 hour'`, sc.ID) != 1 {
		t.Error("the result does not carry the module's read time")
	}
	if f.n(`SELECT count(*) FROM jobs`) != 0 {
		t.Error("reading a stored result made a job")
	}

	// A module that has not read yet is unknown, never passing.
	f.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1`, dc1)
	sc, err = f.svc.StartScan(f.ctx, tech, f.acme, engine.ScanInput{Profile: "win-domain-controller"})
	if err != nil {
		t.Fatal(err)
	}
	if got := f.results(sc.ID, dc1); got["win.ad.fsmo-roles"] != "unknown" {
		t.Errorf("a result the module has not stored: %v", got["win.ad.fsmo-roles"])
	}
}
