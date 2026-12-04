//go:build integration

package app

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"io"
	"log/slog"
	"net/url"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/easypatch/eptest"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/tlsmove"
)

// The small adapters that join one service to another (ADR-0060, ADR-0061,
// ADR-0080, ADR-0093) are built once, when the server starts, and used when
// something happens: a log limit passed, a Quick Assist link flooded, a
// move's step four asked what it waits for. They are exercised here on a
// real database with the services Build makes.
func TestAdaptersJoinTheServices(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	pub, _ := url.Parse("https://rmm.test")
	cfg := &config.Config{
		PublicURL: pub, TLSMode: config.TLSOffload,
		SecretKeys: []secrets.Key{{ID: "k1", Raw: raw}}, DataDir: t.TempDir(),
		RequireMFA: true, SessionIdle: 2 * time.Hour, SessionMaxAge: 12 * time.Hour,
		PasswordResetTTL: 30 * time.Minute, ArgonMaxParallel: 2, AuditRetention: 365 * 24 * time.Hour,
	}
	cfg.DatabaseMigrationURL = inst.SuperDSN
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	cfg.Patching = config.Patching{URL: eptest.NewEngine(t, key).URL(), Key: key}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	d, err := Build(ctx, cfg, inst.DB, log)
	if err != nil {
		t.Fatal(err)
	}
	var org uuid.UUID
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`).Scan(&org)
	}); err != nil {
		t.Fatal(err)
	}
	notices := func(kind string) (open int) {
		t.Helper()
		_ = inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT count(*) FROM notices WHERE kind = $1 AND resolved_at IS NULL`, kind).Scan(&open)
		})
		return open
	}

	// A destination that stops receiving raises a notice, once resolved it ends.
	dn := destinationNotices{n: d.Notify}
	if err := dn.Raise(ctx, nil, "syslog_failing", "dest-1", "A destination is not receiving", "refused"); err != nil {
		t.Fatal(err)
	}
	if notices("syslog_failing") != 1 {
		t.Fatal("the platform notice was not raised")
	}
	if err := dn.Resolve(ctx, nil, "syslog_failing", "dest-1"); err != nil {
		t.Fatal(err)
	}
	if notices("syslog_failing") != 0 {
		t.Fatal("the platform notice stayed open")
	}

	// A log limit passed is recorded and noticed once a day for the organization,
	// whichever limit it was.
	q := quotaReports{db: inst.DB, audit: d.Audit, n: d.Notify, log: log}
	q.QuotaReached(ctx, org, "device")
	q.QuotaReached(ctx, org, "organization")
	if got := notices("logs_quota_reached"); got != 1 {
		t.Fatalf("%d notices of a limit passed, want 1", got)
	}
	var rows int
	_ = inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE action = 'logs.quota_reached' AND organization_id = $1`, org).Scan(&rows)
	})
	if rows != 1 {
		t.Fatalf("%d audit records of a limit passed, want 1", rows)
	}
	// The organization is gone: nothing can be recorded, and the adapter says so in the log, not by failing.
	q.QuotaReached(ctx, uuid.New(), "device")

	// A flooded Quick Assist link mails nobody when the organization has no administrator and no mail server.
	quickAssistFlood(inst.DB, d.Mail, log)(ctx, org, "Front desk")

	// Automations: a script that does not exist, an alert that does not exist and mail with no mail server are refused, not lost.
	if _, err := (jobScripts{jobs: d.Jobs}).RunScript(ctx, org, uuid.New(), uuid.New(), nil); err == nil {
		t.Error("a script that does not exist ran")
	}
	if err := (alertQuieter{mon: d.Monitoring}).Suppress(ctx, uuid.New()); err == nil {
		t.Error("an alert that does not exist was acknowledged")
	}
	_ = (automationMailer{mail: d.Mail}).SendNotification(ctx, org, []string{"a@b.example"}, "s", "b")

	// What a move's step four waits for: nobody is left behind and no provider waits at a name nobody used.
	blockers, err := stepFourBlockers(d)(ctx, namemoves.Pair{Console: "https://new.example.com"})
	if err != nil || len(blockers) != 0 {
		t.Fatalf("blockers %v, %v", blockers, err)
	}
	if plural(1, "person has", "people have") != "person has" || plural(2, "person has", "people have") != "people have" {
		t.Error("plural")
	}

	// The certificate side of a move: a source the server does not have is unavailable, and the swap changes nothing itself.
	m := &moveCerts{}
	for _, target := range []string{tlsmove.SourceACME, tlsmove.SourceAuthority, "env"} {
		if _, err := m.Prepare(ctx, "rmm.example.com", target); err == nil {
			t.Errorf("a %s move prepared with nothing to move to", target)
		}
	}
	if err := m.Swap(ctx, "rmm.example.com", tlsmove.SourceACME); err != nil {
		t.Error(err)
	}
	if m.SwapDelay(ctx, "rmm.example.com") != 0 {
		t.Error("a swap delay without a certificate service")
	}
	m.setEnv(func(*tls.ClientHelloInfo) (*tls.Certificate, error) { return nil, nil })
	if _, err := m.Prepare(ctx, "rmm.example.com", "env"); err == nil {
		t.Error("an environment source with no certificate prepared")
	}
	// With a certificate the environment gives, the move back to it carries its chain.
	m.setEnv(func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
		return &tls.Certificate{Certificate: [][]byte{{1, 2, 3}}}, nil
	})
	if p, err := m.Prepare(ctx, "rmm.example.com", "env"); err != nil || len(p.Chain) != 1 {
		t.Errorf("the environment's chain: %v %v", p, err)
	}
	// A challenge of the ACME TLS-ALPN-01 kind is always the base's, whichever source a name is served from.
	var asked []string
	route := m.route(nil, func(h *tls.ClientHelloInfo) (*tls.Certificate, error) {
		asked = append(asked, h.ServerName)
		return nil, nil
	})
	if _, err := route(&tls.ClientHelloInfo{ServerName: "rmm.example.com", SupportedProtos: []string{"acme-tls/1"}}); err != nil || len(asked) != 1 {
		t.Errorf("a challenge: %v %v", asked, err)
	}
	// The names the console can move are none when TLS ends at a proxy.
	if moveNames(cfg) != nil {
		t.Error("move names behind a proxy")
	}
}
