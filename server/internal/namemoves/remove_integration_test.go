//go:build integration

package namemoves

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Step 5 retires the old names. It needs step 4, waits for the updater's
// rollback window and for every computer seen lately to be on the new name, and
// can be taken over that list. Afterwards Move back is gone.
func TestRemoveOldNameWaitsForTheWindowAndForComputers(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	status := t.TempDir()
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	env := Pair{Console: a}
	s := New(Deps{DB: db, Env: env, HoldDir: status, Now: func() time.Time { return clock }, Served: func(string) bool { return true }})
	sys := audit.Actor{Type: audit.ActorSystem}

	if _, err := s.RemoveOld(ctx, sys, false); !errors.Is(err, ErrNoMove) {
		t.Errorf("step 5 with no move: %v", err)
	}
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "host"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.RemoveOld(ctx, sys, true); !errors.Is(err, ErrNotYet) {
		t.Errorf("step 5 before step 4, even anyway: %v", err)
	}
	if _, err := s.MoveRedirect(ctx, sys, true); err != nil {
		t.Fatal(err)
	}

	// The updater offers a rollback until an hour from now.
	until := clock.Add(time.Hour)
	if err := os.WriteFile(filepath.Join(status, "status.json"),
		[]byte(`{"rollback":{"to":"1.0.0-rc.11","since":"2026-12-03T09:00:00Z","until":"`+until.Format(time.RFC3339)+`"}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	// A computer seen yesterday whose agent is on the old name, and its EasyPatch
	// agent; one seen last month, which does not count.
	seen := clock.Add(-24 * time.Hour)
	var org, site uuid.UUID
	var onOld, longGone uuid.UUID
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Move') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site); err != nil {
			return err
		}
		add := func(host string, at time.Time, origin string, id *uuid.UUID) error {
			return tx.QueryRow(ctx, `INSERT INTO devices (organization_id, site_id, name, agent_public_key, enrolled_at, agent_last_seen_at, agent_last_origin)
				VALUES ($1, $2, $3, decode(md5(random()::text) || md5(random()::text), 'hex'), now(), $4, $5) RETURNING id`, org, site, host, at, origin).Scan(id)
		}
		if err := add("front-desk", seen, a, &onOld); err != nil {
			return err
		}
		return add("mothballed", clock.Add(-60*24*time.Hour), a, &longGone)
	}); err != nil {
		t.Fatal(err)
	}

	var blocked *BlockedError
	if _, err := s.RemoveOld(ctx, sys, false); !errors.As(err, &blocked) || len(blocked.Reasons) != 2 {
		t.Fatalf("step 5 with a rollback window and a computer on the old name: %v", err)
	}
	p, err := s.PendingRemoval(ctx)
	if err != nil || len(p.Devices) != 1 || p.Devices[0].Name != "front-desk" || p.Devices[0].Agent != "easyrmm" {
		t.Fatalf("pending: %+v %v", p, err)
	}

	// Past the window and the hour after it, the computer moves.
	clock = until.Add(RollbackGrace + time.Minute)
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE devices SET agent_last_origin = $2, agent_last_seen_at = $3 WHERE id = $1`, onOld, b, clock)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := s.RemoveOld(ctx, sys, false); err != nil {
		pp, _ := s.PendingRemoval(ctx)
		t.Fatalf("step 5 with nothing left: %v %+v", err, pp.Devices)
	}
	if _, err := s.RemoveOld(ctx, sys, false); !errors.Is(err, ErrFinished) {
		t.Errorf("step 5 twice: %v", err)
	}
	if _, err := s.Back(ctx, sys); !errors.Is(err, ErrFinished) {
		t.Errorf("Move back after step 5: %v", err)
	}
	if _, gone := s.RetiredFor("old.example.net"); !gone {
		t.Error("the old name is still served")
	}
	if _, gone := s.RetiredFor("rmm.example.com"); gone {
		t.Error("the new name is retired")
	}
}

func TestRemoveOldNameAnywayAndEasyPatchAgents(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	env := Pair{Console: a}
	s := New(Deps{DB: db, Env: env, Now: func() time.Time { return clock }, Served: func(string) bool { return true }})
	sys := audit.Actor{Type: audit.ActorSystem}
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "host"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.MoveRedirect(ctx, sys, true); err != nil {
		t.Fatal(err)
	}
	// A computer whose EasyRMM agent moved but whose EasyPatch agent did not.
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org, site, dev uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Move') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO devices (organization_id, site_id, name, agent_public_key, enrolled_at, agent_last_seen_at, agent_last_origin)
			VALUES ($1, $2, 'patchy', decode(md5(random()::text) || md5(random()::text), 'hex'), now(), $3, $4) RETURNING id`, org, site, clock, b).Scan(&dev); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('0', 64), $2::jsonb)`,
			dev, `{"easyPatch":{"status":"Active","serverUrl":"`+a+`/"}}`)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	var blocked *BlockedError
	if _, err := s.RemoveOld(ctx, sys, false); !errors.As(err, &blocked) {
		t.Fatalf("an EasyPatch agent on the old name did not hold step 5: %v", err)
	}
	if p, _ := s.PendingRemoval(ctx); len(p.Devices) != 1 || p.Devices[0].Agent != "easypatch" {
		t.Errorf("pending: %+v", p)
	}
	m, err := s.RemoveOld(ctx, sys, true)
	if err != nil || m.RemovedAt == nil {
		t.Fatalf("remove anyway: %v", err)
	}
}
