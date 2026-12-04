//go:build integration

package namemoves

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Step 1 waits for computers seen lately whose agent cannot follow a move;
// Start anyway takes it over that list. A computer not seen for 30 days, or
// one whose agent can follow, does not count.
func TestStartWaitsForAgentsThatCannotFollow(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	now := func() time.Time { return clock }
	env := Pair{Console: a}
	s := New(Deps{DB: db, Env: env, Now: now, Served: func(string) bool { return true }, StartBlockers: StartBlockers(db, now)})
	sys := audit.Actor{Type: audit.ActorSystem}

	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org, site uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Gate') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site); err != nil {
			return err
		}
		add := func(name string, seen time.Time, capable bool) error {
			_, err := tx.Exec(ctx, `INSERT INTO devices (organization_id, site_id, name, agent_public_key, enrolled_at, agent_last_seen_at, agent_move_capable)
				VALUES ($1, $2, $3, decode(md5(random()::text) || md5(random()::text), 'hex'), now(), $4, $5)`, org, site, name, seen, capable)
			return err
		}
		if err := add("old-agent", clock.Add(-time.Hour), false); err != nil {
			return err
		}
		if err := add("new-agent", clock.Add(-time.Hour), true); err != nil {
			return err
		}
		// It already trusts the new name: its answer for it passed.
		if _, err := tx.Exec(ctx, `INSERT INTO device_tls_state (device_id, origin, capable, host_capable, trusts)
			SELECT id, 'old.example.com', true, true, 'system' FROM devices WHERE name = 'new-agent'`); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO device_tls_trust (device_id, scope, host, purpose, chain, chain_digest, add_certs, chain_id, state)
			SELECT id, 'agent', $1, 'target', '[]', repeat('d', 64), '[]', 'c', 'passed' FROM devices WHERE name = 'new-agent'`, hostOf(b)); err != nil {
			return err
		}
		return add("mothballed", clock.Add(-60*24*time.Hour), false)
	}); err != nil {
		t.Fatal(err)
	}

	list, total, err := IncapableAgents(ctx, db, clock)
	if err != nil || total != 1 || len(list) != 1 || list[0].Name != "old-agent" {
		t.Fatalf("incapable: %+v %d %v", list, total, err)
	}
	var blocked *BlockedError
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "console"); !errors.As(err, &blocked) || len(blocked.Reasons) != 1 {
		t.Fatalf("start with an agent that cannot follow: %v", err)
	}
	if ms, _ := s.List(ctx); len(ms) != 0 {
		t.Fatalf("a refused start left a move: %+v", ms)
	}
	if _, err := s.StartAnyway(ctx, sys, env, Pair{Console: b}, "console"); err != nil {
		t.Fatalf("start anyway: %v", err)
	}
}

// The page lists each server's record and forgets those not seen for 30 days.
func TestServersAndForget(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	s := New(Deps{DB: db, Env: Pair{Console: a}, Now: func() time.Time { return clock }})
	sys := audit.Actor{Type: audit.ActorSystem}
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO server_env_pairs (server_id, console_url, seen_at) VALUES
			('aaaaaaaaaaaaaaaaaaaaaaaa', $1, $3), ('bbbbbbbbbbbbbbbbbbbbbbbb', $2, $4)`, a, b, clock.Add(-time.Minute), clock.Add(-40*24*time.Hour))
		return err
	}); err != nil {
		t.Fatal(err)
	}
	list, err := s.Servers(ctx)
	if err != nil || len(list) != 2 || list[0].Stale || !list[1].Stale {
		t.Fatalf("servers: %+v %v", list, err)
	}
	if err := s.ForgetServer(ctx, sys, "aaaaaaaaaaaaaaaaaaaaaaaa"); !errors.Is(err, ErrNotStale) {
		t.Errorf("forgetting a server seen a minute ago: %v", err)
	}
	if err := s.ForgetServer(ctx, sys, "bbbbbbbbbbbbbbbbbbbbbbbb"); err != nil {
		t.Fatal(err)
	}
	if err := s.ForgetServer(ctx, sys, "bbbbbbbbbbbbbbbbbbbbbbbb"); !errors.Is(err, pgx.ErrNoRows) {
		t.Errorf("forgetting it twice: %v", err)
	}
}

// Step 5 also waits for MeshAgents still on the old remote access name and for
// computers waiting for approval, which keep asking on the old address.
func TestRemovalCountsMeshAgentsAndComputersWaitingForApproval(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	const oldMesh, newMesh = "https://mesh.old.example.net", "https://mesh.rmm.example.com"
	env := Pair{Console: a, Mesh: oldMesh}
	s := New(Deps{DB: db, Env: env, Now: func() time.Time { return clock }, Served: func(string) bool { return true }})
	sys := audit.Actor{Type: audit.ActorSystem}
	if _, err := s.Start(ctx, sys, env, Pair{Console: b, Mesh: newMesh}, "host"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.MoveRemote(ctx, sys); err != nil {
		t.Fatal(err)
	}
	if _, err := s.MoveRedirect(ctx, sys, true); err != nil {
		t.Fatal(err)
	}
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org, site, tok uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Mesh') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site); err != nil {
			return err
		}
		// Its EasyRMM agent is on the new name; its MeshAgent is not.
		if _, err := tx.Exec(ctx, `INSERT INTO devices (organization_id, site_id, name, agent_public_key, enrolled_at, agent_last_seen_at, agent_last_origin, agent_mesh_host)
			VALUES ($1, $2, 'remote-pc', decode(md5(random()::text) || md5(random()::text), 'hex'), now(), $3, $4, 'mesh.old.example.net:443')`, org, site, clock, b); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO approval_tokens (name, token_hash, expires_at) VALUES ('t', decode(md5('x') || md5('y'), 'hex'), now() + interval '1 day') RETURNING id`).Scan(&tok); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO enrollment_requests (token_id, public_key, hostname, os_description, platform, agent_version, agent_arch, last_seen_at)
			VALUES ($1, decode(md5('k') || md5('l'), 'hex'), 'waiting-pc', 'os', 'linux', '1', 'amd64', $2)`, tok, clock)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	p, err := s.PendingRemoval(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Devices) != 1 || p.Devices[0].Agent != "meshagent" || len(p.Reasons) != 2 {
		t.Fatalf("pending: %+v", p)
	}
}

// Step 1 also waits for computers whose agent can follow a move but would not
// trust the new name, and lists each with its reason; Start anyway overrides it.
func TestStartWaitsForAgentsThatWouldNotTrustTheNewName(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	now := func() time.Time { return clock }
	env := Pair{Console: a}
	host := hostOf(b)
	s := New(Deps{DB: db, Env: env, Now: now, Served: func(string) bool { return true }, StartBlockers: StartBlockers(db, now)})
	sys := audit.Actor{Type: audit.ActorSystem}

	type dev struct {
		name, origin, trusts, state string
		hostCapable, known          bool
	}
	devs := []dev{
		{"ip-old-build", "192.0.2.10", "ca-file", "", false, true}, // cannot be asked
		{"ip-asked-failed", "192.0.2.11", "ca-file", "failed", true, true},
		{"ip-asked-pending", "192.0.2.12", "ca-file", "pending", true, true},
		{"ip-never-asked", "192.0.2.13", "ca-file", "", true, true},
		{"silent", "", "", "", false, false},
		{"ip-passed", "192.0.2.14", "system+ca-file", "passed", true, true},
		{"on-a-name", "old.example.com", "system", "", false, true}, // public roots: fine
		{"already-there", host, "system", "", false, true},          // not moving
		{"ca-file-on-a-name", "old.example.com", "ca-file", "", true, true},
	}
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org, site uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Trust') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site); err != nil {
			return err
		}
		for _, d := range devs {
			var id uuid.UUID
			if err := tx.QueryRow(ctx, `INSERT INTO devices (organization_id, site_id, name, agent_public_key, enrolled_at, agent_last_seen_at, agent_move_capable)
				VALUES ($1, $2, $3, decode(md5(random()::text) || md5(random()::text), 'hex'), now(), $4, true) RETURNING id`, org, site, d.name, clock.Add(-time.Hour)).Scan(&id); err != nil {
				return err
			}
			if d.known {
				if _, err := tx.Exec(ctx, `INSERT INTO device_tls_state (device_id, origin, capable, host_capable, trusts) VALUES ($1, $2, true, $3, $4)`,
					id, d.origin, d.hostCapable, d.trusts); err != nil {
					return err
				}
			}
			if d.state != "" {
				if _, err := tx.Exec(ctx, `INSERT INTO device_tls_trust (device_id, scope, host, purpose, chain, chain_digest, add_certs, chain_id, state, error)
					VALUES ($1, 'agent', $2, 'target', '[]', repeat('d', 64), '[]', 'c', $3, $4)`, id, host, d.state, map[bool]string{true: "x509: unknown authority", false: ""}[d.state == "failed"]); err != nil {
					return err
				}
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}

	list, total, err := CannotTrust(ctx, db, clock, host)
	if err != nil || total != 6 || len(list) != 6 {
		t.Fatalf("cannot trust: %+v %d %v", list, total, err)
	}
	want := map[string]string{
		"ca-file-on-a-name": "has not been asked",
		"ip-asked-failed":   "x509: unknown authority",
		"ip-asked-pending":  "has not answered",
		"ip-never-asked":    "has not been asked",
		"ip-old-build":      "cannot check a new name",
		"silent":            "",
	}
	delete(want, "silent")
	want["silent"] = "has not said what it trusts"
	for _, d := range list {
		w, ok := want[d.Name]
		if !ok || !strings.Contains(d.Reason, w) {
			t.Errorf("%s: %q", d.Name, d.Reason)
		}
	}
	var blocked *BlockedError
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "console"); !errors.As(err, &blocked) || len(blocked.Reasons) != 1 || !strings.Contains(blocked.Reasons[0], "would not trust "+host) {
		t.Fatalf("start: %v", err)
	}
	if _, err := s.StartAnyway(ctx, sys, env, Pair{Console: b}, "console"); err != nil {
		t.Fatalf("start anyway: %v", err)
	}
	// An IP target is trusted through the internal authority: nothing to list.
	if _, n, _ := CannotTrust(ctx, db, clock, "192.0.2.50"); n != 0 {
		t.Errorf("an IP target counted %d", n)
	}
}
