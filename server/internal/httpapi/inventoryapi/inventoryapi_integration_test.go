//go:build integration

package inventoryapi

import (
	"context"
	"crypto/rand"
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

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/inventory"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The real inventory service on a real database behind the real routes.
type rig struct {
	t        *testing.T
	db       *database.DB
	svc      *inventory.Service
	mux      *http.ServeMux
	identity *httpapi.Identity
	acme     uuid.UUID
	hq       uuid.UUID
	globex   uuid.UUID
	pc       uuid.UUID
	other    uuid.UUID
}

func (r *rig) id(sql string, args ...any) (id uuid.UUID) {
	r.t.Helper()
	if err := r.db.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), sql, args...).Scan(&id)
	}); err != nil {
		r.t.Fatal(err)
	}
	return id
}

func (r *rig) device(org, site uuid.UUID, name string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return r.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, 'linux', $4, now(), now()) RETURNING id`, org, site, name, key)
}

func newRig(t *testing.T) *rig {
	t.Helper()
	inst := testdb.New(t)
	r := &rig{t: t, db: inst.DB}
	r.svc = inventory.New(inst.DB, time.Hour, slog.New(slog.NewTextHandler(io.Discard, nil)))
	r.acme = r.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	r.hq = r.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, r.acme)
	r.globex = r.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	plant := r.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, r.globex)
	r.pc = r.device(r.acme, r.hq, "hq-pc")
	r.other = r.device(r.globex, plant, "plant-pc")
	for _, d := range []uuid.UUID{r.pc, r.other} {
		body, _ := json.Marshal(agentproto.Inventory{PackageManager: "dpkg", Packages: []agentproto.Package{{Name: "openssl", Version: "3.0.13", Arch: "amd64"}, {Name: "curl", Version: "8.5", Arch: "amd64"}}})
		if _, err := r.svc.Record(context.Background(), d, body); err != nil {
			t.Fatal(err)
		}
		if err := r.svc.RecordMetrics(context.Background(), d, agentproto.Metrics{CPUPercent: 12, MemoryTotal: 1000, MemoryUsed: 400, UptimeSeconds: 60}); err != nil {
			t.Fatal(err)
		}
	}
	inner := http.NewServeMux()
	New(r.svc).Register(inner)
	r.mux = http.NewServeMux()
	r.mux.HandleFunc("/", func(w http.ResponseWriter, req *http.Request) {
		if r.identity != nil {
			req = req.WithContext(httpapi.WithTestIdentity(req.Context(), r.identity))
		}
		inner.ServeHTTP(w, req)
	})
	return r
}

// as signs in a user who holds the assignment.
func (r *rig) as(a rbac.Assignment) {
	r.t.Helper()
	uid := uuid.New()
	p, err := rbac.NewPrincipal(uid, []rbac.Assignment{a})
	if err != nil {
		r.t.Fatal(err)
	}
	r.identity = &httpapi.Identity{User: &auth.User{ID: uid, Email: "who@example.com", Status: "active"},
		Session: &auth.Session{State: auth.StateActive, ID: uuid.New(), UserID: uid}, Principal: p, Scope: auth.DataScope(p)}
}

func (r *rig) get(path string) *httptest.ResponseRecorder {
	r.t.Helper()
	w := httptest.NewRecorder()
	r.mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, path, nil))
	return w
}

func TestInventoryRoutes(t *testing.T) {
	r := newRig(t)
	r.as(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	pc := "/api/v1/devices/" + r.pc.String()

	for _, tc := range []struct {
		name, path string
		want       int
		holds      string
	}{
		{"a device's inventory", pc + "/inventory", http.StatusOK, `"packageCount":2`},
		{"its software", pc + "/software", http.StatusOK, `openssl`},
		{"its metrics, by default over a day", pc + "/metrics", http.StatusOK, `"range":"24h"`},
		{"its metrics over a week", pc + "/metrics?range=7d", http.StatusOK, `"range":"7d"`},
		{"metrics over a range that is not one", pc + "/metrics?range=1y", http.StatusUnprocessableEntity, "range"},
		{"its inventory history", pc + "/inventory/history", http.StatusOK, `"items"`},
		{"its history since a time", pc + "/inventory/history?since=2020-01-01T00:00:00Z&limit=5", http.StatusOK, `"items"`},
		{"its history since a time that is not one", pc + "/inventory/history?since=yesterday", http.StatusUnprocessableEntity, "since"},
		{"its history with a limit that is too big", pc + "/inventory/history?limit=1000000", http.StatusUnprocessableEntity, "limit"},
		{"a device that is not there", "/api/v1/devices/" + uuid.NewString() + "/inventory", http.StatusNotFound, ""},
		{"its software", "/api/v1/devices/" + uuid.NewString() + "/software", http.StatusNotFound, ""},
		{"its metrics", "/api/v1/devices/" + uuid.NewString() + "/metrics", http.StatusNotFound, ""},
		{"its history", "/api/v1/devices/" + uuid.NewString() + "/inventory/history", http.StatusNotFound, ""},
		{"a device id that is not one", "/api/v1/devices/nope/inventory", http.StatusNotFound, ""},
		{"software of the whole fleet", "/api/v1/software", http.StatusOK, `openssl`},
		{"software matching a search", "/api/v1/software?q=curl", http.StatusOK, `curl`},
		{"software of one organization", "/api/v1/software?organizationId=" + r.acme.String(), http.StatusOK, `openssl`},
		{"software of one site", "/api/v1/software?siteId=" + r.hq.String(), http.StatusOK, `openssl`},
		{"software of an organization that is not one", "/api/v1/software?organizationId=x", http.StatusUnprocessableEntity, "organizationId"},
		{"software of a site that is not one", "/api/v1/software?siteId=x", http.StatusUnprocessableEntity, "siteId"},
		{"software of a group that is not one", "/api/v1/software?groupId=x", http.StatusUnprocessableEntity, "groupId"},
		{"the devices that have a package", "/api/v1/software/devices?name=openssl", http.StatusOK, `hq-pc`},
		{"the devices that have a version", "/api/v1/software/devices?name=openssl&version=3.0.13", http.StatusOK, `plant-pc`},
		{"the devices that have a version nobody has", "/api/v1/software/devices?name=openssl&version=9", http.StatusOK, `"items":[]`},
		{"the devices of one organization", "/api/v1/software/devices?name=openssl&organizationId=" + r.globex.String(), http.StatusOK, `plant-pc`},
		{"the devices of one site", "/api/v1/software/devices?name=openssl&siteId=" + r.hq.String(), http.StatusOK, `hq-pc`},
		{"the devices of an organization that is not one", "/api/v1/software/devices?organizationId=x", http.StatusUnprocessableEntity, "organizationId"},
		{"the devices of a site that is not one", "/api/v1/software/devices?siteId=x", http.StatusUnprocessableEntity, "siteId"},
		{"the devices of a group that is not one", "/api/v1/software/devices?groupId=x", http.StatusUnprocessableEntity, "groupId"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := r.get(tc.path)
			if w.Code != tc.want || !strings.Contains(w.Body.String(), tc.holds) {
				t.Errorf("GET %s: %d %s, want %d holding %q", tc.path, w.Code, w.Body, tc.want, tc.holds)
			}
		})
	}

	// What a person may see follows their assignment: another organization's device does not exist for them.
	r.as(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: r.acme})
	for _, path := range []string{"/api/v1/devices/" + r.other.String() + "/inventory", "/api/v1/devices/" + r.other.String() + "/software",
		"/api/v1/devices/" + r.other.String() + "/metrics", "/api/v1/devices/" + r.other.String() + "/inventory/history"} {
		if w := r.get(path); w.Code != http.StatusNotFound {
			t.Errorf("GET %s as another organization's technician: %d", path, w.Code)
		}
	}
	if w := r.get("/api/v1/software/devices?name=openssl"); strings.Contains(w.Body.String(), "plant-pc") || !strings.Contains(w.Body.String(), "hq-pc") {
		t.Errorf("the fleet search leaks another organization: %s", w.Body)
	}

	r.identity = nil
	if w := r.get("/api/v1/software"); w.Code != http.StatusUnauthorized {
		t.Errorf("signed out: %d", w.Code)
	}
}
