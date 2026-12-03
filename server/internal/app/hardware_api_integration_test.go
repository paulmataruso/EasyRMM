//go:build integration

package app_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"net/http"
	"testing"
	"time"

	agentclient "github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// TestHardwareAPI sends hardware reports through the agent API, signed as
// agents sign them, and reads disk health through the console API
// (ADR-0065).
func TestHardwareAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	var token struct {
		Secret string `json:"secret"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/sites/"+hq.ID+"/enrollment-tokens", map[string]any{"name": "Disks", "expiresInDays": 1}, &token)
	ctx := context.Background()
	ac := h.agentClient()
	key := newKey(t)
	enr, err := ac.Enroll(ctx, token.Secret, key.Public().(ed25519.PublicKey), facts("hw-01"))
	if err != nil {
		t.Fatal(err)
	}
	ac.SetIdentity(enr.DeviceID, key)
	device := "/api/v1/devices/" + enr.DeviceID
	sign := func(b []byte) string {
		s, err := agentproto.Sign(key, enr.DeviceID, "POST", agentproto.PathHardware, b, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	send := func(b []byte, contentType string) response {
		t.Helper()
		req, _ := http.NewRequest("POST", h.srv.URL+agentproto.PathHardware, bytes.NewReader(b))
		req.Host = "rmm.test"
		req.Header.Set("Content-Type", contentType)
		req.Header.Set("Authorization", sign(b))
		resp, err := h.srv.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var buf bytes.Buffer
		_, _ = buf.ReadFrom(resp.Body)
		return response{status: resp.StatusCode, body: buf.Bytes(), header: resp.Header}
	}

	type diskView struct {
		Key, Name, State, Reason string
	}
	var disks struct{ Items []diskView }
	type deviceRow struct {
		ID         string `json:"id"`
		DiskHealth *struct {
			Label  string         `json:"label"`
			States map[string]int `json:"states"`
		} `json:"diskHealth"`
		HardwareHealth *struct {
			Label  string         `json:"label"`
			States map[string]int `json:"states"`
		} `json:"hardwareHealth"`
	}
	var list struct{ Items []deviceRow }
	listed := func(c *client, filter string) []deviceRow {
		t.Helper()
		c.expect(http.StatusOK, "GET", "/api/v1/devices?diskHealth="+filter, nil, &list)
		return list.Items
	}

	// Before any report: no disks, Not reported.
	admin.expect(http.StatusOK, "GET", device+"/disks", nil, &disks)
	if disks.Items == nil || len(disks.Items) != 0 {
		t.Errorf("before any report %+v", disks.Items)
	}
	if rows := listed(admin, "not_reported"); len(rows) != 1 || rows[0].DiskHealth != nil || rows[0].HardwareHealth != nil {
		t.Errorf("not reported %+v", rows)
	}
	hardwareListed := func(c *client, filter string) []deviceRow {
		t.Helper()
		c.expect(http.StatusOK, "GET", "/api/v1/devices?hardwareHealth="+filter, nil, &list)
		return list.Items
	}
	if rows := hardwareListed(admin, "not_reported"); len(rows) != 1 {
		t.Errorf("hardware not reported %+v", rows)
	}

	read := agentproto.Read
	notKept := agentproto.NotRead(agentproto.FactUnsupported, agentproto.ReasonNotKept)
	report := agentproto.HardwareReport{Disks: []agentproto.DiskHealth{
		{
			Name: "nvme0n1", Model: "Example NVMe 1TB", Serial: "N1", State: agentproto.FactRead, Protocol: agentproto.ProtocolNVMe,
			Route: "nvme", ReadAt: time.Now(), CriticalWarning: read(1 << 2), SMARTStatus: notKept, Thresholds: notKept,
			Temperature: read(41), TemperatureLimit: read(70), Wear: read(12), AvailableSpare: read(100), AvailableSpareThreshold: read(10),
			MediaErrors: read(0), ReallocatedSectors: notKept, PendingSectors: notKept, UncorrectableSectors: notKept,
			DriveErrors: read(2), PowerOnHours: read(5000), DataWritten: read(90000), UnsafeShutdowns: read(11), PowerMode: notKept,
		},
		{Name: "sdb", Model: "Example USB 2TB", Serial: "U1", State: agentproto.FactUnavailable, Reason: agentproto.ReasonUSBBridge},
	}}
	// Before it, the console route lists no hardware beyond disks.
	type itemView struct{ Kind, Key, State, Reason string }
	var items struct{ Items []itemView }
	admin.expect(http.StatusOK, "GET", device+"/hardware-health", nil, &items)
	if items.Items == nil || len(items.Items) != 0 {
		t.Errorf("before any report %+v", items.Items)
	}
	report.Batteries = &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNoBattery}}
	body, _ := json.Marshal(report)
	// The first report through the agent's own client.
	if err := ac.Hardware(ctx, body); err != nil {
		t.Fatal(err)
	}
	admin.expect(http.StatusOK, "GET", device+"/hardware-health", nil, &items)
	if len(items.Items) != 1 || items.Items[0].Kind != "battery" || items.Items[0].State != "unsupported" || items.Items[0].Reason != agentproto.ReasonNoBattery {
		t.Errorf("hardware health %+v", items.Items)
	}

	// The Devices list's hardware column: a computer with no battery says
	// unsupported, never healthy; the filters follow the disk filters'.
	if rows := hardwareListed(admin, "unsupported"); len(rows) != 1 || rows[0].HardwareHealth == nil ||
		rows[0].HardwareHealth.Label != "unsupported" || rows[0].HardwareHealth.States["unsupported"] != 1 {
		t.Errorf("hardware unsupported %+v", rows)
	}
	for _, f := range []string{"healthy", "failing", "not_reported"} {
		if rows := hardwareListed(admin, f); len(rows) != 0 {
			t.Errorf("hardware %s %+v", f, rows)
		}
	}
	wantStatus(t, admin.do("GET", "/api/v1/devices?hardwareHealth=reported", nil), http.StatusUnprocessableEntity, "validation_failed")

	// History and "read now".
	var trend struct {
		Kind   string
		Points []any
	}
	admin.expect(http.StatusOK, "GET", device+"/hardware-health/history?kind=battery&key=BAT0&days=30", nil, &trend)
	if trend.Kind != "battery" || trend.Points == nil || len(trend.Points) != 0 {
		t.Errorf("history %+v", trend)
	}
	wantStatus(t, admin.do("GET", device+"/hardware-health/history?kind=fan&key=x", nil), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("GET", device+"/hardware-health/history?kind=battery&key=x&days=abc", nil), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", device+"/hardware-health/read", nil), http.StatusNoContent, "")
	wantStatus(t, admin.do("POST", device+"/hardware-health/read", nil), http.StatusTooManyRequests, "read_now_too_soon")

	admin.expect(http.StatusOK, "GET", device+"/disks", nil, &disks)
	if len(disks.Items) != 2 || disks.Items[0].Name != "nvme0n1" || disks.Items[0].State != "failing" ||
		disks.Items[1].State != "unavailable" || disks.Items[1].Reason != agentproto.ReasonUSBBridge {
		t.Fatalf("disks %+v", disks.Items)
	}
	var detail struct {
		Name, State string
		History     []struct{ State string }
		Alerts      []any
	}
	admin.expect(http.StatusOK, "GET", device+"/disks/"+disks.Items[0].Key, nil, &detail)
	if detail.Name != "nvme0n1" || detail.State != "failing" || len(detail.History) != 1 || detail.History[0].State != "failing" || detail.Alerts == nil {
		t.Errorf("disk %+v", detail)
	}
	rows := listed(admin, "failing")
	if len(rows) != 1 || rows[0].DiskHealth == nil || rows[0].DiskHealth.Label != "failing" || rows[0].DiskHealth.States["unavailable"] != 1 {
		t.Errorf("failing devices %+v", rows)
	}
	if rows := listed(admin, "unavailable"); len(rows) != 1 {
		t.Errorf("devices with an unavailable disk %+v", rows)
	}
	if rows := listed(admin, "healthy"); len(rows) != 0 {
		t.Errorf("healthy devices %+v", rows)
	}
	wantStatus(t, admin.do("GET", "/api/v1/devices?diskHealth=reported", nil), http.StatusUnprocessableEntity, "validation_failed")

	// Read-Only users of the organization see disks; others do not.
	invite(t, h, admin, "rory@acme.example", []map[string]any{{"role": "read_only", "organizationId": acme}})
	viewer := h.client()
	viewer.signIn("rory@acme.example", "a long and unusual passphrase", "")
	viewer.expect(http.StatusOK, "GET", device+"/disks", nil, &disks)
	if len(disks.Items) != 2 {
		t.Errorf("read-only %+v", disks.Items)
	}
	viewer.expect(http.StatusOK, "GET", device+"/disks/"+disks.Items[0].Key, nil, &detail)
	viewer.expect(http.StatusOK, "GET", device+"/hardware-health/history?kind=battery&key=BAT0", nil, &trend)
	// A viewer may ask too (the Hardware tab asks when it opens); the admin's request above holds the 5 minutes.
	wantStatus(t, viewer.do("POST", device+"/hardware-health/read", nil), http.StatusTooManyRequests, "read_now_too_soon")
	// Drive self-tests write to the drive: a viewer may not; a super administrator may, and gets the job.
	selfTest := device + "/disks/" + disks.Items[0].Key + "/self-test"
	wantStatus(t, viewer.do("POST", selfTest, map[string]string{"action": "short"}), http.StatusForbidden, "forbidden")
	wantStatus(t, admin.do("POST", selfTest, map[string]string{"action": "abort"}), http.StatusUnprocessableEntity, "validation_failed")
	var started struct{ Kind string }
	admin.expect(http.StatusAccepted, "POST", selfTest, map[string]string{"action": "short"}, &started)
	if started.Kind != "disk_selftest" {
		t.Errorf("job %+v", started)
	}
	// The volume scan and the memory test are Windows' and, like a self-test, a super administrator's or a site administrator's:
	// this device is a Linux one, a viewer may not, and a bad request is refused before the computer is looked at.
	diagnose := device + "/windows-diagnostics"
	wantStatus(t, viewer.do("POST", diagnose, map[string]string{"action": "memtest"}), http.StatusForbidden, "forbidden")
	wantStatus(t, admin.do("POST", diagnose, map[string]string{"action": "repair"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", diagnose, map[string]string{"action": "memtest"}), http.StatusUnprocessableEntity, "validation_failed")
	var other idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations", map[string]string{"name": "Other"}, &other)
	invite(t, h, admin, "olga@other.example", []map[string]any{{"role": "org_admin", "organizationId": other.ID}})
	stranger := h.client()
	stranger.signIn("olga@other.example", "a long and unusual passphrase", "")
	wantStatus(t, stranger.do("GET", device+"/disks", nil), http.StatusNotFound, "not_found")
	wantStatus(t, stranger.do("GET", device+"/hardware-health/history?kind=battery&key=BAT0", nil), http.StatusNotFound, "not_found")
	wantStatus(t, stranger.do("POST", device+"/hardware-health/read", nil), http.StatusNotFound, "not_found")
	wantStatus(t, stranger.do("POST", selfTest, map[string]string{"action": "short"}), http.StatusNotFound, "not_found")
	wantStatus(t, stranger.do("POST", diagnose, map[string]string{"action": "memtest"}), http.StatusNotFound, "not_found")
	wantStatus(t, stranger.do("GET", device+"/disks/"+disks.Items[0].Key, nil), http.StatusNotFound, "not_found")
	if rows := listed(stranger, "failing"); len(rows) != 0 {
		t.Errorf("another organization's failing devices %+v", rows)
	}
	wantStatus(t, admin.do("GET", device+"/disks/"+"00000000000000000000000000000000", nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("GET", "/api/v1/devices/00000000-0000-4000-8000-000000000000/disks", nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("GET", "/api/v1/devices/nope/disks", nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("GET", "/api/v1/devices/nope/disks/"+disks.Items[0].Key, nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("GET", "/api/v1/devices/nope/hardware-health", nil), http.StatusNotFound, "not_found")
	wantStatus(t, stranger.do("GET", device+"/hardware-health", nil), http.StatusNotFound, "not_found")
	wantStatus(t, h.client().do("GET", device+"/disks", nil), http.StatusUnauthorized, "")

	// Reports the agent API refuses.
	wantStatus(t, send(body, "text/plain"), http.StatusUnsupportedMediaType, "unsupported_media_type")
	if err := ac.Hardware(ctx, []byte(`{"disks":[1]}`)); agentclient.Code(err) != "hardware_invalid" {
		t.Errorf("junk through the client: %v", err)
	}
	big := bytes.Repeat([]byte(" "), agentproto.MaxHardwareBody+1)
	wantStatus(t, send(big, "application/json"), http.StatusRequestEntityTooLarge, "")
	wantStatus(t, h.raw("POST", agentproto.PathHardware, body, ""), http.StatusUnauthorized, "agent_unauthorized")

	// One report in 10 minutes, with bursts of 6: the first report, the
	// junk one and the 415 spent three (a token is spent once the signature
	// is verified; the oversized one was refused before).
	sent := 3
	for ; sent < 20; sent++ {
		r := send(body, "application/json")
		if r.status == http.StatusTooManyRequests {
			wantStatus(t, r, http.StatusTooManyRequests, "rate_limited")
			break
		}
		wantStatus(t, r, http.StatusNoContent, "")
	}
	if sent != 6 {
		t.Errorf("limited after %d reports, want 6", sent)
	}
}
