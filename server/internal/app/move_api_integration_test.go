//go:build integration

package app_test

import (
	"context"
	"fmt"
	"net/http"
	"slices"
	"sort"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// moveFixture is two organizations: Acme with sites HQ (groups Servers and
// Desks) and Branch (group Tills), and Globex with the site Main.
type moveFixture struct {
	h                                  *harness
	admin                              *client
	acme, globex                       string
	hq, branch, main                   string
	servers, desks, tills, mainServers string
}

func newMoveFixture(t *testing.T) *moveFixture {
	t.Helper()
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	f := &moveFixture{h: h, admin: admin, acme: orgID(t, admin, "Acme")}
	var o idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations", map[string]string{"name": "Globex"}, &o)
	f.globex = o.ID
	site := func(org, name string) string {
		var s idObj
		admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+org+"/sites", map[string]string{"name": name, "timezone": "UTC"}, &s)
		return s.ID
	}
	group := func(site, name string) string {
		var g idObj
		admin.expect(http.StatusCreated, "POST", "/api/v1/sites/"+site+"/device-groups", map[string]string{"name": name}, &g)
		return g.ID
	}
	f.hq, f.branch, f.main = site(f.acme, "HQ"), site(f.acme, "Branch"), site(f.globex, "Main")
	f.servers, f.desks, f.tills, f.mainServers = group(f.hq, "Servers"), group(f.hq, "Desks"), group(f.branch, "Tills"), group(f.main, "Servers")
	return f
}

// device inserts an enrolled device.
func (f *moveFixture) device(t *testing.T, name, org, site string, group *string) string {
	t.Helper()
	var id string
	if err := f.h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `INSERT INTO devices (organization_id, site_id, device_group_id, name, platform, agent_last_seen_at, agent_public_key, enrolled_at)
			VALUES ($1, $2, $3, $4, 'linux', now(), sha256($4::text::bytea), now()) RETURNING id`, org, site, group, name).Scan(&id)
	}); err != nil {
		t.Fatal(err)
	}
	return id
}

type placed struct {
	OrganizationID string  `json:"organizationId"`
	SiteID         string  `json:"siteId"`
	DeviceGroupID  *string `json:"deviceGroupId"`
}

func (f *moveFixture) where(t *testing.T, c *client, id string) placed {
	t.Helper()
	var p placed
	c.expect(http.StatusOK, "GET", "/api/v1/devices/"+id, nil, &p)
	return p
}

func (f *moveFixture) user(t *testing.T, email, role string, scope map[string]any) *client {
	t.Helper()
	a := map[string]any{"role": role}
	for k, v := range scope {
		a[k] = v
	}
	invite(t, f.h, f.admin, email, []map[string]any{a})
	c := f.h.client()
	c.signIn(email, "a long and unusual passphrase", "")
	return c
}

func (f *moveFixture) count(t *testing.T, sql string, args ...any) int {
	t.Helper()
	var n int
	if err := f.h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), sql, args...).Scan(&n)
	}); err != nil {
		t.Fatal(err)
	}
	return n
}

func move(ids []string, site string, group *string) map[string]any {
	return map[string]any{"deviceIds": ids, "siteId": site, "groupId": group}
}

// A move needs device.edit; to another site also site.manage on both sites;
// to another organization also org.manage on both organizations; and it
// moves every device or none (ADR-0069).
func TestMoveDevicesPermissions(t *testing.T) {
	f := newMoveFixture(t)
	srv := f.device(t, "srv-01", f.acme, f.hq, &f.servers)
	desk := f.device(t, "desk-01", f.acme, f.hq, &f.desks)
	till := f.device(t, "till-01", f.acme, f.branch, &f.tills)
	const url = "/api/v1/devices/move"

	tech := f.user(t, "tess@acme.example", "technician", map[string]any{"organizationId": f.acme})
	// Within a site: device.edit.
	var res struct{ Moved, Unchanged int }
	tech.expect(http.StatusOK, "POST", url, move([]string{srv}, f.hq, &f.desks), &res)
	if res.Moved != 1 || res.Unchanged != 0 {
		t.Fatalf("group move: %+v", res)
	}
	if p := f.where(t, tech, srv); p.DeviceGroupID == nil || *p.DeviceGroupID != f.desks {
		t.Fatalf("after the group move: %+v", p)
	}
	// Into no group; a device already there is unchanged.
	tech.expect(http.StatusOK, "POST", url, move([]string{srv, desk}, f.hq, nil), &res)
	if res.Moved != 2 {
		t.Fatalf("into no group: %+v", res)
	}
	tech.expect(http.StatusOK, "POST", url, move([]string{srv}, f.hq, nil), &res)
	if res.Moved != 0 || res.Unchanged != 1 {
		t.Fatalf("again: %+v", res)
	}
	// A technician does not move devices across sites, and nothing moves: the
	// allowed device in the same request stays where it was.
	wantStatus(t, tech.do("POST", url, move([]string{desk, till}, f.hq, &f.servers)), http.StatusForbidden, "forbidden")
	if p := f.where(t, tech, desk); p.DeviceGroupID != nil {
		t.Errorf("a refused move changed a device: %+v", p)
	}
	wantStatus(t, tech.do("POST", url, move([]string{till}, f.hq, nil)), http.StatusForbidden, "forbidden")

	// A site administrator of the organization moves across its sites, not out of it.
	siteAdmin := f.user(t, "sam@acme.example", "site_admin", map[string]any{"organizationId": f.acme})
	siteAdmin.expect(http.StatusOK, "POST", url, move([]string{till}, f.hq, &f.servers), &res)
	if p := f.where(t, siteAdmin, till); p.SiteID != f.hq || p.DeviceGroupID == nil || *p.DeviceGroupID != f.servers {
		t.Fatalf("after the site move: %+v", p)
	}
	wantStatus(t, siteAdmin.do("POST", url, move([]string{till}, f.main, nil)), http.StatusUnprocessableEntity, "validation_failed")
	// An administrator of Acme only does not even see Globex's site.
	orgAdmin := f.user(t, "olga@acme.example", "org_admin", map[string]any{"organizationId": f.acme})
	wantStatus(t, orgAdmin.do("POST", url, move([]string{till}, f.main, nil)), http.StatusUnprocessableEntity, "validation_failed")
	// One who sees Globex's site without managing Globex does not own its side of the move.
	invite(t, f.h, f.admin, "dora@acme.example", []map[string]any{
		{"role": "org_admin", "organizationId": f.acme}, {"role": "technician", "organizationId": f.globex}})
	dual := f.h.client()
	dual.signIn("dora@acme.example", "a long and unusual passphrase", "")
	wantStatus(t, dual.do("POST", url, move([]string{till}, f.main, nil)), http.StatusForbidden, "forbidden")
	// A site administrator of one site does not own the other site.
	hqOnly := f.user(t, "hank@acme.example", "site_admin", map[string]any{"organizationId": f.acme, "siteId": f.hq})
	wantStatus(t, hqOnly.do("POST", url, move([]string{desk}, f.branch, nil)), http.StatusUnprocessableEntity, "validation_failed")
	invite(t, f.h, f.admin, "hope@acme.example", []map[string]any{
		{"role": "site_admin", "organizationId": f.acme, "siteId": f.hq}, {"role": "technician", "organizationId": f.acme, "siteId": f.branch}})
	hqAndSee := f.h.client()
	hqAndSee.signIn("hope@acme.example", "a long and unusual passphrase", "")
	wantStatus(t, hqAndSee.do("POST", url, move([]string{desk}, f.branch, nil)), http.StatusForbidden, "forbidden")

	// A super administrator moves across organizations; the group must be the site's.
	wantStatus(t, f.admin.do("POST", url, move([]string{till}, f.main, &f.servers)), http.StatusUnprocessableEntity, "validation_failed")
	f.admin.expect(http.StatusOK, "POST", url, move([]string{till}, f.main, &f.mainServers), &res)
	if p := f.where(t, f.admin, till); p.OrganizationID != f.globex || p.SiteID != f.main {
		t.Fatalf("after the organization move: %+v", p)
	}
	// ...which Acme's technician no longer sees.
	wantStatus(t, tech.do("GET", "/api/v1/devices/"+till, nil), http.StatusNotFound, "not_found")

	// Bad requests.
	wantStatus(t, f.admin.do("POST", url, move([]string{}, f.hq, nil)), http.StatusUnprocessableEntity, "validation_failed")
	many := make([]string, 501)
	for i := range many {
		many[i] = fmt.Sprintf("00000000-0000-0000-0000-%012d", i+1)
	}
	wantStatus(t, f.admin.do("POST", url, move(many, f.hq, nil)), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, f.admin.do("POST", url, move([]string{"00000000-0000-0000-0000-000000000001"}, f.hq, nil)), http.StatusNotFound, "not_found")
	wantStatus(t, f.admin.do("POST", url, move([]string{srv}, "00000000-0000-0000-0000-000000000001", nil)), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, f.admin.do("POST", url, "x"), http.StatusBadRequest, "")
	// Read-only users cannot move.
	ro := f.user(t, "rae@acme.example", "read_only", map[string]any{"organizationId": f.acme})
	wantStatus(t, ro.do("POST", url, move([]string{srv}, f.hq, &f.desks)), http.StatusForbidden, "forbidden")
}

// The audit log records every device's move, in both organizations when it
// changes organization.
func TestMoveDevicesAuditAndMeshDesiredState(t *testing.T) {
	f := newMoveFixture(t)
	d := f.device(t, "srv-01", f.acme, f.hq, nil)
	exec(t, f.h, `UPDATE devices SET mesh_node_id = 'node//abc', mesh_agent_type = 6 WHERE id = $1`, d)
	mesh := func() (from *string, pending bool, site string) {
		if err := f.h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(context.Background(), `SELECT mesh_from_site_id::text, mesh_settings_pending, site_id::text FROM devices WHERE id = $1`, d).
				Scan(&from, &pending, &site)
		}); err != nil {
			t.Fatal(err)
		}
		return
	}
	var res struct{ Moved int }
	// A group change leaves the node alone.
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{d}, f.hq, &f.desks), &res)
	if from, pending, _ := mesh(); from != nil || pending {
		t.Errorf("group move: from %v pending %v", from, pending)
	}
	// A site move records where the node still is, and that the agent must be told.
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{d}, f.branch, nil), &res)
	if from, pending, site := mesh(); from == nil || *from != f.hq || !pending || site != f.branch {
		t.Errorf("site move: from %v pending %v site %s", from, pending, site)
	}
	// Moved again before the node followed: it is still in HQ's group.
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{d}, f.main, nil), &res)
	if from, _, _ := mesh(); from == nil || *from != f.hq {
		t.Errorf("second move: from %v", from)
	}
	// Back to the site whose group holds the node: nothing to move.
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{d}, f.hq, nil), &res)
	if from, _, _ := mesh(); from != nil {
		t.Errorf("back home: from %v", from)
	}
	// A device without a node has nothing pending.
	n := f.device(t, "plain", f.acme, f.hq, nil)
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{n}, f.branch, nil), &res)
	if c := f.count(t, `SELECT count(*) FROM devices WHERE id = $1 AND mesh_from_site_id IS NULL AND NOT mesh_settings_pending`, n); c != 1 {
		t.Error("a device without a MeshCentral node has a pending move")
	}

	// Audit: one record per device and move; a move out of an organization is also in the old one's log.
	if c := f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'device.move' AND device_id = $1`, d); c != 4 {
		t.Errorf("device.move records: %d", c)
	}
	if c := f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'device.move_out' AND device_id = $1`, d); c != 2 {
		t.Errorf("device.move_out records: %d", c)
	}
	if c := f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'device.move_out' AND device_id = $1 AND organization_id = $2`, d, f.acme); c != 1 {
		t.Error("the move out of Acme is not in Acme's log")
	}
}

// A device that leaves its organization leaves that organization's data
// behind (ADR-0069): queued runs are canceled, a run in progress refuses the
// move, remote sessions end, alerts go; job runs and audit records stay.
func TestMoveDeviceToAnotherOrganization(t *testing.T) {
	f := newMoveFixture(t)
	x := f.device(t, "x-01", f.acme, f.hq, nil)
	busy := f.device(t, "busy-01", f.acme, f.hq, nil)
	var script idObj
	f.admin.expect(http.StatusCreated, "POST", "/api/v1/scripts", map[string]any{"organizationId": f.acme, "name": "Up", "shell": "bash", "body": "true"}, &script)
	var queued, running idObj
	f.admin.expect(http.StatusCreated, "POST", "/api/v1/jobs", map[string]any{"scriptId": script.ID, "deviceIds": []string{x}}, &queued)
	f.admin.expect(http.StatusCreated, "POST", "/api/v1/jobs", map[string]any{"scriptId": script.ID, "deviceIds": []string{busy}}, &running)
	exec(t, f.h, `UPDATE job_runs SET status = 'running', started_at = now(), deadline_at = now() + interval '1 hour' WHERE device_id = $1`, busy)
	exec(t, f.h, `INSERT INTO remote_grants (launch_hash, session_id, user_id, device_id, organization_id, site_id, kind, launch_expires_at)
		SELECT sha256('g'::bytea), s.id, s.user_id, $1, $2, $3, 'desktop', now() + interval '1 minute' FROM sessions s LIMIT 1`, x, f.acme, f.hq)
	exec(t, f.h, `INSERT INTO device_metric_samples (device_id, at, cpu_percent, memory_percent, swap_percent, disk_percent, load1)
		SELECT $1, now() - make_interval(secs => g * 60 + 10), 5, 30, 0, 96, 0 FROM generate_series(0, 9) g`, x)
	if _, err := f.h.deps.Monitoring.Evaluate(context.Background()); err != nil {
		t.Fatal(err)
	}
	if f.count(t, `SELECT count(*) FROM alerts WHERE device_id = $1`, x) == 0 || f.count(t, `SELECT count(*) FROM remote_grants WHERE device_id = $1`, x) != 1 {
		t.Fatal("the fixture has no alerts or no remote session")
	}

	// Pages written about the devices (ADR-0066).
	var pageX, pageBusy idObj
	f.admin.expect(http.StatusCreated, "POST", "/api/v1/pages?subject=device:"+x, map[string]any{"title": "Runbook X", "body": "reboot"}, &pageX)
	f.admin.expect(http.StatusCreated, "POST", "/api/v1/pages?subject=device:"+busy, map[string]any{"title": "Runbook busy", "body": "reboot"}, &pageBusy)

	var fileX, fileBusy idObj
	for dev, into := range map[string]*idObj{x: &fileX, busy: &fileBusy} {
		r := f.admin.do("POST", "/api/v1/attachments?subject=device:"+dev, nil, rawBody("setup.txt", []byte("setup")))
		if r.status != http.StatusCreated {
			t.Fatalf("upload: %d %s", r.status, r.body)
		}
		r.decode(t, into)
	}

	// A run in progress refuses the move, and the other device in the request stays.
	wantStatus(t, f.admin.do("POST", "/api/v1/devices/move", move([]string{x, busy}, f.main, nil)), http.StatusConflict, "device_busy")
	if p := f.where(t, f.admin, x); p.OrganizationID != f.acme {
		t.Fatalf("a refused move changed a device: %+v", p)
	}
	if f.count(t, `SELECT count(*) FROM job_runs WHERE device_id = $1 AND status = 'queued'`, x) != 1 {
		t.Fatal("a refused move canceled a run")
	}
	// Within the organization a running job does not matter.
	var res struct{ Moved, OtherOrganization, CanceledRuns int }
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{busy}, f.branch, nil), &res)
	if res.Moved != 1 || res.OtherOrganization != 0 {
		t.Fatalf("within the organization: %+v", res)
	}
	// Its page followed it to the new site, with its search terms.
	if n := f.count(t, `SELECT count(*) FROM doc_pages WHERE id = $1 AND site_id = $2`, pageBusy.ID, f.branch); n != 1 {
		t.Errorf("a page did not follow its device to the new site")
	}
	if n := f.count(t, `SELECT count(*) FROM doc_search_terms WHERE page_id = $1 AND site_id <> $2`, pageBusy.ID, f.branch); n != 0 {
		t.Errorf("a page's search terms stayed at the old site")
	}
	// So did its file.
	if n := f.count(t, `SELECT count(*) FROM doc_attachments WHERE id = $1 AND site_id = $2`, fileBusy.ID, f.branch); n != 1 {
		t.Errorf("a file did not follow its device to the new site")
	}

	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.main, nil), &res)
	if res.Moved != 1 || res.OtherOrganization != 1 || res.CanceledRuns != 1 {
		t.Fatalf("result %+v", res)
	}
	if f.count(t, `SELECT count(*) FROM doc_pages WHERE id = $1`, pageX.ID) != 0 {
		t.Error("a device's page stayed in the old organization")
	}
	if f.count(t, `SELECT count(*) FROM doc_attachments WHERE id = $1`, fileX.ID) != 0 {
		t.Error("a device's file stayed in the old organization")
	}
	if f.count(t, `SELECT used_bytes FROM doc_storage_usage WHERE organization_id = $1`, f.acme) != f.count(t, `SELECT coalesce(sum(size_bytes), 0) FROM doc_attachments WHERE organization_id = $1`, f.acme)+f.count(t, `SELECT coalesce(sum(size_bytes), 0) FROM doc_page_revisions WHERE organization_id = $1`, f.acme) {
		t.Error("the old organization's usage still counts what left")
	}
	if n := f.count(t, `SELECT count(*) FROM job_runs WHERE device_id = $1 AND status = 'canceled' AND organization_id = $2 AND site_id = $3`, x, f.acme, f.hq); n != 1 {
		t.Errorf("the canceled run did not keep its organization and site: %d", n)
	}
	if f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'job.cancel' AND target_id IN (SELECT id::text FROM job_runs WHERE device_id = $1) AND organization_id = $2`, x, f.acme) != 1 {
		t.Error("the canceled run is not audited in the old organization")
	}
	if f.count(t, `SELECT count(*) FROM remote_grants WHERE device_id = $1`, x) != 0 || f.count(t, `SELECT count(*) FROM alerts WHERE device_id = $1`, x) != 0 {
		t.Error("remote sessions or alerts stayed with the device")
	}
	// Acme's people keep the run's history; Globex's do not see it.
	acmeTech := f.user(t, "tess@acme.example", "technician", map[string]any{"organizationId": f.acme})
	globexTech := f.user(t, "gus@globex.example", "technician", map[string]any{"organizationId": f.globex})
	var runs struct{ Items []idObj }
	acmeTech.expect(http.StatusOK, "GET", "/api/v1/jobs", nil, &runs)
	if len(runs.Items) != 2 {
		t.Errorf("Acme's jobs: %d", len(runs.Items))
	}
	globexTech.expect(http.StatusOK, "GET", "/api/v1/jobs", nil, &runs)
	if len(runs.Items) != 0 {
		t.Errorf("Globex sees %d of Acme's jobs", len(runs.Items))
	}
	globexTech.expect(http.StatusOK, "GET", "/api/v1/devices", nil, &struct{ Items []idObj }{})
}

// Every table that holds a device's id, organization or site is accounted
// for: what a move does to it is written down here, and this test fails for a
// table added without a decision (ADR-0069).
func TestMoveDispositionOfEveryTable(t *testing.T) {
	f := newMoveFixture(t)
	type disposition string
	const (
		// the device's own row: it moves.
		moves disposition = "moves"
		// keyed by device_id alone, no organization or site of its own: the
		// rows are the machine's and follow it.
		follows disposition = "follows the device"
		// holds a copy of the organization and site as they were: stays with
		// the old organization.
		stays disposition = "stays with the old organization and site"
		// ends with the move to another organization.
		ends disposition = "ends with a move to another organization"
		// owned by an organization or site, not by a device: untouched.
		owned disposition = "owned by an organization or a site, untouched"
		// follows the device and its org/site are updated by moveOne.
		updates disposition = "follows the device with its org and site updated"
		// the patching engine's links: its reconcile follows the device.
		engine disposition = "follows through the engine's reconcile"
	)
	want := map[string]disposition{
		"devices": moves,
		// follows
		"agent_nonces": follows, "agent_updates": follows, "device_disk_health": follows, "device_disk_health_samples": follows, "device_hardware_items": follows, "device_hardware_item_samples": follows, "device_hardware_read_requests": follows, "device_hardware_events": follows,
		// a site's controller list (ADR-0098) belongs to the site; a record linked to a device that moved away stops filling it (the reading checks the site)
		"bmcs":             owned,
		"device_hardening": follows, "posture_patching": follows, "posture_log_collection": follows, "posture_history": follows, "device_volume_reports": follows, "device_hardening_checks": follows, "hardening_guards": follows, "device_inventory": follows, "device_metric_samples": follows,
		"device_metrics": follows, "device_removals": follows, "device_software": follows, "enrollment_requests": follows,
		"retired_agent_nonces": follows,
		// what the computer's agent trusts (ADR-0055 5b1) is the computer's own fact
		"device_tls_state": follows, "device_tls_trust": follows,
		// the job key ring's per-device facts (ADR-0057): what the computer's agent trusts and logged is the computer's own. issued_instructions
		// keeps what the server signed for a device id (no foreign key, 90 days) and follows it
		"device_unknown_keys": follows, "issued_instructions": follows, "device_instruction_log": follows, "device_instruction_flags": follows,
		// Group Policy (ADR-0083): backups and requests are records of the organization whose domain they are; its setting is its own
		// ADR-0142: which wallpaper design an organization uses
		"wallpaper_assignments": owned,
		"gpo_backups": stays, "gpo_change_requests": stays, "gpo_org_settings": owned,
		// recovery (R1-R3): the machine's own state and repair history
		"agent_conditions": follows, "agent_repairs": ends, "alert_suppressions": follows,
		// the keystore (ADR-0081): the volume rows follow within an organization and end with a move out of it
		"device_encrypted_volumes": ends,
		// ADR-0109, ADR-0110, ADR-0113, ADR-0107/0108: a device's WinUtil record and its captures end with a move to another organization (the
		// WinUtil rows' site follows within one), the install-on-check-in memory ends with any move to another site, the interface list and
		// the package manager attempts are the computer's own, and the Office deployments and saved accounts belong to their scope.
		"device_winutil_items": ends, "packet_captures": ends, "auto_install_state": ends, "device_package_manager_attempts": follows,
		"packet_capture_interfaces": follows, "office_deployments": owned, "saved_accounts": owned,
		// ends
		"remote_grants": ends, "alerts": ends, "device_rdp_credentials": ends, "recovery_key_escrows": ends, "recovery_key_requests": ends, "keystore_notices": stays, "notices": stays, "alert_incidents": stays, "site_outages": stays,
		"agent_log_records": ends, "agent_log_days": ends, "agent_log_follow": ends,
		// a device's verbose setting ends with any move to another site; a
		// group's is owned by the group.
		"agent_log_verbose": ends,
		// settings (ADR-0058): the platform's, an organization's and a site's are owned; a device's own end with a move to another site, like verbose logging
		"agent_settings": ends,
		// what the computer's agent reported it understands and applied of its settings (ADR-0058 slice 2) is the computer's own fact
		"agent_device_state": follows,
		// expected-offline state from a restart/shutdown job follows the device
		"device_expected_offline": follows,
		// the firewall snapshot names an organization's template (ADR-0090)
		"linux_firewall_snapshots": ends, "linux_firewall_drift": ends, "linux_firewall_templates": owned,
		// stays
		"job_runs": stays, "job_run_files": stays, "registry_masked_values": stays, "winmod_run_results": stays, "defender_events": stays, "compliance_scans": stays, "compliance_scan_jobs": stays, "compliance_results_history": stays, "quick_assist_sessions": stays, "audit_log": stays, "retired_devices": stays, "mail_sends": stays, "compliance_fix_items": stays, "compliance_fix_agreements": stays, "hardening_setting_results": stays,
		// owned
		// the assessment workspace (ADR-0078 C5): a record of the organization; a scope entry names a computer and stays with the record
		"compliance_assessments": owned, "compliance_implementations": owned, "compliance_objective_results": owned, "compliance_attestations": owned,
		"compliance_evidence": owned, "compliance_evidence_links": owned, "compliance_org_keys": owned, "compliance_poam_items": owned, "compliance_poam_milestones": owned,
		"compliance_documents": owned, "compliance_document_sections": owned, "compliance_score_snapshots": owned, "compliance_scope_assets": stays,
		"alert_policies": owned, "posture_policies": owned, "windows_module_settings": owned, "windows_module_snapshots": follows, "windows_module_conditions": follows, "ad_domains": owned, "compliance_packs": owned, "keystore_alerts": owned, "notification_channels": owned, "notification_channel_shares": owned, "notification_quotas": owned, "notification_rules": owned, "notification_rule_orgs": owned, "notification_rule_sites": owned, "notification_rule_groups": owned, "site_maintenance_windows": owned, "keystore_org_settings": owned, "compliance_org_packs": owned, "compliance_org_settings": owned, "agent_protection_settings": owned, "help_settings": owned, "help_site_settings": owned, "device_months": updates, "help_requests": stays, "help_screenshots": stays, "help_events": stays, "help_connects": stays, "quick_assist_links": owned, "contacts": owned, "device_groups": owned, "enrollment_tokens": owned, "mesh_sites": owned, "keystore_org_keys": owned, "compliance_fix_settings": owned,
		"role_assignments": owned, "scripts": owned, "site_places": owned, "sites": owned, "easypatch_organizations": owned, "easypatch_sites": owned, "automations": owned, "automation_runs": stays, "automation_run_batches": stays, "automation_executions": stays, "automation_workflows": owned,
		"device_tags": updates, "inventory_snapshots": follows,
		"firewall_drift": ends, "firewall_templates": owned,
		"scheduled_reports": owned, "software_catalog": owned, "software_policies": owned,
		// asset record (ADR-0066 slice 2): the hardware follows the device (org/site updated by moveOne); values follow the asset; the age policy is owned
		"assets": updates, "asset_field_values": updates, "asset_age_policies": owned,
		// documentation (ADR-0066): a device's pages follow it within an organization and end with a move out of it; their versions go with their page
		// their page; a device's own files go as its pages do. Network records, custom fields, credentials and the storage totals
		// belong to an organization or a site; a move to another organization deletes the rows that name the device's asset record
		// (TestMoveDeviceAssetDocumentation)
		"doc_pages": updates, "doc_page_revisions": owned, "doc_search_terms": updates, "doc_attachments": updates, "doc_attachment_chunks": owned,
		"doc_storage_usage": owned, "doc_quota_notices": owned, "network_vlans": owned, "network_subnets": owned, "ip_assignments": owned, "asset_internet_connections": owned,
		"custom_field_definitions": owned, "custom_field_values": owned, "credentials": owned, "credential_secrets": owned, "credential_links": owned, "credential_reads": owned,
		// ADR-0060, ADR-0065, ADR-0066, ADR-0083, ADR-0096 (rc.14): exported event log files, a domain controller's template manifest, fetches,
		// syncs and edit plans, and registry changes are records of what an organization's people did, so they stay; the log settings, the
		// ADMX files and the syslog destinations belong to an organization; a computer's missing-agent record is its own fact
		"eventlog_files": stays, "gpo_admx_manifest": stays, "gpo_admx_partial": follows, "gpo_link_state": follows, "gpo_admx_syncs": stays, "gpo_edit_plans": stays, "registry_changes": stays,
		"gpo_admx_files": owned, "log_settings": owned, "syslog_destinations": owned, "patching_agent_gaps": follows, "quick_assist_orgs": owned,
		"doc_page_links": owned, "credential_export_requests": owned, "credential_references": owned, "credential_reference_assets": owned,
		// ADR-0060, ADR-0079 (rc.15): a purge of a device's earlier logs is the old organization's request about its own logs, so it
		// stays; the shared RDP credential setting belongs to an organization
		"log_device_purges": stays, "rdp_org_settings": owned,
		// ADR-0101: a revertible change (firewall, SSH) is a record of what an organization's people did to a computer, so it stays
		"device_changes": stays,
		// ADR-0099 (Hyper-V failure safety): the host-read record is the machine's own; an operation record follows the computer to another
		// site of its organization (moveOne updates site_id), and a move to another organization is refused while one is open (a closed
		// record keeps the organization it was made in)
		"hyperv_host_reads": follows, "hyperv_operations": updates,
		// ADR-0104: a console or RDP session is a record of what a person did through a host, like a job run, so it stays with the
		// organization and site it was opened in; the access settings belong to an organization
		"hyperv_relay_sessions": stays, "hyperv_org_settings": owned,
		// guest links (migration 00204): the row keeps the organization and site it was recorded in; the host's next report
		// (hyperv.Guests.Record) rewrites them and drops a link to a computer of another organization
		"hyperv_guests": stays,
		// ADR-0104: an agent install is a record of what a person did to a virtual machine through a host, so it stays with the organization
		// and site it was made in, and an open one refuses the host's move to another organization (blockers.BlockersOf)
		"hyperv_agent_installs": stays,
		// ADR-0123: what came from TacticalRMM (the links, the expected computers and each install call) is a record of the import, so
		// it stays with the organization and site it was imported into when the device moves to another organization
		"trmm_links": stays, "trmm_expected_computers": stays, "trmm_moves": stays,
		// ADR-0102: a backed-up SSH key is a record of what an organization's people backed up from a computer (its private half is a
		// credential of the organization), so it stays; the key library belongs to an organization
		"ssh_keys": stays, "ssh_library_keys": owned,
		// ADR-0103: a CA backup and a restore are records of what an organization's people did to a computer, so they stay; the download
		// links and approvals belong to the organization of their backup; the backup policy follows the computer to another site of its
		// organization (moveOne updates site_id) and ends with a move to another organization
		"ca_backups": stays, "ca_restores": stays, "ca_backup_links": owned, "ca_backup_approvals": owned, "ca_backup_policies": updates,
		// ADR-0086 (amendment 1): what a computer's clock was and what the server did about it belong to the computer, so they follow it
		"ntp_device_state": follows, "device_clock_skew": follows, "ntp_policies": updates,
		// ADR-0081 (amendment): the encryption history is a record of what happened to a volume where it was, so it stays
		"device_encryption_events": stays,
		// engine
		"easypatch_devices": engine, "easypatch_install_restarts": engine, "easypatch_installs": engine, "easypatch_opt_outs": engine,
		"easypatch_removals": engine,
	}
	var tables []string
	byTable := map[string][]string{}
	if err := f.h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(context.Background(), `SELECT table_name, column_name FROM information_schema.columns
			WHERE table_schema = 'public' AND column_name IN ('device_id', 'organization_id', 'site_id', 'device_group_id')
			  AND table_name IN (SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE')
			ORDER BY 1, 2`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var tbl, col string
			if err := rows.Scan(&tbl, &col); err != nil {
				return err
			}
			byTable[tbl] = append(byTable[tbl], col)
		}
		return rows.Err()
	}); err != nil {
		t.Fatal(err)
	}
	for tbl := range byTable {
		tables = append(tables, tbl)
	}
	sort.Strings(tables)
	for _, tbl := range tables {
		if _, ok := want[tbl]; !ok {
			t.Errorf("table %s (columns %v) has no decision for a device move; add it to this test and to ADR-0069's list", tbl, byTable[tbl])
		}
	}
	for tbl := range want {
		if _, ok := byTable[tbl]; !ok {
			t.Errorf("table %s is listed here but no longer holds a device, organization or site id", tbl)
		}
	}

	// One device with a row in every table that can be seeded without a long
	// story; the rest are checked by their schema and by their counts.
	d := f.device(t, "table-01", f.acme, f.hq, &f.servers)
	for _, tbl := range tables {
		cols := byTable[tbl]
		hasOrgOrSite := slices.Contains(cols, "organization_id") || slices.Contains(cols, "site_id")
		switch want[tbl] {
		case follows:
			t.Run(tbl, func(t *testing.T) {
				if hasOrgOrSite {
					t.Errorf("%s holds an organization or site of its own (%v); a device's move would leave it wrong", tbl, cols)
				}
				if !slices.Contains(cols, "device_id") {
					t.Errorf("%s is not keyed by device_id", tbl)
				}
			})
		case updates:
			t.Run(tbl, func(t *testing.T) {
				if !hasOrgOrSite {
					t.Errorf("%s has no organization or site to update", tbl)
				}
			})
		case stays:
			t.Run(tbl, func(t *testing.T) {
				if !hasOrgOrSite {
					t.Errorf("%s keeps no organization or site, so nothing stays", tbl)
				}
			})
		}
	}

	counts := func() map[string]int {
		out := map[string]int{}
		for _, tbl := range tables {
			if want[tbl] == owned || want[tbl] == engine || want[tbl] == stays {
				out[tbl] = f.count(t, "SELECT count(*) FROM "+tbl)
			}
		}
		return out
	}
	before := counts()
	var res struct{ Moved int }
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{d}, f.main, &f.mainServers), &res)
	after := counts()
	for _, tbl := range tables {
		switch want[tbl] {
		case owned, engine:
			t.Run(tbl+" is untouched", func(t *testing.T) {
				if after[tbl] != before[tbl] {
					t.Errorf("%s had %d rows, has %d", tbl, before[tbl], after[tbl])
				}
			})
		case stays:
			if tbl == "audit_log" {
				continue // grows with the move's own records
			}
			t.Run(tbl+" stays", func(t *testing.T) {
				if after[tbl] != before[tbl] {
					t.Errorf("%s had %d rows, has %d", tbl, before[tbl], after[tbl])
				}
			})
		}
	}
	t.Run("devices moves", func(t *testing.T) {
		if p := f.where(t, f.admin, d); p.OrganizationID != f.globex || p.SiteID != f.main {
			t.Errorf("%+v", p)
		}
	})
	t.Run("device_months: the month of the move is the new organization's only", func(t *testing.T) {
		// ADR-0122: a device counts only in the organization it ends the month in; ADR-0069's amendment of 2026-12-23.
		if n := f.count(t, `SELECT count(*) FROM device_months WHERE device_id = $1 AND organization_id = $2`, d, f.acme); n != 0 {
			t.Errorf("the old organization still has %d rows of the device's month", n)
		}
		if n := f.count(t, `SELECT count(*) FROM device_months WHERE device_id = $1 AND organization_id = $2`, d, f.globex); n != 1 {
			t.Errorf("the new organization has %d rows of the device's month", n)
		}
	})
	t.Run("audit_log keeps its records", func(t *testing.T) {
		if n := f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'device.move_out' AND organization_id = $1 AND site_id = $2`, f.acme, f.hq); n != 1 {
			t.Errorf("the old site's log has %d move-out records", n)
		}
	})
}

// The keystore's rows (ADR-0081): within an organization the volume and escrow
// rows follow the device to its new site; a move to another organization
// deletes them, with one audit event to the old organization that counts them.
func TestMoveDeviceEscrowRows(t *testing.T) {
	f := newMoveFixture(t)
	x := f.device(t, "esc-01", f.acme, f.hq, nil)
	exec(t, f.h, `INSERT INTO keystore_org_keys (organization_id, purpose, version, public_key, wrapped_private, kek_version)
		VALUES ($1, 'escrow', 1, decode(repeat('01', 32), 'hex'), 'ks1.1.AAAA', 1)`, f.acme)
	exec(t, f.h, `INSERT INTO device_encrypted_volumes (device_id, volume_id, organization_id, site_id, protectors)
		VALUES ($1, 'v1', $2, $3, '[{"id":"p1"}]')`, x, f.acme, f.hq)
	exec(t, f.h, `INSERT INTO recovery_key_escrows (organization_id, site_id, device_id, volume_id, kind, protector_id, org_key_id, enc, ciphertext, fingerprint, state)
		SELECT $1, $2, $3, 'v1', 'bitlocker', 'p1', id, decode(repeat('00', 32), 'hex'), decode('00', 'hex'), decode(repeat('00', 16), 'hex'), 'verified'
		FROM keystore_org_keys LIMIT 1`, f.acme, f.hq, x)

	var res struct{ Moved, OtherOrganization int }
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.branch, nil), &res)
	for _, table := range []string{"device_encrypted_volumes", "recovery_key_escrows"} {
		if n := f.count(t, `SELECT count(*) FROM `+table+` WHERE device_id = $1 AND site_id = $2`, x, f.branch); n != 1 {
			t.Errorf("%s did not follow the device to its new site: %d", table, n)
		}
	}
	if f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'recovery_key.destroyed'`) != 0 {
		t.Error("a move within the organization destroyed records")
	}

	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.main, nil), &res)
	if res.OtherOrganization != 1 {
		t.Fatalf("result %+v", res)
	}
	for _, table := range []string{"device_encrypted_volumes", "recovery_key_escrows"} {
		if n := f.count(t, `SELECT count(*) FROM `+table+` WHERE device_id = $1`, x); n != 0 {
			t.Errorf("%s kept %d rows after a move to another organization", table, n)
		}
	}
	if n := f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'recovery_key.destroyed' AND organization_id = $1
		AND details->>'records' = '1' AND details->>'volumes' = '1'`, f.acme); n != 1 {
		t.Errorf("the old organization has %d audit events with the counts", n)
	}
	if n := f.count(t, `SELECT count(*) FROM keystore_org_keys WHERE organization_id = $1`, f.acme); n != 1 {
		t.Error("the organization's key went with the device")
	}
}

// The CA backup policy (ADR-0103) follows the computer to another site of its organization and ends with a move to another one.
func TestMoveDeviceCABackupPolicy(t *testing.T) {
	f := newMoveFixture(t)
	x := f.device(t, "ca-01", f.acme, f.hq, nil)
	exec(t, f.h, `INSERT INTO ca_backup_policies (device_id, organization_id, site_id, ca_name, enabled, schedule, include_key, keep_count, local_copies)
		VALUES ($1, $2, $3, 'Root CA', true, '{"kind":"daily","at":"02:00"}', false, 14, 1)`, x, f.acme, f.hq)

	var res struct{ Moved, OtherOrganization int }
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.branch, nil), &res)
	if n := f.count(t, `SELECT count(*) FROM ca_backup_policies WHERE device_id = $1 AND organization_id = $2 AND site_id = $3`, x, f.acme, f.branch); n != 1 {
		t.Errorf("the policy did not follow the computer to its new site: %d", n)
	}
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.main, nil), &res)
	if res.OtherOrganization != 1 {
		t.Fatalf("result %+v", res)
	}
	if n := f.count(t, `SELECT count(*) FROM ca_backup_policies WHERE device_id = $1`, x); n != 0 {
		t.Errorf("the policy stayed with a computer of another organization: %d", n)
	}
}

// A time policy set for one computer (ADR-0086) follows it to another site of its organization and ends with a move to another one.
func TestMoveDeviceTimePolicy(t *testing.T) {
	f := newMoveFixture(t)
	x := f.device(t, "ntp-01", f.acme, f.hq, nil)
	exec(t, f.h, `INSERT INTO ntp_policies (scope, organization_id, site_id, device_id, ntp_servers) VALUES ('device', $1, $2, $3, 'pool.ntp.org')`, f.acme, f.hq, x)

	var res struct{ Moved, OtherOrganization int }
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.branch, nil), &res)
	if n := f.count(t, `SELECT count(*) FROM ntp_policies WHERE device_id = $1 AND organization_id = $2 AND site_id = $3`, x, f.acme, f.branch); n != 1 {
		t.Errorf("the policy did not follow the computer to its new site: %d", n)
	}
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.main, nil), &res)
	if res.OtherOrganization != 1 {
		t.Fatalf("result %+v", res)
	}
	if n := f.count(t, `SELECT count(*) FROM ntp_policies WHERE device_id = $1`, x); n != 0 {
		t.Errorf("the policy stayed with a computer of another organization: %d", n)
	}
}

// A device's asset record moves to another organization without what the old one wrote about it (ADR-0066): its files, custom
// field values and internet connection details are deleted, it is unlinked from the old organization's pages and credentials,
// which stay, and the old organization's address plans let go of it. Each of those rows refused the move before.
func TestMoveDeviceAssetDocumentation(t *testing.T) {
	f := newMoveFixture(t)
	x := f.device(t, "asset-01", f.acme, f.hq, nil)
	row := func(sql string, args ...any) string {
		t.Helper()
		var id string
		if err := f.h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(context.Background(), sql, args...).Scan(&id)
		}); err != nil {
			t.Fatal(err)
		}
		return id
	}
	asset := row(`INSERT INTO assets (organization_id, site_id, device_id, kind, status) VALUES ($1, $2, $3, 'workstation', 'in_use') RETURNING id::text`, f.acme, f.hq, x)
	if r := f.admin.do("POST", "/api/v1/attachments?subject=asset:"+asset, nil, rawBody("invoice.txt", []byte("invoice"))); r.status != http.StatusCreated {
		t.Fatalf("upload: %d %s", r.status, r.body)
	}
	field := row(`INSERT INTO custom_field_definitions (organization_id, subject, label, key, field_type) VALUES ($1, 'asset', 'Tag', 'tag', 'text') RETURNING id::text`, f.acme)
	row(`INSERT INTO custom_field_values (field_id, organization_id, asset_id, value) VALUES ($1, $2, $3, 'A-1') RETURNING id::text`, field, f.acme, asset)
	var page idObj
	f.admin.expect(http.StatusCreated, "POST", "/api/v1/pages?subject=organization:"+f.acme, map[string]any{"title": "Floor plan", "body": "desks"}, &page)
	f.admin.expect(http.StatusOK, "PUT", "/api/v1/pages/"+page.ID+"/links", map[string]any{"assets": []string{asset}}, nil)
	cred := row(`INSERT INTO credentials (organization_id, name, kind) VALUES ($1, 'Local admin', 'login') RETURNING id::text`, f.acme)
	row(`INSERT INTO credential_links (credential_id, organization_id, asset_id) VALUES ($1, $2, $3) RETURNING credential_id::text`, cred, f.acme, asset)
	ref := row(`INSERT INTO credential_references (organization_id, name, manager) VALUES ($1, 'Vault entry', 'bitwarden') RETURNING id::text`, f.acme)
	row(`INSERT INTO credential_reference_assets (reference_id, asset_id, organization_id) VALUES ($1, $2, $3) RETURNING reference_id::text`, ref, asset, f.acme)
	subnet := row(`INSERT INTO network_subnets (organization_id, site_id, cidr, addressing, dhcp_server_asset_id) VALUES ($1, $2, '10.9.0.0/24', 'dhcp', $3) RETURNING id::text`, f.acme, f.hq, asset)
	ip := row(`INSERT INTO ip_assignments (organization_id, site_id, subnet_id, address, asset_id) VALUES ($1, $2, $3, '10.9.0.5', $4) RETURNING id::text`, f.acme, f.hq, subnet, asset)
	row(`INSERT INTO asset_internet_connections (asset_id, organization_id, provider) VALUES ($1, $2, 'Fiber Co') RETURNING asset_id::text`, asset, f.acme)

	// Within the organization all of it stays with the record.
	var res struct{ Moved, OtherOrganization int }
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.branch, nil), &res)
	if n := f.count(t, `SELECT count(*) FROM doc_attachments WHERE asset_id = $1 AND site_id = $2`, asset, f.branch); n != 1 {
		t.Errorf("the record's file did not follow it to the new site: %d", n)
	}
	if n := f.count(t, `SELECT count(*) FROM custom_field_values WHERE asset_id = $1`, asset); n != 1 {
		t.Errorf("a move within the organization dropped the record's custom field: %d", n)
	}

	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{x}, f.main, nil), &res)
	if res.Moved != 1 || res.OtherOrganization != 1 {
		t.Fatalf("result %+v", res)
	}
	if n := f.count(t, `SELECT count(*) FROM assets WHERE id = $1 AND organization_id = $2 AND site_id = $3`, asset, f.globex, f.main); n != 1 {
		t.Fatalf("the asset record did not follow its device")
	}
	for what, q := range map[string]string{
		"file":                `SELECT count(*) FROM doc_attachments WHERE asset_id = $1`,
		"custom field value":  `SELECT count(*) FROM custom_field_values WHERE asset_id = $1`,
		"internet connection": `SELECT count(*) FROM asset_internet_connections WHERE asset_id = $1`,
		"page link":           `SELECT count(*) FROM doc_page_links WHERE asset_id = $1`,
		"credential link":     `SELECT count(*) FROM credential_links WHERE asset_id = $1`,
		"reference link":      `SELECT count(*) FROM credential_reference_assets WHERE asset_id = $1`,
		"address":             `SELECT count(*) FROM ip_assignments WHERE asset_id = $1`,
		"DHCP server":         `SELECT count(*) FROM network_subnets WHERE dhcp_server_asset_id = $1`,
	} {
		if n := f.count(t, q, asset); n != 0 {
			t.Errorf("the record's %s stayed: %d", what, n)
		}
	}
	for what, q := range map[string][2]string{
		"page":       {`SELECT count(*) FROM doc_pages WHERE id = $1 AND organization_id = $2`, page.ID},
		"credential": {`SELECT count(*) FROM credentials WHERE id = $1 AND organization_id = $2`, cred},
		"reference":  {`SELECT count(*) FROM credential_references WHERE id = $1 AND organization_id = $2`, ref},
		"address":    {`SELECT count(*) FROM ip_assignments WHERE id = $1 AND organization_id = $2`, ip},
		"subnet":     {`SELECT count(*) FROM network_subnets WHERE id = $1 AND organization_id = $2`, subnet},
	} {
		if n := f.count(t, q[0], q[1], f.acme); n != 1 {
			t.Errorf("the old organization lost its %s: %d", what, n)
		}
	}
	if f.count(t, `SELECT used_bytes FROM doc_storage_usage WHERE organization_id = $1`, f.acme) != f.count(t, `SELECT coalesce(sum(size_bytes), 0) FROM doc_attachments WHERE organization_id = $1`, f.acme)+f.count(t, `SELECT coalesce(sum(size_bytes), 0) FROM doc_page_revisions WHERE organization_id = $1`, f.acme) {
		t.Error("the old organization's usage still counts the record's file")
	}
}
