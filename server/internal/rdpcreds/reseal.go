package rdpcreds

import (
	"context"
	"fmt"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// resealBatch bounds how many saved passwords one pass moves, so a large
// table never holds a transaction for long; the next pass takes the rest.
const resealBatch = 200

// Reseal seals the saved passwords again under the secrets key now in force
// (ADR-0079 slice 5). After EASYRMM_SECRET_KEY is rotated, the old key stays in
// EASYRMM_SECRET_KEYS_PREVIOUS only for as long as some value is sealed under
// it; this moves every saved password to the new key so the old one can be
// dropped. Each password is opened and sealed again with the same associated
// data, and the row is changed only if nobody replaced it meanwhile. The count
// moved goes to one audit row, with no row named. A password that cannot be
// opened (a key that was dropped too early) is an error naming the row, never a
// silent loss; the rest are still moved.
func (s *Service) Reseal(ctx context.Context) error {
	err := s.resealDevice(ctx)
	if err2 := s.resealAccounts(ctx); err == nil {
		err = err2
	}
	return err
}

func (s *Service) resealDevice(ctx context.Context) error {
	type row struct {
		id, device uuid.UUID
		scope      string
		user       *uuid.UUID
		sealed     string
	}
	var todo []row
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, device_id, scope, user_id, sealed_password FROM device_rdp_credentials ORDER BY id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var r row
			if err := rows.Scan(&r.id, &r.device, &r.scope, &r.user, &r.sealed); err != nil {
				return err
			}
			if s.sealer.NeedsReseal(r.sealed) {
				todo = append(todo, r)
			}
		}
		return rows.Err()
	})
	if err != nil || len(todo) == 0 {
		return err
	}
	if len(todo) > resealBatch {
		todo = todo[:resealBatch]
	}
	moved, failed := 0, 0
	var firstErr error
	for _, r := range todo {
		ad := associatedData(r.id, r.device, r.scope, r.user)
		pw, err := s.sealer.Open(r.sealed, ad)
		if err != nil {
			failed++
			if firstErr == nil {
				firstErr = fmt.Errorf("rdpcreds: opening the saved password %s for sealing again (was EASYRMM_SECRET_KEY changed without listing the old key in EASYRMM_SECRET_KEYS_PREVIOUS?): %w", r.id, err)
			}
			continue
		}
		sealed, err := s.sealer.Seal(pw, ad)
		clear(pw)
		if err != nil {
			return err
		}
		err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			tag, err := tx.Exec(ctx, `UPDATE device_rdp_credentials SET sealed_password = $3 WHERE id = $1 AND sealed_password = $2`, r.id, r.sealed, sealed)
			if err != nil {
				return err
			}
			moved += int(tag.RowsAffected())
			return nil
		})
		if err != nil {
			return err
		}
	}
	if moved > 0 {
		if err := s.audit.Record(ctx, audit.Event{
			Actor: audit.SystemActor("rdpcreds"), Action: ActionResealed, TargetType: "rdp_credentials",
			Outcome: audit.Success, Details: map[string]any{"count": moved, "failed": failed},
		}); err != nil {
			return err
		}
	}
	return firstErr
}
