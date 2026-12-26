//go:build integration

package wallpaper

import (
	"context"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

func TestRowLevelSecurity(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	var a, b uuid.UUID
	exec := func(scope database.Scope, q string, args ...any) (n int64, err error) {
		err = inst.DB.InTx(ctx, scope, func(tx pgx.Tx) error {
			tag, err := tx.Exec(ctx, q, args...)
			n = tag.RowsAffected()
			return err
		})
		return n, err
	}
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('A') RETURNING id`).Scan(&a); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('B') RETURNING id`).Scan(&b); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO wallpaper_designs (id, name, document, hash) VALUES (gen_random_uuid(), 'x', '{}', repeat('a', 64))`)
		if err == nil {
			_, err = tx.Exec(ctx, `INSERT INTO wallpaper_assignments (organization_id) VALUES ($1), ($2)`, a, b)
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
	mine := database.Scope{Orgs: []uuid.UUID{a}}
	// The designs are the instance's: a tenant scope sees and changes none.
	if n, err := exec(mine, `UPDATE wallpaper_designs SET name = 'y'`); err != nil || n != 0 {
		t.Fatalf("designs: %d %v", n, err)
	}
	// An organization's choice is its own.
	if n, err := exec(mine, `UPDATE wallpaper_assignments SET design_id = NULL`); err != nil || n != 1 {
		t.Fatalf("assignments: %d %v", n, err)
	}
	if _, err := exec(mine, `INSERT INTO wallpaper_assignments (organization_id) VALUES ($1) ON CONFLICT DO NOTHING`, b); err == nil {
		t.Fatal("wrote another organization's choice")
	}
	if n, err := exec(database.Scope{}, `DELETE FROM wallpaper_assignments`); err != nil || n != 0 {
		t.Fatalf("no scope: %d %v", n, err)
	}
}
