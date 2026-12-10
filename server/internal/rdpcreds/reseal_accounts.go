package rdpcreds

import (
	"context"
	"fmt"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// resealAccounts is Reseal for the saved accounts of groups, sites and organizations (accounts.go).
func (s *Service) resealAccounts(ctx context.Context) error {
	type row struct {
		id, target            uuid.UUID
		level, purpose, scope string
		user                  *uuid.UUID
		sealed                string
	}
	var todo []row
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, level, coalesce(group_id, site_id, organization_id), purpose, scope, user_id, sealed_password FROM saved_accounts ORDER BY id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var r row
			if err := rows.Scan(&r.id, &r.level, &r.target, &r.purpose, &r.scope, &r.user, &r.sealed); err != nil {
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
		ad := accountAD(r.id, r.level, r.target, r.purpose, r.scope, r.user)
		pw, err := s.sealer.Open(r.sealed, ad)
		if err != nil {
			failed++
			if firstErr == nil {
				firstErr = fmt.Errorf("rdpcreds: opening the saved account password %s for sealing again (was EASYRMM_SECRET_KEY changed without listing the old key in EASYRMM_SECRET_KEYS_PREVIOUS?): %w", r.id, err)
			}
			continue
		}
		sealed, err := s.sealer.Seal(pw, ad)
		clear(pw)
		if err != nil {
			return err
		}
		err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			tag, err := tx.Exec(ctx, `UPDATE saved_accounts SET sealed_password = $3 WHERE id = $1 AND sealed_password = $2`, r.id, r.sealed, sealed)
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
			Actor: audit.SystemActor("rdpcreds"), Action: ActionResealed, TargetType: "saved_accounts",
			Outcome: audit.Success, Details: map[string]any{"count": moved, "failed": failed},
		}); err != nil {
			return err
		}
	}
	return firstErr
}
