package cabackups

import (
	"context"
	"encoding/json"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/schedule"
)

// tickEvery is how often the worker looks for work.
const tickEvery = time.Minute

// Run is the worker: it starts the backups that fall due, takes the ones that arrived, ends the ones that did not, follows
// the running restores, and tidies up. It stops when ctx ends.
func (s *Service) Run(ctx context.Context) {
	t := time.NewTicker(tickEvery)
	defer t.Stop()
	for {
		s.Tick(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Tick is one pass of the worker. Each step logs its own error and the next still runs.
func (s *Service) Tick(ctx context.Context) {
	for name, step := range map[string]func(context.Context) error{
		"due":      s.startDue,
		"ingest":   s.ingestReceived,
		"sweep":    s.sweepRuns,
		"verifies": s.sweepVerifies,
		"restores": s.pollRestores,
		"overdue":  s.checkOverdue,
		"tidy":     s.tidy,
	} {
		if ctx.Err() != nil {
			return
		}
		if err := step(ctx); err != nil && ctx.Err() == nil {
			s.log.Warn("cabackups: a pass failed", "step", name, "error", err)
		}
	}
}

// startDue starts the backups whose time has come. The next run is set before the backup starts, so that a slow or failing
// start cannot make the same time due twice. An organization outside the development scope is skipped, and its time moves on.
func (s *Service) startDue(ctx context.Context) error {
	type due struct {
		device uuid.UUID
		org    uuid.UUID
	}
	var list []due
	now := s.now()
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		list = nil
		rows, err := tx.Query(ctx, `SELECT p.device_id, p.organization_id, p.schedule, coalesce(nullif(s.timezone, ''), o.timezone, 'UTC')
			FROM ca_backup_policies p JOIN sites s ON s.id = p.site_id JOIN organizations o ON o.id = p.organization_id
			WHERE p.enabled AND p.next_run_at IS NOT NULL AND p.next_run_at <= $1 ORDER BY p.next_run_at FOR UPDATE OF p SKIP LOCKED LIMIT 50`, now)
		if err != nil {
			return err
		}
		type item struct {
			due
			raw  []byte
			zone string
		}
		var items []item
		for rows.Next() {
			var it item
			if err := rows.Scan(&it.device, &it.org, &it.raw, &it.zone); err != nil {
				rows.Close()
				return err
			}
			items = append(items, it)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, it := range items {
			var sc schedule.Schedule
			var next *time.Time
			if json.Unmarshal(it.raw, &sc) == nil {
				next = nextRun(sc, it.zone, now)
			}
			if _, err := tx.Exec(ctx, `UPDATE ca_backup_policies SET next_run_at = $2, last_run_at = $3 WHERE device_id = $1`, it.device, next, now); err != nil {
				return err
			}
			if devscope.Allowed(it.org) {
				list = append(list, it.due)
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	for _, d := range list {
		if _, err := s.StartBackup(ctx, system(), d.device, TriggerScheduled); err != nil {
			s.log.Info("cabackups: a scheduled backup was not started", "device", d.device, "error", err)
		}
	}
	return nil
}

// ingestReceived takes the backups whose result arrived.
func (s *Service) ingestReceived(ctx context.Context) error {
	var ids []uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id FROM ca_backups WHERE status = 'received' ORDER BY created_at LIMIT 20`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	for _, id := range ids {
		if err := s.ingest(ctx, id); err != nil {
			s.log.Warn("cabackups: taking a backup's files", "backup", id, "error", err)
		}
	}
	return nil
}

// sweepRuns ends the backups whose run ended without a result, and a backup that has been running far longer than any
// run lives.
func (s *Service) sweepRuns(ctx context.Context) error {
	var ids []uuid.UUID
	var reasons []string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT b.id, CASE WHEN r.id IS NULL THEN 'run_lost' ELSE 'run_' || r.status END
			FROM ca_backups b LEFT JOIN job_runs r ON r.id = b.run_id
			WHERE b.status = 'running' AND b.run_id IS NOT NULL
			  AND (r.id IS NULL OR r.status IN ('failed', 'timed_out', 'canceled', 'expired', 'lost'))`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			var reason string
			if err := rows.Scan(&id, &reason); err != nil {
				return err
			}
			ids, reasons = append(ids, id), append(reasons, reason)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	for i, id := range ids {
		s.fail(ctx, id, reasons[i])
	}
	// A backup that never got its run (the server stopped between the row and the job) is ended after an hour.
	var stale []uuid.UUID
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id FROM ca_backups WHERE status = 'running' AND run_id IS NULL AND created_at < $1`, s.now().Add(-time.Hour))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			stale = append(stale, id)
		}
		return rows.Err()
	}); err != nil {
		return err
	}
	for _, id := range stale {
		s.fail(ctx, id, "not_started")
	}
	return nil
}

// checkOverdue raises ca_backup_overdue for a policy that is on and has gone two runs without a backup, and clears it when
// a backup arrives (ingest) or the policy is off.
func (s *Service) checkOverdue(ctx context.Context) error {
	type item struct {
		p      *Policy
		org    uuid.UUID
		zone   string
		last   *time.Time
		device string
	}
	var items []item
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+prefixed("p", policyColumns)+`, p.organization_id, coalesce(nullif(s.timezone, ''), o.timezone, 'UTC'),
				(SELECT max(b.backup_time) FROM ca_backups b WHERE b.device_id = p.device_id AND b.status = 'ready'), d.name
			FROM ca_backup_policies p JOIN sites s ON s.id = p.site_id JOIN organizations o ON o.id = p.organization_id JOIN devices d ON d.id = p.device_id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var it item
			var p Policy
			if err := rows.Scan(&p.DeviceID, &p.CAName, &p.Enabled, &p.Schedule, &p.IncludeKey, &p.KeepCount, &p.LocalCopies, &p.NextRunAt, &p.LastRunAt, &p.UpdatedBy, &p.UpdatedAt,
				&it.org, &it.zone, &it.last, &it.device); err != nil {
				return err
			}
			it.p = &p
			items = append(items, it)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	now := s.now()
	for _, it := range items {
		late := devscope.Allowed(it.org) && s.overdue(it.p, it.zone, it.last, now)
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			if late {
				return raiseAlert(ctx, tx, it.p.DeviceID, AlertOverdue, "CA backup overdue", it.p.DeviceID.String(), it.p.CAName, "warning",
					"No backup of "+it.p.CAName+" on "+it.device+" has been stored for two scheduled runs.")
			}
			return resolveAlert(ctx, tx, it.p.DeviceID, AlertOverdue, it.p.DeviceID.String())
		})
		if err != nil {
			return err
		}
	}
	return nil
}

// prefixed puts a table alias before each column of a comma list.
func prefixed(alias, cols string) string {
	out := ""
	start := 0
	for i := 0; i <= len(cols); i++ {
		if i == len(cols) || cols[i] == ',' {
			col := cols[start:i]
			for len(col) > 0 && col[0] == ' ' {
				col = col[1:]
			}
			if out != "" {
				out += ", "
			}
			out += alias + "." + col
			start = i + 1
		}
	}
	return out
}

// tidy removes the links and approvals that are over, and the passwords no backup keeps.
func (s *Service) tidy(ctx context.Context) error {
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM ca_backup_links WHERE expires_at < now() - interval '1 hour'`); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM ca_backup_approvals WHERE expires_at < now() - interval '7 days'`)
		return err
	}); err != nil {
		return err
	}
	_, err := s.sweepOrphanCredentials(ctx)
	return err
}
