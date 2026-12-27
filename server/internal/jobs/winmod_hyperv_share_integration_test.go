//go:build integration

package jobs

import (
	"encoding/json"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Export to a share and import with copy through the real winmod path (ADR-0115 section 5): the computer that serves the share is one of the
// organization's and is named by the path, the caller manages Hyper-V there too, the organization's encryption setting reaches the script
// as a server-only parameter, the export is confirmed and stepped up, and the computer that serves the share has its own audit row.
func TestWinmodHyperVShare(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	f.exec(`UPDATE devices SET agent_version = $2 WHERE id = $1`, dev, hvAgent)
	if _, err := f.svc.Poll(f.ctx, dev, []string{agentproto.CapJobPwsh, agentproto.CapJobParams}); err != nil {
		t.Fatal(err)
	}
	files := f.winmodDevice("FILES1", "windows")
	elsewhere := f.device(f.plant, "FILES1", "windows")
	run := func(c access.Caller, action, p, confirm string) (*WinmodRun, error) {
		return f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(p), Confirm: confirm})
	}
	vm := uuid.NewString()
	export := func(path string, share uuid.UUID) string {
		return `{"vmId":"` + vm + `","vmName":"web-1","path":"` + path + `","shareDeviceId":"` + share.String() + `","opId":"` + uuid.NewString() + `"}`
	}
	refused := func(err error, code string) {
		t.Helper()
		if e, ok := apperr.As(err); !ok || e.Code != code {
			t.Errorf("want %s, got %v", code, err)
		}
	}
	const confirm = "hyperv.vm_export_share:web-1"
	before := f.count(`SELECT count(*) FROM jobs`)
	// The share's computer is another organization's, is not there, or is not the one the path names.
	_, err := run(siteAdmin, "hyperv.vm_export_share", export(`\\\\FILES1\\exports\\x`, elsewhere), confirm)
	refused(err, "share_not_in_org")
	_, err = run(siteAdmin, "hyperv.vm_export_share", export(`\\\\FILES1\\exports\\x`, uuid.New()), confirm)
	refused(err, "share_not_in_org")
	_, err = run(siteAdmin, "hyperv.vm_export_share", export(`\\\\DC01\\exports\\x`, files), confirm)
	refused(err, "share_not_in_org")
	_, err = run(siteAdmin, "hyperv.vm_export_share", export(`\\\\files1.attacker.example\\exports\\x`, files), confirm)
	refused(err, "share_not_in_org")
	// The VM's name is typed.
	_, err = run(siteAdmin, "hyperv.vm_export_share", export(`\\\\FILES1\\exports\\x`, files), "")
	fieldErr(t, err, "confirm", confirm)
	if f.count(`SELECT count(*) FROM jobs`) != before || f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.share_access'`) != 0 {
		t.Error("a refused request left a job or an audit row")
	}

	// The organization does not allow unencrypted traffic by default: the script is told to require an encrypted connection.
	r, err := run(siteAdmin, "hyperv.vm_export_share", export(`\\\\files1\\exports\\x`, files), confirm)
	if err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM jobs WHERE id = $1 AND (params->>'_requireEncryption')::boolean`, r.JobID) != 1 {
		t.Error("the script was not told to require encryption")
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.share_access' AND device_id = $1`, files) != 1 {
		t.Error("the computer that serves the share has no audit row")
	}
	if f.count(`SELECT count(*) FROM hyperv_operations WHERE kind = 'write' AND action = 'hyperv.vm_export_share' AND detail->>'shareDeviceId' = $1`, files.String()) != 1 {
		t.Error("the record does not say which computer serves the share")
	}

	f.exec(`UPDATE organizations SET hyperv_allow_unencrypted_replica = true WHERE id = $1`, f.acme)
	r, err = run(siteAdmin, "hyperv.import_share_check", `{"path":"\\\\FILES1\\exports\\x\\web-1","shareDeviceId":"`+files.String()+`"}`, "")
	if err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM jobs WHERE id = $1 AND NOT (params->>'_requireEncryption')::boolean`, r.JobID) != 1 {
		t.Error("the check was told to require encryption although the organization allows unencrypted traffic")
	}
	imp := `{"path":"\\\\FILES1\\exports\\x\\web-1","vmName":"web-1","mode":"copy","destination":"E:\\VMs","shareDeviceId":"` + files.String() + `","sizeMb":1,"opId":"` + uuid.NewString() + `"}`
	if _, err := run(siteAdmin, "hyperv.vm_import", imp, "hyperv.vm_import:web-1"); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM hyperv_operations WHERE action = 'hyperv.vm_import' AND (reserved->($1::text)->>'e')::bigint = 1048576`, dev.String()) != 1 {
		t.Error("the copy did not reserve its space")
	}

	// A computer of a site the caller cannot see is as good as none; one the caller sees but does not manage is refused as such.
	lab := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Lab') RETURNING id`, f.acme)
	far := f.device(lab, "FILES2", "windows")
	const farShare = `{"path":"\\\\FILES2\\exports\\x","shareDeviceId":"`
	_, err = run(siteAdmin, "hyperv.import_share_check", farShare+far.String()+`"}`, "")
	refused(err, "share_not_in_org")
	both := f.user("two@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq},
		rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: lab})
	_, err = run(both, "hyperv.import_share_check", farShare+far.String()+`"}`, "")
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindForbidden {
		t.Errorf("a share on a computer the caller does not manage: %v", err)
	}
}
