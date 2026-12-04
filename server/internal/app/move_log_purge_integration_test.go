//go:build integration

package app_test

import (
	"net/http"
	"testing"
)

// The move dialog's purge offer (ADR-0060): a device moved to another
// organization can have the logs it leaves behind deleted after seven days.
// The request is audited, can be listed and canceled, and returns with the
// device: coming back to the organization ends it.
func TestMoveWithPurgeOfTheEarlierLogs(t *testing.T) {
	f := newMoveFixture(t)
	d := f.device(t, "p-01", f.acme, f.hq, nil)
	keep := f.device(t, "keep-01", f.acme, f.hq, nil)

	var res struct {
		Moved              int `json:"moved"`
		LogPurgesRequested int `json:"logPurgesRequested"`
	}
	body := move([]string{d, keep}, f.main, nil)
	body["purgeOldLogs"] = true
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", body, &res)
	if res.Moved != 2 || res.LogPurgesRequested != 2 {
		t.Fatalf("result %+v", res)
	}
	if c := f.count(t, `SELECT count(*) FROM log_device_purges WHERE organization_id = $1 AND due_at > now() + interval '6 days 23 hours'`, f.acme); c != 2 {
		t.Fatalf("%d purges recorded for Acme about seven days out, want 2", c)
	}
	if c := f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'logs.purge_requested' AND organization_id = $1`, f.acme); c != 2 {
		t.Errorf("%d audit records of the request", c)
	}

	var list struct {
		Items []struct {
			ID         string `json:"id"`
			DeviceName string `json:"deviceName"`
		} `json:"items"`
	}
	f.admin.expect(http.StatusOK, "GET", "/api/v1/logs/scheduled-purges?deviceId="+d, nil, &list)
	if len(list.Items) != 1 || list.Items[0].DeviceName != "p-01" {
		t.Fatalf("list %+v", list)
	}
	f.admin.expect(http.StatusNoContent, "DELETE", "/api/v1/logs/scheduled-purges/"+list.Items[0].ID, nil, nil)
	if c := f.count(t, `SELECT count(*) FROM log_device_purges WHERE device_id = $1`, d); c != 0 {
		t.Fatal("the canceled purge is still there")
	}
	if c := f.count(t, `SELECT count(*) FROM audit_log WHERE action = 'logs.purge_canceled' AND device_id = $1`, d); c != 1 {
		t.Error("the cancel is not audited")
	}

	// Back to Acme: the purge that waited for Acme's logs would delete the ones it collects now.
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", move([]string{keep}, f.hq, nil), &res)
	if c := f.count(t, `SELECT count(*) FROM log_device_purges WHERE device_id = $1`, keep); c != 0 {
		t.Fatal("the purge stayed after the device came back")
	}

	// A move within an organization asks for nothing.
	other := f.device(t, "w-01", f.acme, f.hq, nil)
	body = move([]string{other}, f.branch, nil)
	body["purgeOldLogs"] = true
	f.admin.expect(http.StatusOK, "POST", "/api/v1/devices/move", body, &res)
	if res.LogPurgesRequested != 0 {
		t.Fatalf("a move inside the organization requested a purge: %+v", res)
	}
}
