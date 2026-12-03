//go:build integration

package tlsapi

import (
	"context"
	"crypto/rand"
	"io"
	"log/slog"
	"net/http"
	"net/netip"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/tlscert"
)

// TestRoutesOfAServerThatObtainsItsCertificates: the page reads each name's state, the actions answer for a name
// that is not the server's with "not found", and a certificate authority that cannot be reached is said so, with
// nothing secret in any answer.
func TestRoutesOfAServerThatObtainsItsCertificates(t *testing.T) {
	inst := testdb.New(t)
	key := make([]byte, secrets.KeySize)
	_, _ = rand.Read(key)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: key})
	if err != nil {
		t.Fatal(err)
	}
	svc := tlscert.New(tlscert.Deps{DB: inst.DB, Sealer: sealer, Audit: audit.New(inst.DB, nil), Log: slog.New(slog.NewTextHandler(io.Discard, nil))},
		tlscert.Settings{
			Names: []string{"rmm.test"}, Directory: "https://127.0.0.1:1/directory", // never reached: the account cannot be made
			TLSPort: "8443", HTTPPort: "8080", Warnings: []string{"EASYRMM_MESH_CERT_URL is ignored unless EASYRMM_TLS_MODE=offload"},
			Lookup: func(context.Context, string) ([]netip.Addr, error) {
				return []netip.Addr{netip.MustParseAddr("192.0.2.1")}, nil
			},
		})
	if err := svc.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)
	a := New(svc, "acme").WithNames([]string{"rmm.test"})
	super, tech := rbac.RoleSuperAdmin, rbac.RoleTechnician
	const base = "/api/v1/settings/certificates"

	w := serve(t, a, &super, "GET", base)
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"mode":"acme"`) || !strings.Contains(w.Body.String(), `"managed":true`) ||
		!strings.Contains(w.Body.String(), `"canAcme":true`) || !strings.Contains(w.Body.String(), "rmm.test") || !strings.Contains(w.Body.String(), "EASYRMM_MESH_CERT_URL") {
		t.Fatalf("page: %d %s", w.Code, w.Body)
	}
	for _, secret := range []string{"PRIVATE KEY", "privateKey", "accountKey"} {
		if strings.Contains(w.Body.String(), secret) {
			t.Errorf("the page mentions %s", secret)
		}
	}

	for _, tc := range []struct {
		name, path string
		role       *rbac.Role
		want       int
		code       string
	}{
		{"retry of a name that is not the server's", base + "/other.test/retry", &super, http.StatusNotFound, "not_found"},
		{"order anyway of a name that is not the server's", base + "/other.test/order-anyway", &super, http.StatusNotFound, "not_found"},
		{"the checks of a name that is not the server's", base + "/other.test/check", &super, http.StatusNotFound, "not_found"},
		{"retry before the authority can be reached", base + "/rmm.test/retry", &super, http.StatusConflict, "no_account"},
		{"order anyway before the authority can be reached", base + "/rmm.test/order-anyway", &super, http.StatusConflict, ""},
		{"the checks of the server's name", base + "/rmm.test/check", &super, http.StatusOK, ""},
		{"retry as a technician", base + "/rmm.test/retry", &tech, http.StatusForbidden, ""},
		{"the checks as a technician", base + "/rmm.test/check", &tech, http.StatusForbidden, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := serve(t, a, tc.role, "POST", tc.path)
			if w.Code != tc.want || (tc.code != "" && !strings.Contains(w.Body.String(), tc.code)) {
				t.Errorf("%d %s", w.Code, w.Body)
			}
		})
	}
	// The checks name each thing looked at, and do not run again within a few seconds.
	w = serve(t, a, &super, "POST", base+"/rmm.test/check")
	if w.Code != http.StatusTooManyRequests || w.Header().Get("Retry-After") == "" {
		t.Errorf("checks again at once: %d %v %s", w.Code, w.Header(), w.Body)
	}
}
