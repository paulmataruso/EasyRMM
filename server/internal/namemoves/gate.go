package namemoves

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
)

// Step 1's gate (ADR-0061): every computer seen in the last 30 days must have
// an agent that can follow a move, or the super administrator chooses to
// start anyway. An agent that cannot, an old build, stays on the old name
// until it is updated (the page offers to update them) or moved by hand.

// Incapable is a computer whose EasyRMM agent has not announced that it can
// follow a move.
type Incapable struct {
	DeviceID uuid.UUID `json:"deviceId"`
	Name     string    `json:"name"`
	SeenAt   time.Time `json:"seenAt"`
}

// IncapableAgents lists the computers seen in the last SeenWithin, inside the
// development scope, whose agent did not announce move.easyrmm at its last
// check-in, at most MaxFailures.
func IncapableAgents(ctx context.Context, db *database.DB, now time.Time) ([]Incapable, int, error) {
	out := []Incapable{}
	total := 0
	err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.name, d.agent_last_seen_at, d.organization_id
			FROM devices d
			WHERE d.agent_public_key IS NOT NULL AND d.agent_uninstalled_at IS NULL
			  AND d.agent_last_seen_at >= $1 AND NOT d.agent_move_capable
			ORDER BY d.name, d.id`, now.Add(-SeenWithin))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var d Incapable
			var org uuid.UUID
			if err := rows.Scan(&d.DeviceID, &d.Name, &d.SeenAt, &org); err != nil {
				return err
			}
			if !devscope.Allowed(org) {
				continue
			}
			total++
			if len(out) < MaxFailures {
				out = append(out, d)
			}
		}
		return rows.Err()
	})
	return out, total, err
}

// StartBlockers is Deps.StartBlockers for a database.
func StartBlockers(db *database.DB, now func() time.Time) func(ctx context.Context, to Pair) ([]string, error) {
	return func(ctx context.Context, _ Pair) ([]string, error) {
		if now == nil {
			now = time.Now
		}
		_, n, err := IncapableAgents(ctx, db, now())
		if err != nil || n == 0 {
			return nil, err
		}
		return []string{fmt.Sprintf("%d computer%s seen in the last 30 days %s an agent that cannot follow a move yet", n, plural(n), hasHave(n))}, nil
	}
}

func hasHave(n int) string {
	if n == 1 {
		return "has"
	}
	return "have"
}

// DB is the database the service uses, for the readers that list devices.
func (s *Service) DB() *database.DB { return s.d.DB }

// StartBlocking is what step 1 waits for now.
func (s *Service) StartBlocking(ctx context.Context) ([]string, error) {
	if s.d.StartBlockers == nil {
		return nil, nil
	}
	return s.d.StartBlockers(ctx, Pair{})
}
