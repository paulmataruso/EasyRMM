//go:build integration

package agentapi_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type relayProbe struct {
	device, session uuid.UUID
	token           string
}

func (p *relayProbe) Agent(w http.ResponseWriter, _ *http.Request, device, session uuid.UUID, token string) error {
	p.device, p.session, p.token = device, session, token
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// The agent's relay stream is a signed request of the host's own device, and the one-time token is read from the header only.
func TestHypervRelayRoute(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	au := audit.New(inst.DB, time.Now)
	svc := agents.New(inst.DB, au, nil, log)
	addrs := []agentapi.Address{{URL: "https://rmm.example.com"}}
	off, err := agentapi.New(svc, nil, addrs, nil, log)
	if err != nil {
		t.Fatal(err)
	}
	offSrv := httptest.NewServer(off.Handler())
	t.Cleanup(offSrv.Close)
	probe := &relayProbe{}
	on, _ := agentapi.New(svc, nil, addrs, nil, log)
	srv := httptest.NewServer(on.WithHypervRelay(probe).Handler())
	t.Cleanup(srv.Close)

	var site uuid.UUID
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Relay') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		return tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site)
	}); err != nil {
		t.Fatal(err)
	}
	tok, err := svc.CreateToken(ctx, access.System("test"), site, agents.TokenInput{Name: "t", ExpiresInDays: 1})
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	resp, err := svc.Enroll(ctx, netip.MustParseAddr("192.0.2.10"), agentproto.EnrollRequest{
		Token: tok.Secret, PublicKey: base64.StdEncoding.EncodeToString(key.Public().(ed25519.PublicKey)),
		Facts: agentproto.Facts{Hostname: "h", Platform: "windows", Arch: "amd64", AgentVersion: "1"},
	})
	if err != nil {
		t.Fatal(err)
	}
	sid := uuid.New()
	path := "/api/agent/v1/hyperv/relay/" + sid.String()
	get := func(base, path string, signed bool, token string) int {
		req, _ := http.NewRequest(http.MethodGet, base+path, nil)
		if signed {
			a, _ := agentproto.Sign(key, resp.DeviceID, http.MethodGet, path, nil, time.Now())
			req.Header.Set("Authorization", a)
		}
		if token != "" {
			req.Header.Set(hvaccess.AgentTokenHeader, token)
		}
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		_ = r.Body.Close()
		return r.StatusCode
	}
	if c := get(offSrv.URL, path, true, "tok"); c == http.StatusNoContent {
		t.Errorf("without the relay: %d", c)
	}
	if c := get(srv.URL, path, false, "tok"); c == http.StatusNoContent {
		t.Error("an unsigned request reached the relay")
	}
	if c := get(srv.URL, path, true, "one-time"); c != http.StatusNoContent || probe.device.String() != resp.DeviceID || probe.session != sid || probe.token != "one-time" {
		t.Errorf("signed: %d %+v", c, probe)
	}
	if c := get(srv.URL, "/api/agent/v1/hyperv/relay/not-an-id", true, "x"); c != http.StatusNotFound {
		t.Errorf("a bad session ID: %d", c)
	}
}
