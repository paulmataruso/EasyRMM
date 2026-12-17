//go:build integration

package hyperv

import (
	"context"
	"errors"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The setting is off for a new organization, CheckUnencryptedReplica refuses with the stable code, turning it on lets it
// through, and an unknown organization is not found.
func TestCheckUnencryptedReplica(t *testing.T) {
	inst := testdb.New(t)
	db := inst.DB
	ctx := context.Background()
	org := uuid.New()
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO organizations (id, name) VALUES ($1, 'Replica Co')`, org)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	check := func(id uuid.UUID) error {
		return db.ReadTx(ctx, database.System, func(tx pgx.Tx) error { return CheckUnencryptedReplica(ctx, tx, id) })
	}
	var ae *apperr.Error
	if err := check(org); !errors.As(err, &ae) || ae.Code != CodeUnencryptedReplicaRefused {
		t.Fatalf("default off: %v", err)
	}
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE organizations SET hyperv_allow_unencrypted_replica = true WHERE id = $1`, org)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if err := check(org); err != nil {
		t.Errorf("on: %v", err)
	}
	if err := check(uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("unknown organization: %v", err)
	}
}
