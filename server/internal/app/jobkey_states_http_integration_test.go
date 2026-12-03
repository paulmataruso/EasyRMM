//go:build integration

package app_test

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The devices' states and the re-pin helper through the API (ADR-0057,
// Console): readable by a super administrator only, and a device that does
// not exist is not found.
func TestHTTPJobKeyDeviceStates(t *testing.T) {
	h := newHarness(t, false)
	admin := h.client()
	setup, _ := os.ReadFile(filepath.Join(h.dataDir, "setup-token"))
	const pw = "correct horse battery staple"
	admin.expect(http.StatusNoContent, "POST", "/api/v1/setup", map[string]string{"token": strings.TrimSpace(string(setup)),
		"email": "admin@msp.example", "displayName": "Ada", "password": pw}, nil)
	admin.signIn("admin@msp.example", pw, "")
	const base = "/api/v1/settings/job-key"

	var st struct {
		DeviceStates []struct {
			State   string `json:"state"`
			Devices int    `json:"devices"`
		} `json:"deviceStates"`
	}
	admin.expect(http.StatusOK, "GET", base, nil, &st)
	if len(st.DeviceStates) != 7 || st.DeviceStates[0].State != "current" || st.DeviceStates[5].State != "not_reporting" || st.DeviceStates[6].State != "cannot_follow" {
		t.Fatalf("status states: %+v", st.DeviceStates)
	}
	var list struct {
		Counts  []struct{ State string } `json:"counts"`
		Devices []struct{ ID string }    `json:"devices"`
	}
	admin.expect(http.StatusOK, "GET", base+"/devices?state=needs_repin&limit=10", nil, &list)
	if len(list.Counts) != 7 || len(list.Devices) != 0 {
		t.Fatalf("the list: %+v", list)
	}
	if r := admin.do("GET", base+"/devices?state=nonsense", nil); r.status != http.StatusUnprocessableEntity {
		t.Fatalf("a bad state: %d %s", r.status, r.body)
	}
	if r := admin.do("GET", base+"/devices?limit=0", nil); r.status != http.StatusUnprocessableEntity {
		t.Fatalf("a bad limit: %d %s", r.status, r.body)
	}
	if r := admin.do("GET", "/api/v1/devices/00000000-0000-0000-0000-000000000001/job-key", nil); r.status != http.StatusNotFound {
		t.Fatalf("an unknown device: %d %s", r.status, r.body)
	}
	if r := h.client().do("GET", base+"/devices", nil); r.status != http.StatusUnauthorized {
		t.Fatalf("signed out: %d %s", r.status, r.body)
	}
}
