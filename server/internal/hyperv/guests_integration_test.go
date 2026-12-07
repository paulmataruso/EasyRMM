//go:build integration

package hyperv

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"net/netip"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type gfix struct {
	t   *testing.T
	ctx context.Context
	db  *database.DB
	svc *Guests

	org, org2, site1, site2, siteO2 uuid.UUID
	host, host2, gA, gB, gOther     uuid.UUID
	vm1, vm2                        string

	admin, site2Tech, nobody, otherAdmin, siteAdmin1 access.Caller
	adminID                                          uuid.UUID
}

func (f *gfix) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *gfix) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *gfix) computer(org, site uuid.UUID, name, serial string, macs ...string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	d := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at)
		VALUES ($1, $2, $3, $3, 'windows', $4, now()) RETURNING id`, org, site, name, key)
	var ifs []map[string]any
	for _, m := range macs {
		ifs = append(ifs, map[string]any{"name": "Ethernet", "mac": m})
	}
	data, _ := json.Marshal(map[string]any{"system": map[string]any{"serial": serial}, "interfaces": ifs})
	f.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), $2)`, d, data)
	return d
}

func (f *gfix) caller(email string, as ...rbac.Assignment) access.Caller {
	uid := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(uid, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: uid, Label: email, SourceIP: netip.MustParseAddr("203.0.113.9")})
}

func newGfix(t *testing.T) *gfix {
	t.Helper()
	inst := testdb.New(t)
	f := &gfix{t: t, ctx: context.Background(), db: inst.DB, svc: NewGuests(inst.DB, audit.New(inst.DB, time.Now))}
	f.org = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.site1 = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.org)
	f.site2 = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.org)
	f.org2 = f.id(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	f.siteO2 = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Far') RETURNING id`, f.org2)
	f.host = f.computer(f.org, f.site1, "HV-1", "HOSTSERIAL")
	f.host2 = f.computer(f.org, f.site2, "HV-2", "HOST2SERIAL")
	f.vm1, f.vm2 = uuid.NewString(), uuid.NewString()
	f.gA = f.computer(f.org, f.site1, "web-01", "1234-5678", "00-15-5D-01-02-03")
	// Another organization's computer shows the very same serial and MAC: it never matches.
	f.gB = f.computer(f.org2, f.siteO2, "web-copy", "1234-5678", "00:15:5D:01:02:03")
	f.gOther = f.computer(f.org, f.site1, "mac-only", "ZZZ", "00155D010203")
	f.admin = f.caller("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.org})
	f.adminID = f.admin.Actor.ID
	f.siteAdmin1 = f.caller("sa1@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.org, SiteID: f.site1})
	f.site2Tech = f.caller("tech2@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.org, SiteID: f.site2})
	f.otherAdmin = f.caller("other@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.org2})
	f.nobody = f.caller("nobody@example.com")
	return f
}

// report is what a host's inventory result says.
func (f *gfix) report(host, org, site uuid.UUID, action string, truncated bool, vms ...map[string]any) {
	f.t.Helper()
	key := "vms"
	if action == "hyperv.vm_list" {
		key = "items"
	}
	data, _ := json.Marshal(map[string]any{key: vms, "truncated": truncated, "total": len(vms)})
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return f.svc.Record(f.ctx, tx, action, host, org, site, data) }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *gfix) vm1Report(extra ...map[string]any) {
	f.t.Helper()
	vms := append([]map[string]any{{"id": f.vm1, "name": "web-01", "state": "running", "serial": "1234-5678", "macs": []string{"00155D010203"}}}, extra...)
	f.report(f.host, f.org, f.site1, "hyperv.inventory", false, vms...)
}

func (f *gfix) row(host uuid.UUID, vm string) (state string, guest *uuid.UUID, cands []uuid.UUID, seen time.Time) {
	f.t.Helper()
	err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT link_state, guest_device_id, candidates, seen_at FROM hyperv_guests WHERE host_device_id = $1 AND vm_id = $2`, host, vm).Scan(&state, &guest, &cands, &seen)
	})
	if err != nil {
		f.t.Fatal(err)
	}
	return
}

func okStep() error { return nil }

func TestGuestsAlwaysProposedAndSameOrganizationOnly(t *testing.T) {
	f := newGfix(t)
	f.vm1Report()
	state, guest, cands, _ := f.row(f.host, f.vm1)
	if state != LinkProposed || guest != nil {
		t.Fatalf("a match is proposed, never linked: %s %v", state, guest)
	}
	if len(cands) != 2 {
		t.Fatalf("the serial match and the MAC match in the same organization, not the other organization's computer: %v", cands)
	}
	for _, c := range cands {
		if c == f.gB {
			t.Fatal("another organization's computer matched")
		}
	}
	links, err := f.svc.ForHost(f.ctx, f.admin, f.host)
	if err != nil || len(links) != 1 || links[0].LinkState != LinkProposed || len(links[0].Candidates) != 2 {
		t.Fatalf("host list: %+v %v", links, err)
	}
	if links[0].Candidates[0].Name == "" || len(links[0].Candidates[0].Evidence) == 0 {
		t.Errorf("a proposal carries its evidence: %+v", links[0].Candidates)
	}
}

func TestGuestsSeenAtAtMostHourly(t *testing.T) {
	f := newGfix(t)
	f.vm1Report()
	f.exec(`UPDATE hyperv_guests SET seen_at = now() - interval '30 minutes'`)
	_, _, _, before := f.row(f.host, f.vm1)
	f.vm1Report()
	if _, _, _, after := f.row(f.host, f.vm1); !after.Equal(before) {
		t.Errorf("seen_at rewritten inside the hour: %v -> %v", before, after)
	}
	f.exec(`UPDATE hyperv_guests SET seen_at = now() - interval '2 hours'`)
	_, _, _, before = f.row(f.host, f.vm1)
	f.vm1Report()
	if _, _, _, after := f.row(f.host, f.vm1); !after.After(before) {
		t.Errorf("seen_at not refreshed after the hour: %v -> %v", before, after)
	}
}

func TestGuestsDecideLinkRefuseUnlink(t *testing.T) {
	f := newGfix(t)
	f.vm1Report()
	steps := 0
	step := func() error { steps++; return nil }

	// A link needs hyperv.manage (a Technician only operates), the step-up, and a computer that was proposed.
	tech := f.caller("tech1@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.org, SiteID: f.site1})
	if err := f.svc.Decide(f.ctx, tech, f.host, f.vm1, DecideLink, f.gA, step); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a Technician cannot decide: %v", err)
	}
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideLink, f.gB, step); err == nil {
		t.Error("another organization's computer cannot be linked")
	}
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideLink, f.host2, step); err == nil {
		t.Error("a computer that was not proposed cannot be linked")
	}
	if steps != 0 {
		t.Errorf("no step-up asked for refused requests: %d", steps)
	}
	stepErr := errors.New("step up")
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideLink, f.gA, func() error { return stepErr }); !errors.Is(err, stepErr) {
		t.Errorf("a link needs a step-up: %v", err)
	}
	if st, _, _, _ := f.row(f.host, f.vm1); st != LinkProposed {
		t.Fatalf("a refused step-up changes nothing: %s", st)
	}
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideLink, f.gA, step); err != nil {
		t.Fatal(err)
	}
	st, guest, _, _ := f.row(f.host, f.vm1)
	if st != LinkLinked || guest == nil || *guest != f.gA {
		t.Fatalf("linked: %s %v", st, guest)
	}
	// A later report does not undo it.
	f.vm1Report()
	if st, _, _, _ := f.row(f.host, f.vm1); st != LinkLinked {
		t.Errorf("a report undid the link: %s", st)
	}
	// The same computer is not proposed to another VM; one computer is one VM.
	f.report(f.host, f.org, f.site1, "hyperv.vm_list", false, map[string]any{"id": f.vm2, "name": "web-02", "biosSerial": "1234-5678", "macs": []string{}})
	if st, _, cands, _ := f.row(f.host, f.vm2); st != LinkNone || len(cands) != 0 {
		t.Errorf("a linked computer is offered again: %s %v", st, cands)
	}
	// Unlink is kept: the computer is not proposed again.
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideUnlink, uuid.Nil, step); err != nil {
		t.Fatal(err)
	}
	st, guest, cands, _ := f.row(f.host, f.vm1)
	if guest != nil || st != LinkProposed || len(cands) != 1 || cands[0] != f.gOther {
		t.Fatalf("after unlink: %s %v %v", st, guest, cands)
	}
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideUnlink, uuid.Nil, step); err == nil {
		t.Error("unlinking a VM that is not linked")
	}
	// Not this device for the last one: refused is not re-proposed.
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideRefuse, f.gOther, step); err != nil {
		t.Fatal(err)
	}
	f.vm1Report()
	if st, _, cands, _ := f.row(f.host, f.vm1); st != LinkRefused || len(cands) != 0 {
		t.Errorf("refused is proposed again: %s %v", st, cands)
	}
	var n int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE action IN ('hyperv.guest_link','hyperv.guest_unlink','hyperv.guest_refuse')`).Scan(&n)
	})
	if n != 6 { // link, unlink and refuse, each on the host and on the computer
		t.Errorf("audit rows: %d", n)
	}
}

func TestGuestsVisibility(t *testing.T) {
	f := newGfix(t)
	f.vm1Report()
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideLink, f.gA, okStep); err != nil {
		t.Fatal(err)
	}
	// Another organization sees nothing, and cannot decide.
	if links, err := f.svc.ForHost(f.ctx, f.otherAdmin, f.host); err != nil || len(links) != 0 {
		t.Errorf("another organization's list: %+v %v", links, err)
	}
	if err := f.svc.Decide(f.ctx, f.otherAdmin, f.host, f.vm1, DecideUnlink, uuid.Nil, okStep); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization decides: %v", err)
	}
	if _, err := f.svc.ForOrganization(f.ctx, f.otherAdmin, f.org, nil); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's tab: %v", err)
	}
	if _, err := f.svc.ForGuest(f.ctx, f.otherAdmin, f.gA); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's computer: %v", err)
	}
	if _, err := f.svc.ForOrganization(f.ctx, f.nobody, f.org, nil); err == nil {
		t.Error("a person with no rights reads the tab")
	}
	// A technician of the other site cannot see the host's site, so sees no VM and no link.
	if links, err := f.svc.ForHost(f.ctx, f.site2Tech, f.host); err != nil || len(links) != 0 {
		t.Errorf("site 2 technician: %+v %v", links, err)
	}
	if page, err := f.svc.ForOrganization(f.ctx, f.site2Tech, f.org, nil); err != nil || len(page.Items) != 0 {
		t.Errorf("site 2 technician's tab: %+v %v", page, err)
	}
	// The admin's own pages: the guest sees its VM, and the tab lists it, per site.
	side, err := f.svc.ForGuest(f.ctx, f.admin, f.gA)
	if err != nil || side.Linked == nil || side.Linked.VMName != "web-01" || side.Linked.HostName != "HV-1" {
		t.Fatalf("guest side: %+v %v", side, err)
	}
	page, err := f.svc.ForOrganization(f.ctx, f.admin, f.org, nil)
	if err != nil || len(page.Items) != 1 || page.Items[0].Guest == nil || page.Items[0].Guest.ID != f.gA {
		t.Fatalf("tab: %+v %v", page, err)
	}
	if page, _ := f.svc.ForOrganization(f.ctx, f.admin, f.org, &f.site2); len(page.Items) != 0 {
		t.Errorf("site filter: %+v", page.Items)
	}
	if page, _ := f.svc.ForOrganization(f.ctx, f.siteAdmin1, f.org, &f.site1); len(page.Items) != 1 {
		t.Errorf("site admin's tab: %+v", page.Items)
	}
	// A viewer who may see the host but not the guest computer sees the VM unlinked. A Technician of site 2 gets hyperv rights on host 2
	// only; here the guest (site 1) is hidden from a person with rights at the host's site but not the guest's.
	f.exec(`UPDATE devices SET site_id = $2 WHERE id = $1`, f.gA, f.site2)
	f.exec(`UPDATE hyperv_guests SET guest_device_id = $1`, f.gA)
	viewer := f.caller("hvonly@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.org, SiteID: f.site1})
	links, err := f.svc.ForHost(f.ctx, viewer, f.host)
	if err != nil || len(links) != 1 || links[0].Guest != nil || links[0].LinkState == LinkLinked {
		t.Errorf("a viewer who cannot see the computer sees no link: %+v %v", links, err)
	}
	// RLS itself: a scope of another organization reads no row, even with a direct query.
	var n int
	if err := f.db.ReadTx(f.ctx, f.otherAdmin.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM hyperv_guests`).Scan(&n)
	}); err != nil || n != 0 {
		t.Errorf("RLS: %d %v", n, err)
	}
	err = f.db.InTx(f.ctx, f.otherAdmin.Scope, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id) VALUES ($1, $2, $3, $4)`, f.host, uuid.NewString(), f.org, f.site1)
		return err
	})
	if !database.IsRLSViolation(err) {
		t.Errorf("RLS write: %v", err)
	}
}

func TestGuestsForGuestProposal(t *testing.T) {
	f := newGfix(t)
	f.vm1Report()
	side, err := f.svc.ForGuest(f.ctx, f.admin, f.gA)
	if err != nil || side.Linked != nil || len(side.Proposed) != 1 || len(side.Proposed[0].Candidates) != 1 || side.Proposed[0].Candidates[0].ID != f.gA {
		t.Fatalf("the proposal on the computer's own page: %+v %v", side, err)
	}
}

func TestGuestsPurgeAndMoves(t *testing.T) {
	f := newGfix(t)
	f.vm1Report(map[string]any{"id": f.vm2, "name": "old", "serial": "QQQ"})
	f.exec(`UPDATE hyperv_guests SET seen_at = now() - interval '8 days'`)
	// A partial report (VM list, or a truncated inventory) removes nothing.
	f.report(f.host, f.org, f.site1, "hyperv.vm_list", false, map[string]any{"id": f.vm1, "name": "web-01"})
	f.report(f.host, f.org, f.site1, "hyperv.inventory", true, map[string]any{"id": f.vm1, "name": "web-01"})
	if st, _, _, _ := f.row(f.host, f.vm2); st == "" {
		t.Fatal("row missing")
	}
	// A whole inventory without the VM, with no sighting for seven days: gone. The VM it lists stays.
	f.report(f.host, f.org, f.site1, "hyperv.inventory", false, map[string]any{"id": f.vm1, "name": "web-01"})
	var n int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM hyperv_guests WHERE host_device_id = $1`, f.host).Scan(&n)
	})
	if n != 1 {
		t.Errorf("rows after purge: %d", n)
	}
	// Link, then the host moves to another organization: the link does not follow.
	f.vm1Report()
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideLink, f.gA, okStep); err != nil {
		t.Fatal(err)
	}
	f.report(f.host, f.org2, f.siteO2, "hyperv.inventory", false, map[string]any{"id": f.vm1, "name": "web-01", "serial": "1234-5678"})
	st, guest, cands, _ := f.row(f.host, f.vm1)
	if guest != nil || st != LinkProposed || len(cands) != 1 || cands[0] != f.gB {
		t.Errorf("after the move: %s %v %v", st, guest, cands)
	}
	// A deleted computer leaves the VM unlinked.
	f.exec(`DELETE FROM hyperv_guests`)
	f.vm1Report()
	if err := f.svc.Decide(f.ctx, f.admin, f.host, f.vm1, DecideLink, f.gA, okStep); err != nil {
		t.Fatal(err)
	}
	f.exec(`DELETE FROM devices WHERE id = $1`, f.gA)
	if st, guest, _, _ := f.row(f.host, f.vm1); guest != nil || st != LinkLinked {
		t.Fatalf("a deleted computer: %s %v", st, guest)
	}
	f.vm1Report()
	if st, guest, _, _ := f.row(f.host, f.vm1); guest != nil || st == LinkLinked {
		t.Errorf("the next report unlinks it: %s %v", st, guest)
	}
}

func TestGuestsUnreadableResultChangesNothing(t *testing.T) {
	f := newGfix(t)
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.Record(f.ctx, tx, "hyperv.inventory", f.host, f.org, f.site1, []byte(`{`))
	}); err != nil {
		t.Fatal(err)
	}
}
