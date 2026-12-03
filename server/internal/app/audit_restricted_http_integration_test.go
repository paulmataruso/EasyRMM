//go:build integration

package app_test

import (
	"context"
	"net"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
)

// A server that starts without the audit log's identity row is restricted
// (ADR-0062): it writes no record, a super administrator signs in and ends
// it from the console, behind step-up, with the options of `audit restored`.
func TestHTTPAuditRestrictedState(t *testing.T) {
	h := newHarness(t, false)
	admin, secret := setUp(t, h)
	acme := orgID(t, admin, "Acme")

	// A collector that must receive nothing while the log is restricted.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	received := make(chan struct{}, 8)
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			received <- struct{}{}
			_ = c.Close()
		}
	}()
	admin.expect(http.StatusCreated, "POST", "/api/v1/syslog-destinations",
		map[string]any{"name": "Audit log", "carriesAudit": true, "enabled": true, "transport": "tcp", "host": "127.0.0.1", "port": ln.Addr().(*net.TCPAddr).Port, "facility": 13, "startFrom": "now"}, nil)
	invite(t, h, admin, "olive@acme.example", []map[string]any{{"role": "org_admin", "organizationId": acme}})
	org := h.client()
	oliveSecret := org.signIn("olive@acme.example", "a long and unusual passphrase", "")

	const stateURL, restoredURL = "/api/v1/audit/state", "/api/v1/audit/restored"
	type state struct {
		Restricted bool   `json:"restricted"`
		Reason     string `json:"reason"`
	}
	var st state
	admin.expect(http.StatusOK, "GET", stateURL, nil, &st)
	if st.Restricted {
		t.Fatalf("a fresh server is restricted: %+v", st)
	}

	// The identity row goes missing, and the server starts restricted.
	conn, err := pgx.Connect(context.Background(), h.db.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close(context.Background()) }()
	var before int64
	if err := conn.QueryRow(context.Background(), `SELECT max(id) FROM audit_log`).Scan(&before); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec(context.Background(), `DELETE FROM audit_log_identity`); err != nil {
		t.Fatal(err)
	}
	h.deps.Audit.Restrict(audit.ReasonIdentityMissing)

	admin.expect(http.StatusOK, "GET", stateURL, nil, &st)
	if !st.Restricted || st.Reason != "identity_missing" {
		t.Fatalf("state: %+v", st)
	}
	// Every record is refused, and so every change that has one.
	wantStatus(t, admin.do("POST", "/api/v1/organizations", map[string]string{"name": "Globex"}), http.StatusServiceUnavailable, "audit_restricted")
	// Signing in still works: its record goes to the server's log only.
	again := h.client()
	again.signIn("olive@acme.example", "a long and unusual passphrase", oliveSecret)

	// Forwarding is held, and sends nothing.
	if n, err := h.deps.AuditFwd.Forward(context.Background()); err != nil || n != 0 {
		t.Fatalf("forward while restricted: %d %v", n, err)
	}
	select {
	case <-received:
		t.Fatal("the collector received a connection while the log was restricted")
	case <-time.After(300 * time.Millisecond):
	}

	// Only a super administrator, and only after step-up.
	wantStatus(t, org.do("POST", restoredURL, map[string]any{}), http.StatusForbidden, "forbidden")
	wantStatus(t, h.client().do("POST", restoredURL, map[string]any{}), http.StatusUnauthorized, "")
	again.expect(http.StatusOK, "GET", stateURL, nil, &st)
	wantStatus(t, admin.do("POST", restoredURL, map[string]any{}), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)

	// The options of `audit restored`, checked as it checks them.
	wantStatus(t, admin.do("POST", restoredURL, map[string]any{"discarded": "banana"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", restoredURL, map[string]any{"discarded": "9007199254740993:none"}), http.StatusUnprocessableEntity, "validation_failed")
	far := time.Now().Add(72 * time.Hour).UnixMicro()
	r := admin.do("POST", restoredURL, map[string]any{"discarded": itoa(far) + ":none"})
	wantStatus(t, r, http.StatusUnprocessableEntity, "validation_failed")
	if !strings.Contains(string(r.body), "ahead of the database's clock") {
		t.Fatalf("the refusal does not say why: %s", r.body)
	}
	wantStatus(t, admin.do("POST", restoredURL, map[string]any{"resumesAfter": 12345}), http.StatusUnprocessableEntity, "validation_failed")
	if st := stateOf(t, admin, stateURL); !st.Restricted {
		t.Fatal("a refused request ended the restricted state")
	}

	// A discarded head a few seconds ahead of the clock, with forwarding off.
	discarded := time.Now().Add(5 * time.Second).UnixMicro()
	var out struct {
		ID                int64 `json:"id"`
		ForwardingStopped bool  `json:"forwardingStopped"`
	}
	admin.expect(http.StatusOK, "POST", restoredURL, map[string]any{"discarded": itoa(discarded) + ":none", "stopForwarding": true}, &out)
	if out.ID <= discarded || !out.ForwardingStopped {
		t.Fatalf("outcome %+v, discarded %d", out, discarded)
	}
	if st := stateOf(t, admin, stateURL); st.Restricted {
		t.Fatalf("still restricted: %+v", st)
	}
	wantStatus(t, admin.do("POST", restoredURL, map[string]any{}), http.StatusConflict, "audit_not_restricted")

	// The log takes records again, the restore is in it, and the chain holds.
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations", map[string]string{"name": "Globex"}, nil)
	var restored struct {
		ID      int64
		Details map[string]any
	}
	if err := conn.QueryRow(context.Background(), `SELECT id, details FROM audit_log WHERE action = 'audit_log.restored'`).Scan(&restored.ID, &restored.Details); err != nil {
		t.Fatal(err)
	}
	if restored.ID != out.ID || restored.Details["detectedBy"] != "operator" || restored.Details["discarded"] == nil || restored.ID <= before {
		t.Fatalf("restore record: %+v", restored)
	}
	var fwd struct {
		Items []struct {
			Enabled bool `json:"enabled"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/syslog-destinations", nil, &fwd)
	for _, d := range fwd.Items {
		if d.Enabled {
			t.Fatal("forwarding is still on")
		}
	}
	var v struct {
		FirstBadID *int64 `json:"firstBadId"`
		Restores   []struct {
			ID int64 `json:"id"`
		} `json:"restores"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/audit/verify", nil, &v)
	if v.FirstBadID != nil || len(v.Restores) != 1 || v.Restores[0].ID != out.ID {
		t.Fatalf("verify: %+v", v)
	}
	var recorded int
	if err := conn.QueryRow(context.Background(), `SELECT count(*) FROM audit_log WHERE action = 'auth.login' AND id > $1`, before).Scan(&recorded); err != nil {
		t.Fatal(err)
	}
	if recorded != 0 {
		t.Fatalf("a sign-in during the restriction was written to the log (%d)", recorded)
	}
}

func itoa(n int64) string { return strconv.FormatInt(n, 10) }

func stateOf(t *testing.T, c *client, path string) (st struct {
	Restricted bool   `json:"restricted"`
	Reason     string `json:"reason"`
}) {
	t.Helper()
	c.expect(http.StatusOK, "GET", path, nil, &st)
	return st
}
