//go:build integration

package easypatch

import (
	"slices"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// TestRepairWindowsUpdate: the device's Repair Windows Update action. It needs
// the patch.manage permission on the device, goes to the engine as the
// device's job with the choice to reset the store and nothing else, is
// audited, and says what the engine refuses as the device's outcome. The
// health the engine reports comes back with the device. web-01 is a Windows
// endpoint, db-01 a Linux one.
func TestRepairWindowsUpdate(t *testing.T) {
	f := newPatching(t)
	ctx := f.ctx
	f.ep.Set(func() { f.e1.Windows = true })

	// Whoever may see the device sees what is wrong; nothing is wrong yet.
	d, err := f.svc.Device(ctx, f.viewer, f.web)
	if err != nil || d.Endpoint == nil || d.Endpoint.WindowsUpdateHealth != nil || !slices.Contains(d.Endpoint.AgentCapabilities, AgentCanRepairWindowsUpdate) {
		t.Fatalf("healthy device: %+v, %v", d.Endpoint, err)
	}
	f.ep.Set(func() {
		f.e1.WindowsUpdateHealth = map[string]any{"cause": "services", "detail": "Windows Update needs services that are not available: wuauserv is disabled."}
	})
	d, err = f.svc.Device(ctx, f.viewer, f.web)
	if err != nil || d.Endpoint.WindowsUpdateHealth == nil || d.Endpoint.WindowsUpdateHealth.Cause != "services" ||
		d.Endpoint.WindowsUpdateHealth.Detail != "Windows Update needs services that are not available: wuauserv is disabled." {
		t.Fatalf("broken device: %+v, %v", d.Endpoint, err)
	}

	// Who may ask.
	_, err = f.svc.RepairWindowsUpdate(ctx, f.viewer, f.web, RepairInput{})
	wantErr(t, err, apperr.KindForbidden, "")
	_, err = f.svc.RepairWindowsUpdate(ctx, f.outsider, f.web, RepairInput{})
	wantErr(t, err, apperr.KindNotFound, "")
	_, err = f.svc.RepairWindowsUpdate(ctx, f.tech, f.lab, RepairInput{})
	wantErr(t, err, apperr.KindConflict, "easypatch_no_agent")
	if reqs := f.ep.RequestsTo("POST", "/api/v1/endpoints/"+f.e1.ID.String()+"/repair-windows-update"); len(reqs) != 0 {
		t.Fatalf("refused requests reached the engine: %+v", reqs)
	}

	// The repair, with the store reset.
	res, err := f.svc.RepairWindowsUpdate(ctx, f.tech, f.web, RepairInput{ResetStore: true})
	if err != nil || res.Succeeded != 1 || res.Results[0].JobID == nil || res.Results[0].DeviceName != "web-01" {
		t.Fatalf("repair: %+v, %v", res, err)
	}
	reqs := f.ep.RequestsTo("POST", "/api/v1/endpoints/"+f.e1.ID.String()+"/repair-windows-update")
	if len(reqs) != 1 || reqs[0].Body["resetStore"] != true || len(reqs[0].Body) != 1 || reqs[0].Statement.Name != "tess@example.com" {
		t.Fatalf("repair request: %+v", reqs)
	}
	got := f.audits("patch.repair_windows_update")
	if len(got) != 1 || got[0].Label != "tess@example.com" || *got[0].Device != f.web || got[0].Details["jobId"] != res.Results[0].JobID.String() ||
		got[0].Details["resetStore"] != true || got[0].Details["endpointId"] != f.e1.ID.String() {
		t.Fatalf("repair audit: %+v", got)
	}

	// A second repair while the first waits is the engine's refusal, said as the device's outcome.
	res, err = f.svc.RepairWindowsUpdate(ctx, f.tech, f.web, RepairInput{})
	if err != nil || res.Failed != 1 || res.Results[0].OK || res.Results[0].Message == "" {
		t.Fatalf("second repair: %+v, %v", res, err)
	}
	if got := f.audits("patch.repair_windows_update"); len(got) != 1 {
		t.Fatalf("a refused repair was audited: %+v", got)
	}

	// Not on Linux, and not by an agent that cannot.
	res, err = f.svc.RepairWindowsUpdate(ctx, f.admin, f.db, RepairInput{})
	if err != nil || res.Failed != 1 || res.Results[0].OK {
		t.Fatalf("repair on Linux: %+v, %v", res, err)
	}
	f.ep.Set(func() { f.e2.Windows = true; f.e2.CannotRepairWindowsUpdate = true })
	res, err = f.svc.RepairWindowsUpdate(ctx, f.admin, f.db, RepairInput{})
	if err != nil || res.Failed != 1 || res.Results[0].OK ||
		res.Results[0].Message != "The patching engine refused: The EasyPatch agent on db-01 cannot repair Windows Update. Update it first." {
		t.Fatalf("repair by an old agent: %+v, %v", res, err)
	}
}
