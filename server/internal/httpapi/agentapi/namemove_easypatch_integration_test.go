//go:build integration

package agentapi_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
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
	"github.com/paulmataruso/easyrmm/server/internal/inventory"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The EasyPatch agent on a device is told to move on its own (ADR-0061, slice
// 2): only to an EasyRMM agent that announced move.easypatch, only for an
// EasyPatch agent that is enrolled, lists set-server and is on an old address,
// and whatever address EasyRMM's own agent uses.
func TestHeartbeatCarriesTheEasyPatchMove(t *testing.T) {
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
	oldName, _ := agentproto.MoveTarget(srv.URL)
	moves := namemoves.New(namemoves.Deps{DB: inst.DB, Served: func(o string) bool { return o == newName }})
	inv := inventory.New(inst.DB, 24*time.Hour, log)
	api, err := agentapi.New(svc, nil, []agentapi.Address{{URL: newName}, {URL: srv.URL}}, nil, log)
	if err != nil {
		t.Fatal(err)
	}
	handler = api.WithMoves(moves).WithInventory(inv).Handler()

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
		Facts: agentproto.Facts{Hostname: "ep-1", Platform: "linux", Arch: "amd64", AgentVersion: "1"},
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
			Facts: agentproto.Facts{Hostname: "ep-1", Platform: "linux", Arch: "amd64", AgentVersion: "1"}, Caps: caps,
		})
		if err != nil {
			t.Fatal(err)
		}
		return r
	}
	report := func(ep *agentproto.EasyPatchAgent) {
		t.Helper()
		body, _ := json.Marshal(agentproto.Inventory{EasyPatch: ep})
		if _, err := inv.Record(ctx, uuid.MustParse(enrolled.DeviceID), body); err != nil {
			t.Fatal(err)
		}
	}
	trusted := agentproto.Keys{ring.Newest().Public}
	epAt := func(addr string, caps ...string) *agentproto.EasyPatchAgent {
		return &agentproto.EasyPatchAgent{Version: "1.0", Status: "Active", ServerURL: addr + "/", Capabilities: caps}
	}

	if _, err := moves.Start(ctx, audit.Actor{Type: audit.ActorSystem}, namemoves.Pair{Console: oldName}, namemoves.Pair{Console: newName}, "host"); err != nil {
		t.Fatal(err)
	}

	// An EasyPatch agent that cannot move yet, or one that is not enrolled, is
	// sent nothing, and neither is an EasyRMM agent that did not announce it.
	report(epAt(oldName))
	if r := beat(agentproto.CapMoveEasyPatch); r.Move != nil {
		t.Error("an instruction for an EasyPatch agent with no set-server")
	}
	report(&agentproto.EasyPatchAgent{Status: "NotEnrolled", ServerURL: oldName, Capabilities: []string{agentproto.EasyPatchCapSetServer}})
	if r := beat(agentproto.CapMoveEasyPatch); r.Move != nil {
		t.Error("an instruction for an EasyPatch agent that is not enrolled")
	}
	report(epAt(oldName, agentproto.EasyPatchCapSetServer))
	if r := beat(); r.Move != nil {
		t.Error("an instruction to an agent that did not announce move.easypatch")
	}

	// EasyRMM's agent is on the old address too: it is moved first.
	r := beat(agentproto.CapMoveEasyRMM, agentproto.CapMoveEasyPatch)
	if r.Move == nil {
		t.Fatal("no instruction")
	}
	if p, err := agentproto.VerifyMove(trusted, *r.Move, enrolled.DeviceID, r.Nonce, oldName, time.Time{}); err != nil || p.Agent != agentproto.MoveAgentEasyRMM {
		t.Fatalf("EasyRMM's agent first: %+v %v", p, err)
	}

	// An agent that does not announce move.easyrmm gets the EasyPatch agent's.
	r = beat(agentproto.CapMoveEasyPatch)
	if r.Move == nil {
		t.Fatal("no instruction for the EasyPatch agent")
	}
	p, err := agentproto.VerifyMoveFor(agentproto.MoveAgentEasyPatch, trusted, *r.Move, enrolled.DeviceID, r.Nonce, oldName, time.Time{})
	if err != nil {
		t.Fatalf("the instruction does not verify: %v", err)
	}
	if p.From != oldName || p.To != newName {
		t.Errorf("payload %+v", p)
	}
	if _, err := agentproto.VerifyMove(trusted, *r.Move, enrolled.DeviceID, r.Nonce, oldName, time.Time{}); err == nil {
		t.Error("EasyRMM's agent would take the EasyPatch agent's instruction")
	}

	// An EasyPatch agent on an address of its own (an imported EasyPatch's), or
	// already on the new name, is left alone.
	report(epAt("https://patch.example.org", agentproto.EasyPatchCapSetServer))
	if r := beat(agentproto.CapMoveEasyPatch); r.Move != nil {
		t.Error("an instruction for an EasyPatch agent on an address that was never part of the move")
	}
	report(epAt(newName, agentproto.EasyPatchCapSetServer))
	if r := beat(agentproto.CapMoveEasyPatch); r.Move != nil {
		t.Error("an instruction for an EasyPatch agent already on the new name")
	}
}
