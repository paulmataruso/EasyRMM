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
	// Reason says why the computer cannot follow; empty for an agent without
	// the move capability, whose reason is the same for all.
	Reason string `json:"reason,omitempty"`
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

// CannotTrust lists the computers seen in the last SeenWithin, inside the
// development scope, whose agent can follow a move but would not trust the new
// name (ADR-0061, decided in review): one on an IP address that cannot be asked
// about another host (no tls.trust.host.v1), one whose answer for the name is a
// failure or is missing, and one that trusts only its CA file with nobody having
// asked it. A computer already on the name is not one. At most MaxFailures are
// listed; the total counts them all.
func CannotTrust(ctx context.Context, db *database.DB, now time.Time, host string) ([]Incapable, int, error) {
	out := []Incapable{}
	total := 0
	if host == "" || isIP(host) {
		return out, 0, nil // an IP target is trusted through the internal authority, which the move offers
	}
	err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.name, d.agent_last_seen_at, d.organization_id,
				s.device_id IS NOT NULL, coalesce(s.origin, ''), coalesce(s.host_capable, false), coalesce(s.trusts, ''),
				coalesce(t.state, ''), coalesce(t.error, '')
			FROM devices d
			LEFT JOIN device_tls_state s ON s.device_id = d.id
			LEFT JOIN device_tls_trust t ON t.device_id = d.id AND t.scope = 'agent' AND t.host = $2 AND t.purpose = 'target'
			WHERE d.agent_public_key IS NOT NULL AND d.agent_uninstalled_at IS NULL
			  AND d.agent_last_seen_at >= $1 AND d.agent_move_capable
			ORDER BY d.name, d.id`, now.Add(-SeenWithin), host)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var d Incapable
			var org uuid.UUID
			var known, hostCapable bool
			var origin, trusts, state, errText string
			if err := rows.Scan(&d.DeviceID, &d.Name, &d.SeenAt, &org, &known, &origin, &hostCapable, &trusts, &state, &errText); err != nil {
				return err
			}
			if !devscope.Allowed(org) || origin == host {
				continue
			}
			switch {
			case state == "passed":
				continue
			case state == "failed":
				d.Reason = "its agent does not trust the new name: " + errText
			case !known:
				d.Reason = "its agent has not said what it trusts"
			case isIP(origin) && !hostCapable:
				d.Reason = "its agent is on an IP address and cannot check a new name until it is updated"
			case state == "pending":
				d.Reason = "its agent has not answered whether it trusts the new name yet"
			case trusts == "ca-file" || isIP(origin):
				d.Reason = "its agent has not been asked whether it trusts the new name; add the name under Certificates"
			default:
				continue // trusts the system's roots and is on a name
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
	return func(ctx context.Context, to Pair) ([]string, error) {
		if now == nil {
			now = time.Now
		}
		var out []string
		if _, n, err := IncapableAgents(ctx, db, now()); err != nil {
			return nil, err
		} else if n > 0 {
			out = append(out, fmt.Sprintf("%d computer%s seen in the last 30 days %s an agent that cannot follow a move yet", n, plural(n), hasHave(n)))
		}
		list, n, err := CannotTrust(ctx, db, now(), hostOf(to.Console))
		if err != nil {
			return nil, err
		}
		if n > 0 {
			names := ""
			for i, d := range list {
				if i == 5 {
					names += fmt.Sprintf("; and %d more", n-5)
					break
				}
				if i > 0 {
					names += "; "
				}
				names += d.Name + " (" + d.Reason + ")"
			}
			out = append(out, fmt.Sprintf("%d computer%s would not trust %s: %s", n, plural(n), hostOf(to.Console), names))
		}
		return out, nil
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
