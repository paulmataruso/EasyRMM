//go:build integration

package app_test

import (
	"net/http"
	"testing"
)

// TestLogSettingsAPI sets retention, mode and quotas for the platform and an
// organization (ADR-0060), and has the purge of a device's logs ask for
// org.manage in its organization.
func TestLogSettingsAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)

	type eff struct {
		RetentionDays          int    `json:"retentionDays"`
		Mode                   string `json:"mode"`
		DeviceDailyBytes       int64  `json:"deviceDailyBytes"`
		OrganizationDailyBytes int64  `json:"organizationDailyBytes"`
	}
	type view struct {
		Set struct {
			RetentionDays *int    `json:"retentionDays"`
			Mode          *string `json:"mode"`
		} `json:"set"`
		Effective  eff  `json:"effective"`
		StoreReady bool `json:"storeReady"`
	}
	var v view
	admin.expect(http.StatusOK, "GET", "/api/v1/settings/logs", nil, &v)
	if v.Effective.RetentionDays != 30 || v.Effective.Mode != "store" || v.Effective.DeviceDailyBytes != 256<<20 || v.Set.RetentionDays != nil || v.StoreReady {
		t.Fatalf("defaults %+v", v)
	}
	wantStatus(t, admin.do("PUT", "/api/v1/settings/logs", map[string]any{"retentionDays": 45}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("PUT", "/api/v1/settings/logs", map[string]any{"mode": "keep"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("PUT", "/api/v1/settings/logs", map[string]any{"deviceDailyBytes": 5}), http.StatusUnprocessableEntity, "validation_failed")
	admin.expect(http.StatusOK, "PUT", "/api/v1/settings/logs", map[string]any{"retentionDays": 90}, &v)
	if v.Effective.RetentionDays != 90 || v.Set.RetentionDays == nil {
		t.Fatalf("platform %+v", v)
	}

	// An organization inherits the platform's value until its own is set.
	acme := orgID(t, admin, "Acme")
	var o view
	admin.expect(http.StatusOK, "GET", "/api/v1/organizations/"+acme+"/log-settings", nil, &o)
	if o.Effective.RetentionDays != 90 || o.Set.RetentionDays != nil {
		t.Fatalf("inherited %+v", o)
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/organizations/"+acme+"/log-settings",
		map[string]any{"retentionDays": 365, "mode": "forward", "organizationDailyBytes": 5 << 30}, &o)
	if o.Effective.RetentionDays != 365 || o.Effective.Mode != "forward" || o.Effective.OrganizationDailyBytes != 5<<30 {
		t.Fatalf("organization %+v", o)
	}
	// A field left out inherits again.
	admin.expect(http.StatusOK, "PUT", "/api/v1/organizations/"+acme+"/log-settings", map[string]any{"mode": "store"}, &o)
	if o.Effective.RetentionDays != 90 || o.Effective.Mode != "store" || o.Effective.OrganizationDailyBytes != 0 {
		t.Fatalf("after leaving fields out %+v", o)
	}

	// The store's size cap is the platform's; an organization's share of the disk is its own.
	wantStatus(t, admin.do("PUT", "/api/v1/settings/logs", map[string]any{"maxSizeBytes": 5}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("PUT", "/api/v1/organizations/"+acme+"/log-settings", map[string]any{"sharePercent": 101}), http.StatusUnprocessableEntity, "validation_failed")
	var space struct {
		Effective struct {
			MaxSizeBytes int64 `json:"maxSizeBytes"`
			SharePercent int   `json:"sharePercent"`
		} `json:"effective"`
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/settings/logs", map[string]any{"retentionDays": 90, "maxSizeBytes": 50 << 30, "sharePercent": 40}, &space)
	if space.Effective.MaxSizeBytes != 50<<30 || space.Effective.SharePercent != 40 {
		t.Fatalf("platform cap and share %+v", space)
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/organizations/"+acme+"/log-settings", map[string]any{"mode": "store", "sharePercent": 10}, &space)
	if space.Effective.SharePercent != 10 || space.Effective.MaxSizeBytes != 50<<30 {
		t.Fatalf("organization share %+v", space)
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/organizations/"+acme+"/log-settings", map[string]any{"mode": "store"}, &o)
	admin.expect(http.StatusOK, "PUT", "/api/v1/settings/logs", map[string]any{"retentionDays": 90}, &v)

	// Without a log store, usage, the disk and purging say so.
	wantStatus(t, admin.do("GET", "/api/v1/logs/usage", nil), http.StatusServiceUnavailable, "logs_unavailable")
	wantStatus(t, admin.do("GET", "/api/v1/logs/space", nil), http.StatusServiceUnavailable, "logs_unavailable")
	var entries struct {
		Items []struct {
			Action string `json:"action"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/audit?action=logs.settings_update", nil, &entries)
	if len(entries.Items) != 7 {
		t.Fatalf("settings changes audited %d times, want 7", len(entries.Items))
	}

	// Who may do what: an organization's administrator reads its settings
	// and purges its devices' logs; the settings are the platform's.
	invite(t, h, admin, "olive@acme.example", []map[string]any{{"role": "org_admin", "organizationId": acme}})
	org := h.client()
	org.signIn("olive@acme.example", "a long and unusual passphrase", "")
	org.expect(http.StatusOK, "GET", "/api/v1/organizations/"+acme+"/log-settings", nil, &o)
	wantStatus(t, org.do("PUT", "/api/v1/organizations/"+acme+"/log-settings", map[string]any{"mode": "forward"}), http.StatusForbidden, "forbidden")
	wantStatus(t, org.do("GET", "/api/v1/settings/logs", nil), http.StatusForbidden, "forbidden")
	wantStatus(t, org.do("GET", "/api/v1/logs/usage", nil), http.StatusForbidden, "forbidden")
	wantStatus(t, org.do("DELETE", "/api/v1/devices/00000000-0000-0000-0000-000000000000/logs/purge", nil), http.StatusNotFound, "")
	wantStatus(t, h.client().do("GET", "/api/v1/settings/logs", nil), http.StatusUnauthorized, "")
}
