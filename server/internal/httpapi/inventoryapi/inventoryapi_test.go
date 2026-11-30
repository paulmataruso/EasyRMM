package inventoryapi

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestNewReturnsNonNil(t *testing.T) {
	a := New(nil)
	if a == nil {
		t.Fatal("New returned nil")
	}
}

func TestRegisterDoesNotPanic(t *testing.T) {
	a := New(nil)
	mux := http.NewServeMux()
	a.Register(mux)
}

func TestChangesParsesSinceParam(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/devices/00000000-0000-0000-0000-000000000000/inventory/history?since=not-a-time", nil)
	r.SetPathValue("id", "00000000-0000-0000-0000-000000000000")
	w := httptest.NewRecorder()
	err := a.changes(w, r)
	if err == nil {
		t.Error("bad since should fail")
	}
}

func TestChangesRejectsInvalidLimit(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/devices/00000000-0000-0000-0000-000000000000/inventory/history?limit=0", nil)
	r.SetPathValue("id", "00000000-0000-0000-0000-000000000000")
	w := httptest.NewRecorder()
	err := a.changes(w, r)
	if err == nil {
		t.Error("limit=0 should fail")
	}
}

func TestChangesRejectsInvalidPathID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/devices/not-a-uuid/inventory/history", nil)
	r.SetPathValue("id", "not-a-uuid")
	w := httptest.NewRecorder()
	err := a.changes(w, r)
	if err == nil {
		t.Error("bad path id should fail")
	}
}

func TestSearchRejectsBadOrgID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/software?organizationId=bad", nil)
	w := httptest.NewRecorder()
	err := a.search(w, r)
	if err == nil {
		t.Error("bad organizationId should fail")
	}
}

func TestDeviceBadPathID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/devices/bad/inventory", nil)
	r.SetPathValue("id", "bad")
	w := httptest.NewRecorder()
	err := a.device(w, r)
	if err == nil {
		t.Error("bad id should fail")
	}
}

func TestDeviceSoftwareBadPathID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/devices/bad/software", nil)
	r.SetPathValue("id", "bad")
	w := httptest.NewRecorder()
	err := a.deviceSoftware(w, r)
	if err == nil {
		t.Error("bad id should fail")
	}
}

func TestHistoryBadPathID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/devices/bad/metrics", nil)
	r.SetPathValue("id", "bad")
	w := httptest.NewRecorder()
	err := a.history(w, r)
	if err == nil {
		t.Error("bad id should fail")
	}
}

func TestSearchBadSiteID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/software?siteId=bad", nil)
	w := httptest.NewRecorder()
	err := a.search(w, r)
	if err == nil {
		t.Error("bad siteId should fail")
	}
}

func TestSearchBadGroupID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/software?groupId=bad", nil)
	w := httptest.NewRecorder()
	err := a.search(w, r)
	if err == nil {
		t.Error("bad groupId should fail")
	}
}

func TestSoftwareDevicesRejectsBadOrgID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/software/devices?organizationId=bad", nil)
	w := httptest.NewRecorder()
	err := a.softwareDevices(w, r)
	if err == nil {
		t.Error("bad organizationId should fail")
	}
}

func TestSoftwareDevicesRejectsBadSiteID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/software/devices?siteId=bad", nil)
	w := httptest.NewRecorder()
	err := a.softwareDevices(w, r)
	if err == nil {
		t.Error("bad siteId should fail")
	}
}

func TestSoftwareDevicesRejectsBadGroupID(t *testing.T) {
	a := New(nil)
	r := httptest.NewRequest("GET", "/api/v1/software/devices?groupId=bad", nil)
	w := httptest.NewRecorder()
	err := a.softwareDevices(w, r)
	if err == nil {
		t.Error("bad groupId should fail")
	}
}
