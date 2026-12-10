package softwareapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/pkgindex"
	"github.com/paulmataruso/easyrmm/server/internal/pkgsearch"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

type fakeIndex struct {
	answer    *pkgindex.Answer
	ok        bool
	err       error
	source, q string
	device    uuid.UUID
	refreshed int
	busy      bool
	status    pkgindex.Status
}

func (f *fakeIndex) Search(_ context.Context, _ access.Caller, source, q string, device uuid.UUID) (*pkgindex.Answer, bool, error) {
	f.source, f.q, f.device = source, q, device
	return f.answer, f.ok, f.err
}

func (f *fakeIndex) RefreshNow(context.Context, access.Caller) error {
	if f.busy {
		return pkgindex.ErrBusy
	}
	f.refreshed++
	return nil
}

func (f *fakeIndex) Status(context.Context) (pkgindex.Status, error) { return f.status, nil }

func TestPackageSearchAnswersFromTheIndex(t *testing.T) {
	at := time.Date(2026, 12, 10, 3, 0, 0, 0, time.UTC)
	idx := &fakeIndex{ok: true, answer: &pkgindex.Answer{Release: "ubuntu:24.04", IndexedAt: &at,
		Hits: []pkgindex.Hit{{ID: "curl", Name: "curl", Version: "8.5", Summary: "transfer"}}}}
	a := &API{}
	a.UsePackageIndex(idx)
	var deviceCalls int
	a.UseDeviceSearch(func(context.Context, access.Caller, string, string, uuid.UUID) (*pkgsearch.Response, error) {
		deviceCalls++
		return &pkgsearch.Response{Results: []pkgsearch.Result{}, Via: pkgsearch.ViaDevice}, nil
	})
	dev := uuid.New()
	w, err := search(t, a, rbac.RoleTechnician, "/x?source=apt&q=curl&deviceId="+dev.String())
	if err != nil {
		t.Fatal(err)
	}
	var got pkgsearch.Response
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.Via != pkgsearch.ViaIndex || got.IndexedAt != "2026-12-10T03:00:00Z" || got.Release != "ubuntu:24.04" ||
		len(got.Results) != 1 || got.Results[0].ID != "curl" || got.Results[0].Source != "apt" || deviceCalls != 0 {
		t.Fatalf("answer = %+v (device calls %d)", got, deviceCalls)
	}
	if idx.source != "apt" || idx.q != "curl" || idx.device != dev || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("the index was asked %+v", idx)
	}
	// An explicit search on a computer skips the index.
	if _, err := search(t, a, rbac.RoleTechnician, "/x?source=apt&q=curl&via=device&deviceId="+dev.String()); err != nil || deviceCalls != 1 {
		t.Fatalf("via=device: calls=%d err=%v", deviceCalls, err)
	}
	// No index for what was asked: the search falls to a computer.
	idx.ok = false
	if _, err := search(t, a, rbac.RoleTechnician, "/x?source=apt&q=curl"); err != nil || deviceCalls != 2 {
		t.Fatalf("fallback: calls=%d err=%v", deviceCalls, err)
	}
	// A truncated answer says so.
	idx.ok, idx.answer = true, &pkgindex.Answer{Truncated: true, Release: "all", Hits: []pkgindex.Hit{{ID: "a"}}}
	w, _ = search(t, a, rbac.RoleTechnician, "/x?source=winget&q=git")
	_ = json.Unmarshal(w.Body.Bytes(), &got)
	if !got.Truncated || got.Note == "" {
		t.Fatalf("truncated: %+v", got)
	}
	// An error of the index is the caller's error; the permission rule still holds.
	idx.err = errors.New("db down")
	if _, err := search(t, a, rbac.RoleTechnician, "/x?source=winget&q=git"); err == nil {
		t.Fatal("an index error was swallowed")
	}
	if _, err := search(t, a, rbac.RoleReadOnly, "/x?source=winget&q=git"); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("read-only: %v", err)
	}
}

func TestPackageSearchIndexIsRateLimited(t *testing.T) {
	a := &API{}
	a.UsePackageIndex(&fakeIndex{ok: true, answer: &pkgindex.Answer{}})
	r := asRole(t, rbac.RoleTechnician, "/x?source=winget&q=git")
	var limited bool
	for range indexSearchBurst + 5 {
		if err := a.packageSearch(httptest.NewRecorder(), r); err != nil {
			limited = true
			break
		}
	}
	if !limited {
		t.Fatal("an endless run of searches was not limited")
	}
}

func TestPackageIndexRefreshAndStatus(t *testing.T) {
	at := time.Date(2026, 12, 10, 3, 0, 0, 0, time.UTC)
	idx := &fakeIndex{status: pkgindex.Status{Enabled: true, Refreshing: true,
		Indexes: []pkgindex.State{{Target: pkgindex.Target{Source: "winget", Release: "all"}, Rows: 16862, FetchedAt: &at, Error: ""}}}}
	a := &API{}
	post := func(role rbac.Role) (*httptest.ResponseRecorder, error) {
		r := asRole(t, role, "/x")
		r.Method = http.MethodPost
		w := httptest.NewRecorder()
		return w, a.refreshPackageIndex(w, r)
	}
	// No index wired.
	if _, err := post(rbac.RoleTechnician); err == nil {
		t.Fatal("refresh answered with no index")
	}
	a.UsePackageIndex(idx)
	if _, err := post(rbac.RoleReadOnly); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("read-only refresh: %v", err)
	}
	if idx.refreshed != 0 {
		t.Fatal("a refresh started without permission")
	}
	w, err := post(rbac.RoleTechnician)
	if err != nil || w.Code != http.StatusAccepted || idx.refreshed != 1 {
		t.Fatalf("refresh: %d %v (%d)", w.Code, err, idx.refreshed)
	}
	// One at a time.
	idx.busy = true
	if _, err := post(rbac.RoleSuperAdmin); !errors.Is(err, pkgindex.ErrBusy) {
		t.Fatalf("busy: %v", err)
	}

	w2 := httptest.NewRecorder()
	if err := a.packageIndexStatus(w2, asRole(t, rbac.RoleReadOnly, "/x")); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("read-only status: %v", err)
	}
	w2 = httptest.NewRecorder()
	if err := a.packageIndexStatus(w2, asRole(t, rbac.RoleTechnician, "/x")); err != nil {
		t.Fatal(err)
	}
	var st PackageIndexStatus
	if err := json.Unmarshal(w2.Body.Bytes(), &st); err != nil || !st.Enabled || !st.Refreshing || len(st.Indexes) != 1 ||
		st.Indexes[0].Rows != 16862 || st.Indexes[0].FetchedAt != "2026-12-10T03:00:00Z" {
		t.Fatalf("status = %+v %v", st, err)
	}
}
