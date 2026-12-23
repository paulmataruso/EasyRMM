//go:build integration

package reportsapi

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/mailer"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/reports"
	"github.com/paulmataruso/easyrmm/server/internal/reportsched"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type mailbox struct{ got int }

func (m *mailbox) SendNotification(context.Context, []string, mailer.Message) ([]mailer.Outcome, error) {
	m.got++
	return nil, nil
}

type loader map[uuid.UUID]*rbac.Principal

func (l loader) LoadPrincipal(_ context.Context, id uuid.UUID) (*rbac.Principal, error) {
	return l[id], nil
}

// stepUp answers as the session does: nil once stepped up, else the refusal the console reacts to.
type stepUp struct{ ok bool }

func (s *stepUp) StepUp(*http.Request) error {
	if s.ok {
		return nil
	}
	return httpapi.ErrStepUpRequired
}

// A real database, the real services and the real routes, signed in as one user.
type rig struct {
	t      *testing.T
	mux    *http.ServeMux
	step   *stepUp
	mail   *mailbox
	acme   uuid.UUID
	hq     uuid.UUID
	signed bool
	userID uuid.UUID
	p      *rbac.Principal
}

func newRig(t *testing.T) *rig {
	t.Helper()
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	insert := func(sql string, args ...any) (id uuid.UUID) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&id) }); err != nil {
			t.Fatal(err)
		}
		return id
	}
	r := &rig{t: t, step: &stepUp{ok: true}, mail: &mailbox{}, signed: true}
	r.acme = insert(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	r.hq = insert(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, r.acme)
	insert(`INSERT INTO devices (organization_id, site_id, name, hostname, platform) VALUES ($1, $2, 'PC1', 'pc1', 'windows') RETURNING id`, r.acme, r.hq)
	r.userID = insert(`INSERT INTO users (email, display_name) VALUES ('admin@acme.test', 'Admin') RETURNING id`)
	p, err := rbac.NewPrincipal(r.userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: r.acme}})
	if err != nil {
		t.Fatal(err)
	}
	r.p = p
	au := audit.New(db, nil)
	svc := reports.New(db, au)
	sched := reportsched.NewScheduler(db, au, svc, loader{r.userID: p}, auth.DataScope, r.mail, slog.New(slog.NewTextHandler(io.Discard, nil)))
	inner := http.NewServeMux()
	New(svc, sched, r.step).Register(inner)
	// The session middleware's part: put the identity on the request.
	r.mux = http.NewServeMux()
	r.mux.HandleFunc("/", func(w http.ResponseWriter, req *http.Request) {
		if r.signed {
			id := &httpapi.Identity{
				User:      &auth.User{ID: r.userID, Email: "admin@acme.test", Status: "active"},
				Session:   &auth.Session{State: auth.StateActive, ID: uuid.New(), UserID: r.userID},
				Principal: r.p, Scope: auth.DataScope(r.p),
			}
			req = req.WithContext(httpapi.WithTestIdentity(req.Context(), id))
		}
		inner.ServeHTTP(w, req)
	})
	return r
}

func (r *rig) do(method, path string, body any) *httptest.ResponseRecorder {
	r.t.Helper()
	var rd io.Reader
	if body != nil {
		raw, _ := json.Marshal(body)
		rd = bytes.NewReader(raw)
	}
	req := httptest.NewRequest(method, path, rd)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	w := httptest.NewRecorder()
	r.mux.ServeHTTP(w, req)
	return w
}

func code(w *httptest.ResponseRecorder) string {
	var e struct {
		Error struct{ Code string } `json:"error"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &e)
	return e.Error.Code
}

func TestReportRoutes(t *testing.T) {
	r := newRig(t)

	t.Run("a table, and its CSV export", func(t *testing.T) {
		w := r.do("GET", "/api/v1/reports/devices", nil)
		if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "pc1") {
			t.Fatalf("show: %d %s", w.Code, w.Body)
		}
		w = r.do("GET", "/api/v1/reports/devices?format=csv", nil)
		h := w.Header()
		if w.Code != http.StatusOK || !strings.HasPrefix(h.Get("Content-Type"), "text/csv") ||
			!strings.HasPrefix(h.Get("Content-Disposition"), "attachment; filename=") || h.Get("X-Report-Rows") != "1" ||
			h.Get("Cache-Control") != "no-store" || h.Get("Content-Length") == "" || !strings.Contains(w.Body.String(), "pc1") {
			t.Fatalf("csv: %d %v %s", w.Code, h, w.Body)
		}
		if h.Get("X-Report-Truncated") != "" {
			t.Errorf("a one-row report is not truncated")
		}
	})

	for _, tc := range []struct {
		name, method, path string
		want               int
	}{
		{"an unknown report", "GET", "/api/v1/reports/nope", http.StatusNotFound},
		{"an unknown report's export", "GET", "/api/v1/reports/nope?format=csv", http.StatusNotFound},
		{"a bad filter", "GET", "/api/v1/reports/devices?days=0", http.StatusUnprocessableEntity},
		{"a bad filter on export", "GET", "/api/v1/reports/devices?format=csv&organizationId=x", http.StatusUnprocessableEntity},
		{"a bad site filter listing schedules", "GET", "/api/v1/reports/schedules?siteId=x", http.StatusUnprocessableEntity},
		{"a bad organization listing schedules", "GET", "/api/v1/reports/schedules?organizationId=x", http.StatusUnprocessableEntity},
		{"a bad schedule id", "GET", "/api/v1/reports/schedules/x", http.StatusNotFound},
		{"a schedule that is not there", "GET", "/api/v1/reports/schedules/" + uuid.NewString(), http.StatusNotFound},
		{"deleting one that is not there", "DELETE", "/api/v1/reports/schedules/" + uuid.NewString(), http.StatusNotFound},
		{"running one that is not there", "POST", "/api/v1/reports/schedules/" + uuid.NewString() + "/run", http.StatusNotFound},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if w := r.do(tc.method, tc.path, nil); w.Code != tc.want {
				t.Errorf("%s %s: %d %s, want %d", tc.method, tc.path, w.Code, w.Body, tc.want)
			}
		})
	}

	t.Run("signed out", func(t *testing.T) {
		r.signed = false
		defer func() { r.signed = true }()
		for _, path := range []string{"/api/v1/reports/devices", "/api/v1/reports/schedules"} {
			if w := r.do("GET", path, nil); w.Code != http.StatusUnauthorized {
				t.Errorf("%s: %d", path, w.Code)
			}
		}
	})
}

func TestScheduledReportRoutes(t *testing.T) {
	r := newRig(t)
	in := map[string]any{
		"organizationId": r.acme, "name": "Weekly devices", "reportName": "devices", "recipients": []string{"boss@example.com"},
		"schedule": map[string]any{"kind": "daily", "at": "06:00"},
	}

	// Saving needs the step-up; reading does not.
	r.step.ok = false
	for _, tc := range []struct{ method, path string }{
		{"POST", "/api/v1/reports/schedules"},
		{"PUT", "/api/v1/reports/schedules/" + uuid.NewString()},
		{"POST", "/api/v1/reports/schedules/" + uuid.NewString() + "/run"},
	} {
		if w := r.do(tc.method, tc.path, in); w.Code != http.StatusUnauthorized || code(w) != "step_up_required" {
			t.Errorf("%s %s without a step-up: %d %s", tc.method, tc.path, w.Code, w.Body)
		}
	}
	if w := r.do("GET", "/api/v1/reports/schedules", nil); w.Code != http.StatusOK {
		t.Errorf("listing needs no step-up: %d", w.Code)
	}
	r.step.ok = true

	// A body that is not a schedule, and one the service refuses.
	if w := r.do("POST", "/api/v1/reports/schedules", map[string]any{"bogus": 1}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("unknown field: %d %s", w.Code, w.Body)
	}
	bad := map[string]any{}
	for k, v := range in {
		bad[k] = v
	}
	bad["reportName"] = "nope"
	if w := r.do("POST", "/api/v1/reports/schedules", bad); w.Code < 400 || w.Code >= 500 {
		t.Errorf("an unknown report: %d %s", w.Code, w.Body)
	}

	w := r.do("POST", "/api/v1/reports/schedules", in)
	if w.Code != http.StatusCreated {
		t.Fatalf("create: %d %s", w.Code, w.Body)
	}
	var made reportsched.ScheduledReport
	if err := json.Unmarshal(w.Body.Bytes(), &made); err != nil || made.ID == uuid.Nil || !made.Enabled || made.NextRunAt == nil {
		t.Fatalf("created: %v %+v", err, made)
	}
	path := "/api/v1/reports/schedules/" + made.ID.String()

	if w := r.do("GET", path, nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "Weekly devices") {
		t.Errorf("get: %d %s", w.Code, w.Body)
	}
	for _, q := range []string{"", "?organizationId=" + r.acme.String(), "?siteId=" + r.hq.String()} {
		w := r.do("GET", "/api/v1/reports/schedules"+q, nil)
		var list struct{ Items []reportsched.ScheduledReport }
		if err := json.Unmarshal(w.Body.Bytes(), &list); err != nil || w.Code != http.StatusOK || len(list.Items) != 1 && q != "?siteId="+r.hq.String() {
			t.Errorf("list %q: %d %v %s", q, w.Code, err, w.Body)
		}
	}

	if w := r.do("PUT", path, map[string]any{"bogus": 1}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("update with an unknown field: %d", w.Code)
	}
	in["name"], in["enabled"] = "Renamed", false
	w = r.do("PUT", path, in)
	var upd reportsched.ScheduledReport
	if err := json.Unmarshal(w.Body.Bytes(), &upd); err != nil || w.Code != http.StatusOK || upd.Name != "Renamed" || upd.Enabled {
		t.Fatalf("update: %d %v %s", w.Code, err, w.Body)
	}

	if w := r.do("POST", path+"/run", nil); w.Code != http.StatusOK || r.mail.got != 1 {
		t.Fatalf("run: %d %s, %d mails", w.Code, w.Body, r.mail.got)
	}

	if w := r.do("DELETE", path, nil); w.Code != http.StatusNoContent {
		t.Fatalf("delete: %d %s", w.Code, w.Body)
	}
	if w := r.do("GET", path, nil); w.Code != http.StatusNotFound {
		t.Errorf("after delete: %d", w.Code)
	}
}

// TestDeviceCountRoutes: the month and the breakdown reach the report, and a
// schedule keeps the breakdown and no month (ADR-0122).
func TestDeviceCountRoutes(t *testing.T) {
	r := newRig(t)
	month := time.Now().UTC().Format("2006-01")

	w := r.do("GET", "/api/v1/reports/device-counts?breakdown=site&month="+month, nil)
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "Not recorded") || !strings.Contains(w.Body.String(), month) {
		t.Fatalf("show: %d %s", w.Code, w.Body)
	}
	w = r.do("GET", "/api/v1/reports/device-counts?format=csv&month="+month, nil)
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), month+",Acme,All sites,,") {
		t.Fatalf("csv: %d %s", w.Code, w.Body)
	}
	for _, q := range []string{"month=November", "month=2999-01", "breakdown=group"} {
		if w := r.do("GET", "/api/v1/reports/device-counts?"+q, nil); w.Code != http.StatusUnprocessableEntity {
			t.Errorf("%s: %d %s", q, w.Code, w.Body)
		}
	}

	w = r.do("POST", "/api/v1/reports/schedules", map[string]any{
		"organizationId": r.acme, "name": "Billing", "reportName": "device-counts", "recipients": []string{"billing@example.com"},
		"params": map[string]any{"breakdown": "site"}, "schedule": map[string]any{"kind": "monthly", "dayOfMonth": 2, "at": "06:00"},
	})
	var made reportsched.ScheduledReport
	if err := json.Unmarshal(w.Body.Bytes(), &made); err != nil || w.Code != http.StatusCreated || made.Params.Breakdown != "site" {
		t.Fatalf("schedule: %d %s", w.Code, w.Body)
	}
	if w := r.do("POST", "/api/v1/reports/schedules/"+made.ID.String()+"/run", nil); w.Code != http.StatusOK || r.mail.got != 1 {
		t.Fatalf("run: %d %s (%d mails)", w.Code, w.Body, r.mail.got)
	}
}
