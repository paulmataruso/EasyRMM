package reportsapi

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/reports"
)

func TestQueryDefaults(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/v1/reports/security", nil)
	q, err := query(r)
	if err != nil {
		t.Fatal(err)
	}
	if q.Days != reports.DefaultDays {
		t.Errorf("Days = %d, want %d", q.Days, reports.DefaultDays)
	}
	if q.OfflineDays != 0 || q.DiskPercent != 0 {
		t.Errorf("OfflineDays=%d DiskPercent=%d", q.OfflineDays, q.DiskPercent)
	}
}

func TestQueryStringParams(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/v1/reports/security?platform=windows&q=search&severity=high&compliance=fail&category=os&result=ok&posture=meets", nil)
	q, err := query(r)
	if err != nil {
		t.Fatal(err)
	}
	if q.Platform != "windows" || q.Search != "search" || q.Severity != "high" {
		t.Errorf("strings: platform=%q search=%q severity=%q", q.Platform, q.Search, q.Severity)
	}
	if q.Compliance != "fail" || q.Category != "os" || q.Result != "ok" || q.Posture != "meets" {
		t.Errorf("compliance=%q category=%q result=%q posture=%q", q.Compliance, q.Category, q.Result, q.Posture)
	}
}

func TestQueryDaysRange(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/v1/reports/x?days=7", nil)
	q, err := query(r)
	if err != nil {
		t.Fatal(err)
	}
	if q.Days != 7 {
		t.Errorf("Days = %d", q.Days)
	}
}

func TestQueryDaysInvalid(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/v1/reports/x?days=0", nil)
	if _, err := query(r); err == nil {
		t.Error("days=0 should fail")
	}
	r2 := httptest.NewRequest("GET", "/api/v1/reports/x?days=999", nil)
	if _, err := query(r2); err == nil {
		t.Error("days=999 should fail")
	}
	r3 := httptest.NewRequest("GET", "/api/v1/reports/x?days=abc", nil)
	if _, err := query(r3); err == nil {
		t.Error("days=abc should fail")
	}
}

func TestQueryOfflineDays(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/v1/reports/x?offlineDays=30", nil)
	q, err := query(r)
	if err != nil {
		t.Fatal(err)
	}
	if q.OfflineDays != 30 {
		t.Errorf("OfflineDays = %d", q.OfflineDays)
	}
}

func TestQueryDiskPercent(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/v1/reports/x?diskPercent=90", nil)
	q, err := query(r)
	if err != nil {
		t.Fatal(err)
	}
	if q.DiskPercent != 90 {
		t.Errorf("DiskPercent = %d", q.DiskPercent)
	}
}

func TestQueryDiskPercentInvalid(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/v1/reports/x?diskPercent=101", nil)
	if _, err := query(r); err == nil {
		t.Error("diskPercent=101 should fail")
	}
}

func TestQueryOrganizationID(t *testing.T) {
	r := httptest.NewRequest("GET", "/api/v1/reports/x?organizationId=not-a-uuid", nil)
	if _, err := query(r); err == nil {
		t.Error("bad organizationId should fail")
	}
}

func TestShowOrCSVRoutingCSV(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/reports/security?format=csv&days=0", nil)
	w := httptest.NewRecorder()
	err := a.showOrCSV(w, r)
	if err == nil {
		t.Error("bad query should fail before service call")
	}
}

func TestShowOrCSVRoutingShow(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/reports/security?days=0", nil)
	w := httptest.NewRecorder()
	err := a.showOrCSV(w, r)
	if err == nil {
		t.Error("bad query should fail before service call")
	}
}

func TestShowQueryError(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/reports/security?organizationId=invalid", nil)
	w := httptest.NewRecorder()
	err := a.show(w, r)
	if err == nil {
		t.Error("bad organizationId should fail")
	}
}

func TestCSVQueryError(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/reports/security?format=csv&siteId=invalid", nil)
	w := httptest.NewRecorder()
	err := a.csv(w, r)
	if err == nil {
		t.Error("bad siteId should fail")
	}
}

func TestListSchedulesQueryError(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/reports/schedules?organizationId=invalid", nil)
	w := httptest.NewRecorder()
	err := a.listSchedules(w, r)
	if err == nil {
		t.Error("bad organizationId should fail")
	}
}

func TestListSchedulesSiteIDError(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/reports/schedules?siteId=bad", nil)
	w := httptest.NewRecorder()
	err := a.listSchedules(w, r)
	if err == nil {
		t.Error("bad siteId should fail")
	}
}

func TestGetSchedulePathError(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/reports/schedules/not-uuid", nil)
	r.SetPathValue("id", "not-uuid")
	w := httptest.NewRecorder()
	err := a.getSchedule(w, r)
	if err == nil {
		t.Error("bad id should fail")
	}
}

func TestUpdateSchedulePathError(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("PUT", "/api/v1/reports/schedules/bad-id", nil)
	r.SetPathValue("id", "bad-id")
	w := httptest.NewRecorder()
	err := a.updateSchedule(w, r)
	if err == nil {
		t.Error("bad id should fail")
	}
}

func TestDeleteSchedulePathError(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("DELETE", "/api/v1/reports/schedules/bad-id", nil)
	r.SetPathValue("id", "bad-id")
	w := httptest.NewRecorder()
	err := a.deleteSchedule(w, r)
	if err == nil {
		t.Error("bad id should fail")
	}
}

func TestRunSchedulePathError(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("POST", "/api/v1/reports/schedules/bad-id/run", nil)
	r.SetPathValue("id", "bad-id")
	w := httptest.NewRecorder()
	err := a.runSchedule(w, r)
	if err == nil {
		t.Error("bad id should fail")
	}
}

func TestNewSetsFields(t *testing.T) {
	a := New(nil, nil, nil)
	if a == nil {
		t.Fatal("New returned nil")
	}
}

func TestRegisterDoesNotPanic(t *testing.T) {
	a := New(nil, nil, nil)
	mux := http.NewServeMux()
	a.Register(mux)
}
