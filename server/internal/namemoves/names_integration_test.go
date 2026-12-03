//go:build integration

package namemoves

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// What the rest of the server reads from the moves: the names security keys
// follow, the computers that could not move, and what step 5 waits for before
// any move.
func TestWhatTheServerReadsFromTheMoves(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	env := Pair{Console: a}
	au := audit.New(db, func() time.Time { return clock })
	s := New(Deps{DB: db, Audit: au, Env: env, Now: func() time.Time { return clock }, Served: func(string) bool { return true }})
	sys := audit.Actor{Type: audit.ActorSystem}

	// Before any move: the pair .env names, and nothing to wait for.
	if primary, origins, narrowed := s.ConsoleNames(); primary != a || len(origins) != 1 || narrowed {
		t.Errorf("console names: %q %v %v", primary, origins, narrowed)
	}
	if p, err := s.PendingRemoval(ctx); err != nil || len(p.Reasons) != 0 || len(p.Devices) != 0 {
		t.Errorf("pending with no move: %+v %v", p, err)
	}
	if got, err := s.Blocking(ctx, Pair{Console: b}); err != nil || got != nil {
		t.Errorf("blocking with none configured: %v %v", got, err)
	}
	if _, ok := s.RetiredFor("old.example.net"); ok {
		t.Error("retired with no move")
	}

	m, err := s.Start(ctx, sys, env, Pair{Console: b}, "host")
	if err != nil {
		t.Fatal(err)
	}
	if primary, origins, _ := s.ConsoleNames(); primary != b || len(origins) != 2 || origins[0] != b || origins[1] != a {
		t.Errorf("console names after the move: %q %v", primary, origins)
	}
	if _, err := s.MoveRedirect(ctx, sys, true); err != nil {
		t.Fatal(err)
	}
	if _, _, narrowed := s.ConsoleNames(); !narrowed {
		t.Error("step 4 did not narrow the names")
	}

	// A computer whose agent reported that it could not move shows with the
	// reason, until it reaches the new name.
	var dev uuid.UUID
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org, site uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Move') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO devices (organization_id, site_id, name, agent_public_key, enrolled_at, agent_last_origin)
			VALUES ($1, $2, 'front-desk', decode(md5(random()::text) || md5(random()::text), 'hex'), now(), $3) RETURNING id`, org, site, a).Scan(&dev); err != nil {
			return err
		}
		return au.Write(ctx, tx, audit.Event{Actor: audit.Actor{Type: audit.ActorAgent, ID: dev, Label: "front-desk"}, DeviceID: dev,
			Action: "device.address_change_failed", Outcome: audit.Failure, TargetType: "device", TargetID: dev.String(),
			Details: map[string]any{"error": "the name does not resolve"}})
	}); err != nil {
		t.Fatal(err)
	}
	clock = time.Now().Add(time.Minute)
	fails, err := s.Failures(ctx, m.StartedAt.Add(-time.Hour), b)
	if err != nil || len(fails) != 1 || fails[0].Name != "front-desk" || fails[0].Error != "the name does not resolve" {
		t.Fatalf("failures: %+v %v", fails, err)
	}
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE devices SET agent_last_origin = $2 WHERE id = $1`, dev, b)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if fails, _ := s.Failures(ctx, m.StartedAt.Add(-time.Hour), b); len(fails) != 0 {
		t.Errorf("a computer that reached the new name is still listed: %+v", fails)
	}
}
