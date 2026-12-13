//go:build integration

package agentapi_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// A request refused for its clock is answered clock_skew as ever, and the server counts it for the device when, and
// only when, its signature is the device's own.
func TestClockSkewRefusalIsRecorded(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	svc := agents.New(inst.DB, audit.New(inst.DB, time.Now), nil, log)
	api, err := agentapi.New(svc, nil, []agentapi.Address{{URL: "https://rmm.example.com"}}, nil, log)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(api.Handler())
	t.Cleanup(srv.Close)

	var site uuid.UUID
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Skew') RETURNING id`).Scan(&org); err != nil {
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
		Facts: agentproto.Facts{Hostname: "h", Platform: "linux", Arch: "amd64", AgentVersion: "1"},
	})
	if err != nil {
		t.Fatal(err)
	}
	dev := resp.DeviceID
	device := uuid.MustParse(dev)

	send := func(signKey ed25519.PrivateKey, at time.Time, body []byte, signed []byte) (int, string) {
		t.Helper()
		path := agentproto.PathHeartbeat
		req, _ := http.NewRequest(http.MethodPost, srv.URL+path, bytes.NewReader(body))
		auth, _ := agentproto.Sign(signKey, dev, http.MethodPost, path, signed, at)
		req.Header.Set("Authorization", auth)
		req.Header.Set("Content-Type", "application/json")
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = r.Body.Close() }()
		b, _ := io.ReadAll(r.Body)
		return r.StatusCode, string(b)
	}
	skew := func() (n int64, seconds int32, ok bool) {
		t.Helper()
		err := inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT refusals, last_skew_seconds FROM device_clock_skew WHERE device_id = $1`, device).Scan(&n, &seconds)
		})
		return n, seconds, err == nil
	}
	body := []byte(`{}`)

	code, text := send(key, time.Now().Add(-3*time.Hour), body, body)
	if code != http.StatusUnauthorized || !strings.Contains(text, `"clock_skew"`) {
		t.Fatalf("answer: %d %s", code, text)
	}
	if n, secs, ok := skew(); !ok || n != 1 || secs > -10799 || secs < -10801 {
		t.Fatalf("recorded: %d %d %v", n, secs, ok)
	}
	// A device ahead of the server.
	if code, _ := send(key, time.Now().Add(20*time.Minute), body, body); code != http.StatusUnauthorized {
		t.Fatalf("ahead: %d", code)
	}
	if n, secs, _ := skew(); n != 2 || secs < 1199 || secs > 1201 {
		t.Fatalf("recorded ahead: %d %d", n, secs)
	}
	// Someone else's signature, or a body that is not the signed one: the same answer, nothing counted.
	_, other, _ := ed25519.GenerateKey(rand.Reader)
	if code, _ := send(other, time.Now().Add(-3*time.Hour), body, body); code != http.StatusUnauthorized {
		t.Fatalf("other key: %d", code)
	}
	if code, _ := send(key, time.Now().Add(-3*time.Hour), []byte(`{"x":1}`), body); code != http.StatusUnauthorized {
		t.Fatalf("other body: %d", code)
	}
	// A body past the limit is never read to its end: the refusal stands, nothing is counted.
	big := bytes.Repeat([]byte("x"), 100<<10)
	if code, text := send(key, time.Now().Add(-3*time.Hour), big, big); code != http.StatusUnauthorized || !strings.Contains(text, "clock_skew") {
		t.Fatalf("big: %d %s", code, text)
	}
	if n, _, _ := skew(); n != 2 {
		t.Fatalf("counted %d, want 2", n)
	}
	// A request with a good clock is not counted and is let in.
	if code, _ := send(key, time.Now(), body, body); code == http.StatusUnauthorized {
		t.Fatalf("a good clock was refused: %d", code)
	}
	if n, _, _ := skew(); n != 2 {
		t.Fatalf("counted %d after a good request", n)
	}
}
