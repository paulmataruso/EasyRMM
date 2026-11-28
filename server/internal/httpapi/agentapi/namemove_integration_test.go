//go:build integration

package agentapi_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The server tells an agent on an old address, in the heartbeat answer, to
// move to the primary name (ADR-0061, slice 4): only an agent that announced
// the capability, only on an old address, bound to its request's nonce and
// signed with a key it trusts.
func TestHeartbeatCarriesTheSignedMove(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	au := audit.New(inst.DB, time.Now)
	svc := agents.New(inst.DB, au, nil, log)
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	ring, err := jobkeys.Open(ctx, inst.DB, sealer, log, jobkeys.Options{Version: "test", Audit: au})
	if err != nil {
		t.Fatal(err)
	}
	svc.SetKeys(ring)

	var handler http.Handler
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { handler.ServeHTTP(w, r) }))
	t.Cleanup(srv.Close)
	const newName = "https://rmm.example.com"
	moves := namemoves.New(namemoves.Deps{DB: inst.DB, Served: func(o string) bool { return o == newName }})
	api, err := agentapi.New(svc, nil, []agentapi.Address{{URL: newName}, {URL: srv.URL}}, nil, log)
	if err != nil {
		t.Fatal(err)
	}
	handler = api.WithMoves(moves).Handler()

	var site uuid.UUID
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Move') RETURNING id`).Scan(&org); err != nil {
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
	enrolled, err := svc.Enroll(ctx, netip.MustParseAddr("192.0.2.10"), agentproto.EnrollRequest{
		Token: tok.Secret, PublicKey: base64.StdEncoding.EncodeToString(key.Public().(ed25519.PublicKey)),
		Facts: agentproto.Facts{Hostname: "move-1", Platform: "linux", Arch: "amd64", AgentVersion: "1"},
	})
	if err != nil {
		t.Fatal(err)
	}
	c, err := client.New(client.Options{Server: srv.URL, Transport: srv.Client().Transport, NoRedirect: true})
	if err != nil {
		t.Fatal(err)
	}
	c.SetIdentity(enrolled.DeviceID, key)
	beat := func(caps ...string) *agentproto.HeartbeatResponse {
		t.Helper()
		r, err := c.Heartbeat(ctx, agentproto.HeartbeatRequest{
			Facts: agentproto.Facts{Hostname: "move-1", Platform: "linux", Arch: "amd64", AgentVersion: "1"}, Caps: caps,
		})
		if err != nil {
			t.Fatal(err)
		}
		return r
	}
	trusted := agentproto.Keys{ring.Newest().Public}
	from, _ := agentproto.MoveTarget(srv.URL)

	// No move yet: nothing is sent.
	if r := beat(agentproto.CapMoveEasyRMM); r.Move != nil {
		t.Fatal("an instruction with no move")
	}

	// The deployment's primary is the old address, as .env names it; the move
	// is to the new name.
	m, err := moves.Start(ctx, audit.Actor{Type: audit.ActorSystem}, namemoves.Pair{Console: from}, namemoves.Pair{Console: newName}, "host")
	if err != nil {
		t.Fatal(err)
	}
	// An agent that did not announce the capability is sent nothing.
	if r := beat(); r.Move != nil {
		t.Error("an instruction to an agent that did not announce the capability")
	}
	r := beat(agentproto.CapMoveEasyRMM)
	if r.Move == nil {
		t.Fatal("no instruction to an agent on the old address")
	}
	p, err := agentproto.VerifyMove(trusted, *r.Move, enrolled.DeviceID, r.Nonce, srv.URL, time.Time{})
	if err != nil {
		t.Fatalf("the instruction does not verify: %v", err)
	}
	if p.From != from || p.To != newName || !p.IssuedAt.Equal(m.StartedAt.Truncate(time.Microsecond)) {
		t.Errorf("payload %+v, move %+v", p, m)
	}
	// Another request's nonce, or an agent that is not at From, refuses it.
	if _, err := agentproto.VerifyMove(trusted, *r.Move, enrolled.DeviceID, "another", srv.URL, time.Time{}); !errors.Is(err, agentproto.ErrMoveNonce) {
		t.Errorf("replayed in another exchange: %v", err)
	}
	// The same ID for the same move, so a failed agent waits before retrying.
	if r2 := beat(agentproto.CapMoveEasyRMM); r2.Move == nil {
		t.Error("not offered again")
	} else if p2, _ := agentproto.VerifyMove(trusted, *r2.Move, enrolled.DeviceID, r2.Nonce, srv.URL, time.Time{}); p2.ID != p.ID {
		t.Errorf("ids %q and %q", p.ID, p2.ID)
	}

	// The instruction is recorded as issued for the device.
	var n int
	if err := inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM issued_instructions WHERE kind = 'move' AND device_id = $1`, enrolled.DeviceID).Scan(&n)
	}); err != nil || n != 1 {
		t.Errorf("recorded %d times (%v)", n, err)
	}

	// Moved back: the agent is on the primary again and is sent nothing.
	if _, err := moves.Back(ctx, audit.Actor{Type: audit.ActorSystem}); err != nil {
		t.Fatal(err)
	}
	time.Sleep(namemovesCache)
	if r := beat(agentproto.CapMoveEasyRMM); r.Move != nil {
		t.Error("an instruction after the move was moved back, to an agent on the primary")
	}
}

// namemovesCache outlasts the moves' cache (five seconds).
const namemovesCache = 5200 * time.Millisecond
