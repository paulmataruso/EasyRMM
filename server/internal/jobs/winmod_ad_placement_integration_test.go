//go:build integration

package jobs

import (
	"crypto/rand"
	"encoding/json"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/activedirectory"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/roles"
)

// A change goes only to the controller the server chose for the domain
// (ADR-0075 section 3); a read goes to any.
func TestWinmodADChangeGoesToTheChosenController(t *testing.T) {
	f := newFixture(t)
	cat, err := winmod.NewCatalog(roles.Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	mods := modules.New(f.db, audit.New(f.db, time.Now), log)
	f.svc.SetWinmod(cat, mods, sealer)
	place := activedirectory.New(f.db, mods, audit.New(f.db, time.Now))
	f.svc.SetPlacement(place)
	admin := f.user("o@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})

	const sid = "S-1-5-21-1-2-3"
	dc := func(name string, pdc bool) uuid.UUID {
		d := f.winmodDevice(name, "windows")
		f.exec(`UPDATE devices SET roles = '[{"name":"ad_ds","state":"present"}]', agent_heartbeat_seconds = 60 WHERE id = $1`, d)
		primary := "dc2.corp.test"
		if pdc {
			primary = name + ".corp.test"
		}
		st, _ := json.Marshal(map[string]any{"domain": "corp.test", "domainSid": sid, "controller": name + ".corp.test", "pdcEmulator": primary})
		f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'active_directory', 'active_directory.status', '', now(), false, $2)`, d, st)
		return d
	}
	dc1, dc2 := dc("dc1", false), dc("dc2", true)
	unlock := func(d uuid.UUID) error {
		_, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: d, Action: "active_directory.user_unlock",
			Params: json.RawMessage(`{"id":"` + sid + `-1104"}`)})
		return err
	}
	read := func(d uuid.UUID) error {
		_, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: d, Action: "active_directory.group_list"})
		return err
	}

	// dc2 holds the PDC emulator role, so it is the chosen one.
	if e, ok := apperr.As(unlock(dc1)); !ok || e.Code != "not_chosen_controller" || e.Kind != apperr.KindConflict {
		t.Fatalf("a change to a controller that is not chosen: %v", e)
	}
	if n := f.count(`SELECT count(*) FROM jobs`); n != 0 {
		t.Errorf("the refused change made %d jobs", n)
	}
	if err := unlock(dc2); err != nil {
		t.Errorf("a change to the chosen controller: %v", err)
	}
	if err := read(dc1); err != nil {
		t.Errorf("a read on any controller: %v", err)
	}

	// Resuming SYSVOL repairs the computer it runs on, so any controller takes it.
	resume, _ := cat.Lookup("active_directory.sysvol_resume")
	if err := place.CheckPlacement(f.ctx, f.acme, dc1, resume); err != nil {
		t.Errorf("resuming on a controller that is not chosen: %v", err)
	}

	// Pinning the other one moves the choice.
	f.exec(`INSERT INTO ad_domains (organization_id, domain_sid, preferred_device_id) VALUES ($1, $2, $3)`, f.acme, sid, dc1)
	if err := unlock(dc1); err != nil {
		t.Errorf("after the pin: %v", err)
	}
	if e, ok := apperr.As(unlock(dc2)); !ok || e.Code != "not_chosen_controller" {
		t.Errorf("the former choice after the pin: %v", e)
	}
}
