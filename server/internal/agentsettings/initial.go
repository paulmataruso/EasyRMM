package agentsettings

import (
	"context"
	"fmt"
	"strings"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// LogsInitial is what setup.sh chose for the two log switches on a new
// install (EASYRMM_LOGS_INITIAL, ADR-0060): "collect", "configure", both
// separated by a comma, or "none".
type LogsInitial struct{ Collect, Configure bool }

// ParseLogsInitial reads EASYRMM_LOGS_INITIAL. Empty is not set (ok false):
// an upgrade has no initial value, and nothing is configured or collected
// until a super administrator turns the switches on.
func ParseLogsInitial(s string) (v LogsInitial, set bool, err error) {
	s = strings.ToLower(strings.TrimSpace(s))
	if s == "" {
		return v, false, nil
	}
	if s == "none" {
		return v, true, nil
	}
	for _, p := range strings.Split(s, ",") {
		switch strings.TrimSpace(p) {
		case "collect":
			v.Collect = true
		case "configure":
			v.Configure = true
		default:
			return v, false, fmt.Errorf("EASYRMM_LOGS_INITIAL must be collect, configure, both separated by a comma, or none; got %q", p)
		}
	}
	return v, true, nil
}

// ApplyLogsInitial writes the platform's two log switches once, when the
// platform's settings for them were never set; from then on the console owns
// them. It reports whether it wrote them.
func (s *Service) ApplyLogsInitial(ctx context.Context, v LogsInitial) (bool, error) {
	wrote := false
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM agent_settings
			WHERE scope = 'platform' AND key = ANY($1)`, []string{LogsConfigureKey, LogsCollectKey}).Scan(&n); err != nil {
			return err
		}
		if n > 0 {
			return nil
		}
		for _, kv := range []struct {
			key string
			on  bool
		}{{LogsConfigureKey, v.Configure}, {LogsCollectKey, v.Collect}} {
			val := "0"
			if kv.on {
				val = "1"
			}
			if _, err := tx.Exec(ctx, `INSERT INTO agent_settings (key, scope, value, enforced, set_by_label)
				VALUES ($1, 'platform', $2, false, 'the installation')`, kv.key, []byte(val)); err != nil {
				return err
			}
			if err := s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("deployment"), Action: ActionSet, Outcome: audit.Success,
				TargetType: "agent_setting", TargetID: "platform:" + kv.key,
				Details: map[string]any{"key": kv.key, "scope": string(ScopePlatform), "new": int(val[0] - '0'), "source": "EASYRMM_LOGS_INITIAL"}}); err != nil {
				return err
			}
		}
		wrote = true
		return nil
	})
	return wrote, err
}
