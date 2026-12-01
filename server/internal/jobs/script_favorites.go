package jobs

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// SetScriptFavorite adds a script to the caller's favorites, or removes it.
// Both are idempotent. A script the caller may not read answers not found.
// A favorite is a personal preference, not an administrative act, so it is
// not written to the audit log.
func (s *Service) SetScriptFavorite(ctx context.Context, c access.Caller, id uuid.UUID, favorite bool) (*Script, error) {
	// A favorite belongs to a person; internal work has none.
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	var sc *Script
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		if sc, err = s.getScript(ctx, tx, c, id, false); err != nil {
			return err
		}
		user := c.Principal.UserID
		if favorite {
			_, err = tx.Exec(ctx, `INSERT INTO script_favorites (user_id, script_id) VALUES ($1, $2) ON CONFLICT DO NOTHING`, user, id)
		} else {
			_, err = tx.Exec(ctx, `DELETE FROM script_favorites WHERE user_id = $1 AND script_id = $2`, user, id)
		}
		sc.Favorite = favorite
		return err
	})
	if err != nil {
		return nil, err
	}
	sc.Body = ""
	return sc, nil
}

// favoriteIDs returns the scripts the caller has starred.
func favoriteIDs(ctx context.Context, tx pgx.Tx, c access.Caller) (map[uuid.UUID]bool, error) {
	out := map[uuid.UUID]bool{}
	if c.Principal == nil {
		return out, nil
	}
	rows, err := tx.Query(ctx, `SELECT script_id FROM script_favorites WHERE user_id = $1`, c.Principal.UserID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out[id] = true
	}
	return out, rows.Err()
}
