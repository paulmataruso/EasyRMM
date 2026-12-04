//go:build integration

package app_test

import (
	"context"
	"crypto/ed25519"
	"net/http"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// TestBulkDeviceRemovalAPI removes several devices at once (ADR-0050): a second
// factor first, each device on its own, one that cannot be removed listed with
// the reason, and one audit record for the request.
func TestBulkDeviceRemovalAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, totp := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	var tok struct {
		Secret string `json:"secret"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/sites/"+hq.ID+"/enrollment-tokens", map[string]any{"name": "t", "expiresInDays": 1}, &tok)
	ctx := context.Background()
	enroll := func(host string) string {
		t.Helper()
		key := newKey(t)
		c := h.agentClient()
		resp, err := c.Enroll(ctx, tok.Secret, key.Public().(ed25519.PublicKey), facts(host))
		if err != nil {
			t.Fatal(err)
		}
		return resp.DeviceID
	}
	a, b, c := enroll("bulk-a"), enroll("bulk-b"), enroll("bulk-c")
	ghost := "00000000-0000-4000-8000-000000000000"
	type outcome struct {
		Asked, Removed, Failed int
		Results                []struct {
			ID      string `json:"id"`
			Name    string `json:"name"`
			OK      bool   `json:"ok"`
			Status  string `json:"status"`
			Code    string `json:"code"`
			Message string `json:"message"`
		}
	}

	// Nothing happens without a second factor.
	wantStatus(t, admin.do("POST", "/api/v1/devices/bulk-removal", map[string]any{"deviceIds": []string{a}}), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, totp, time.Now().Add(30*time.Second))}, nil)
	var d struct {
		Removal *struct{} `json:"removal"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/devices/"+a, nil, &d)
	if d.Removal != nil {
		t.Fatal("removal asked without a second factor")
	}

	wantStatus(t, admin.do("POST", "/api/v1/devices/bulk-removal", map[string]any{"deviceIds": []string{}}), http.StatusUnprocessableEntity, "validation_failed")

	// Two devices, one twice, and one that does not exist: the others are still asked.
	var out outcome
	admin.expect(http.StatusOK, "POST", "/api/v1/devices/bulk-removal", map[string]any{"deviceIds": []string{a, b, a, ghost}}, &out)
	if out.Asked != 2 || out.Removed != 0 || out.Failed != 1 || len(out.Results) != 3 {
		t.Fatalf("outcome %+v", out)
	}
	for _, r := range out.Results {
		switch r.ID {
		case a, b:
			if !r.OK || r.Status != "asked" || r.Name == "" {
				t.Errorf("%+v", r)
			}
		case ghost:
			if r.OK || r.Code != "not_found" || r.Message == "" {
				t.Errorf("ghost %+v", r)
			}
		default:
			t.Errorf("unexpected %+v", r)
		}
	}
	for _, id := range []string{a, b} {
		admin.expect(http.StatusOK, "GET", "/api/v1/devices/"+id, nil, &d)
		if d.Removal == nil {
			t.Errorf("%s was not asked to remove itself", id)
		}
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/devices/"+c, nil, &d)
	if d.Removal != nil {
		t.Error("a device not chosen was asked")
	}

	// By force the devices are gone at once, the one asked before included.
	admin.expect(http.StatusOK, "POST", "/api/v1/devices/bulk-removal", map[string]any{"deviceIds": []string{a, c}, "force": true}, &out)
	if out.Removed != 2 || out.Asked != 0 || out.Failed != 0 {
		t.Fatalf("forced outcome %+v", out)
	}
	wantStatus(t, admin.do("GET", "/api/v1/devices/"+a, nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("GET", "/api/v1/devices/"+c, nil), http.StatusNotFound, "not_found")
	admin.expect(http.StatusOK, "GET", "/api/v1/devices/"+b, nil, &d)

	for action, want := range map[string]int{"device.bulk_removal": 2, "device.removal_request": 2, "device.remove": 2} {
		var n int
		if err := h.db.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE action = $1`, action).Scan(&n)
		}); err != nil {
			t.Fatal(err)
		}
		if n != want {
			t.Errorf("%s audited %d times, want %d", action, n, want)
		}
	}
}
