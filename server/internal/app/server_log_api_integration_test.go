//go:build integration

package app_test

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/serverlog"
)

// TestServerLogThroughTheServer: the server's log is read by super
// administrators only, with its filters and pages (ADR-0124).
func TestServerLogThroughTheServer(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)

	records := serverlog.NewRecorder()
	log := records.Wrap(slog.New(slog.NewTextHandler(io.Discard, nil)))
	log.With("request_id", "r1").Info("http request", "method", "GET", "path", "/x", "status", 200, "duration_ms", int64(1))
	log.Warn("first")
	log.Error("second")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	records.Run(ctx, h.db.DB)
	h.deps.ServerLog.Use(records)

	var out struct {
		Items []struct {
			ID      string `json:"id"`
			Level   string `json:"level"`
			Message string `json:"message"`
		} `json:"items"`
		Next          string `json:"next"`
		RetentionDays int    `json:"retentionDays"`
		Dropped       struct {
			Count int `json:"count"`
		} `json:"dropped"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/server-log?limit=1", nil, &out)
	if len(out.Items) != 1 || out.Items[0].Message != "second" || out.Next == "" || out.RetentionDays != 14 || out.Dropped.Count != 0 {
		t.Fatalf("%+v", out)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/server-log?limit=5&before="+out.Next, nil, &out)
	if len(out.Items) != 1 || out.Items[0].Message != "first" || out.Items[0].Level != "warn" {
		t.Fatalf("the routine request is hidden unless asked for: %+v", out)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/server-log?routine=show&level=all&requestId=r1&from=2000-01-01T00:00:00Z&to=2999-01-01T00:00:00Z&q=x", nil, &out)
	if len(out.Items) != 1 || out.Items[0].Message != "http request" {
		t.Fatalf("%+v", out)
	}
	for _, bad := range []string{"level=loud", "routine=maybe", "from=yesterday", "limit=501", "before=x", "requestId=%00", "q=%00"} {
		wantStatus(t, admin.do("GET", "/api/v1/server-log?"+bad, nil), http.StatusUnprocessableEntity, "validation_failed")
	}

	acme := orgID(t, admin, "Acme")
	invite(t, h, admin, "otto@acme.example", []map[string]any{{"role": "org_admin", "organizationId": acme}})
	other := h.client()
	other.signIn("otto@acme.example", "a long and unusual passphrase", "")
	wantStatus(t, other.do("GET", "/api/v1/server-log", nil), http.StatusForbidden, "")
	wantStatus(t, h.client().do("GET", "/api/v1/server-log", nil), http.StatusUnauthorized, "")
}
