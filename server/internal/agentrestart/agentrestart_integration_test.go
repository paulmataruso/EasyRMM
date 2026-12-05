//go:build integration

package agentrestart

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

const buildSHA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

type fixture struct {
	t    *testing.T
	ctx  context.Context
	db   *database.DB
	jobs *jobs.Service
	svc  *Service
	acme uuid.UUID
	hq   uuid.UUID
	oth  uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	ds := devices.New(inst.DB, false)
	ds.SetBuilds(func(uuid.UUID, string, string) (devices.ServedBuild, bool) {
		return devices.ServedBuild{SHA256: buildSHA, Version: "1.0.1"}, true
	})
	f.svc = New(ds, f.jobs)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.oth = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	return f
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	for _, a := range as {
		var org, site *uuid.UUID
		if a.OrganizationID != uuid.Nil {
			org = &a.OrganizationID
		}
		if a.SiteID != uuid.Nil {
			site = &a.SiteID
		}
		f.exec(`INSERT INTO role_assignments (user_id, role, organization_id, site_id) VALUES ($1, $2, $3, $4)`, id, string(a.Role), org, site)
	}
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

// device makes an enrolled computer whose agent lists what it takes: the
// restart too, unless old.
func (f *fixture) device(site uuid.UUID, name, platform string, old bool) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	id := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ((SELECT organization_id FROM sites WHERE id = $1), $1, $2, $2, $3, $4, now(), now()) RETURNING id`, site, name, platform, key)
	accepts := []string{agentproto.CapJobParams, agentproto.CapJobNative}
	if !old {
		accepts = append(accepts, agentproto.CapAgentRestart)
	}
	f.exec(`UPDATE devices SET agent_version = '1.0.0', agent_sha256 = $2, agent_accepts = $3, agent_accepts_build = $2 WHERE id = $1`, id, buildSHA, accepts)
	return id
}

func TestRestartIsATierTwoNativeJob(t *testing.T) {
	f := newFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	lnx := f.device(f.hq, "HQ-LNX", "linux", false)
	win := f.device(f.hq, "HQ-WIN", "windows", false)
	branch := f.device(f.oth, "BR-LNX", "linux", false)
	old := f.device(f.hq, "HQ-OLD", "linux", true)
	mac := f.device(f.hq, "HQ-MAC", "macos", false)

	// Refused: no permission, another site, the wrong name, no name, an old agent, a platform without it.
	for name, c := range map[string]struct {
		as      access.Caller
		device  uuid.UUID
		confirm string
	}{
		"a viewer":          {viewer, lnx, "HQ-LNX"},
		"another site":      {siteAdmin, branch, "BR-LNX"},
		"the wrong name":    {siteAdmin, lnx, "HQ-WIN"},
		"no name":           {siteAdmin, lnx, ""},
		"an agent too old":  {siteAdmin, old, "HQ-OLD"},
		"a Mac":             {siteAdmin, mac, "HQ-MAC"},
		"an unknown device": {siteAdmin, uuid.New(), "x"},
	} {
		if _, err := f.svc.Start(f.ctx, c.as, c.device, c.confirm); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if n := f.count(`SELECT count(*) FROM jobs WHERE kind = 'agent_restart'`); n != 0 {
		t.Fatalf("%d jobs after the refusals", n)
	}
	_, err := f.svc.Start(f.ctx, siteAdmin, old, "HQ-OLD")
	var ae *apperr.Error
	if !errors.As(err, &ae) || !strings.Contains(ae.Fields["deviceIds"], "cannot restart itself; update") {
		t.Errorf("an old agent is told to update: %v", err)
	}

	// The name is compared without case or margins; each platform gets a signed native job.
	for _, c := range []struct {
		device  uuid.UUID
		confirm string
	}{{lnx, "  hq-lnx "}, {win, "HQ-WIN"}} {
		j, err := f.svc.Start(f.ctx, siteAdmin, c.device, c.confirm)
		if err != nil {
			t.Fatal(err)
		}
		if j.Kind != jobs.KindAgentRestart {
			t.Errorf("kind %q", j.Kind)
		}
		var shell, body string
		var requires []string
		var signed bool
		var payload json.RawMessage
		if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(f.ctx, `SELECT shell, body, requires, signed_bytes > 0, native FROM jobs WHERE id = $1`, j.ID).Scan(&shell, &body, &requires, &signed, &payload)
		}); err != nil {
			t.Fatal(err)
		}
		if shell != agentproto.ShellNative || body != agentproto.NativeAgentRestart || !signed || !strings.Contains(strings.Join(requires, ","), agentproto.CapAgentRestart) {
			t.Errorf("job %q %q signed=%v requires=%v", shell, body, signed, requires)
		}
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, AuditAction); n != 2 {
		t.Errorf("%d audit records", n)
	}
}

func TestRestartIsRefusedWhileTheAgentUpdates(t *testing.T) {
	f := newFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	lnx := f.device(f.hq, "HQ-LNX", "linux", false)
	// The device runs an older build than the server serves, and was told to update.
	other := strings.Repeat("b", 64)
	f.exec(`UPDATE devices SET agent_sha256 = $2, agent_accepts_build = $2 WHERE id = $1`, lnx, other)
	f.exec(`INSERT INTO agent_updates (device_id, target_sha256, state, attempts, attempt_id, sent_at) VALUES ($1, $2, 'sent', 1, gen_random_uuid(), now())`, lnx, buildSHA)
	var ae *apperr.Error
	if _, err := f.svc.Start(f.ctx, siteAdmin, lnx, "HQ-LNX"); !errors.As(err, &ae) || ae.Code != "agent_updating" {
		t.Fatalf("a restart during an update: %v", err)
	}
	// Once the update is not in flight, it goes.
	f.exec(`UPDATE agent_updates SET state = 'queued' WHERE device_id = $1`, lnx)
	if _, err := f.svc.Start(f.ctx, siteAdmin, lnx, "HQ-LNX"); err != nil {
		t.Fatal(err)
	}
}

func TestNativeFailure(t *testing.T) {
	no := agentproto.NativeResult(agentproto.NativeAgentRestartVersion, nil, agentproto.ReasonAgentUpdating, "The agent is updating.")
	yes := agentproto.NativeResult(agentproto.NativeAgentRestartVersion, map[string]any{"scheduled": true}, "", "")
	for _, c := range []struct {
		out    string
		msg    string
		failed bool
	}{
		{"", "", false},
		{yes, "", false},
		{"text\n" + no, "The agent is updating.", true},
		{agentproto.NativeResultPrefix + "{not json", "", false},
	} {
		if msg, failed := nativeFailure(c.out); msg != c.msg || failed != c.failed {
			t.Errorf("%q: %q, %v", c.out, msg, failed)
		}
	}
}
