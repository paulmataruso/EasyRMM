package cabackups

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/schedule"
)

// minIntervalMinutes keeps a backup from running more than hourly.
const minIntervalMinutes = 60

const policyColumns = `device_id, ca_name, enabled, schedule, include_key, keep_count, local_copies, next_run_at, last_run_at, updated_by, updated_at`

func scanPolicy(row pgx.Row) (*Policy, error) {
	var p Policy
	err := row.Scan(&p.DeviceID, &p.CAName, &p.Enabled, &p.Schedule, &p.IncludeKey, &p.KeepCount, &p.LocalCopies, &p.NextRunAt, &p.LastRunAt, &p.UpdatedBy, &p.UpdatedAt)
	return &p, err
}

// cleanSchedule checks a schedule for backups: recurring, at least hourly, with an interval counted from now.
func cleanSchedule(raw json.RawMessage, now time.Time) (schedule.Schedule, error) {
	var sc schedule.Schedule
	if len(raw) == 0 || json.Unmarshal(raw, &sc) != nil {
		return sc, apperr.Invalid("schedule", "Choose when the backup runs.")
	}
	if sc.Kind == schedule.KindOnce {
		return sc, apperr.Invalid("schedule", "A backup runs again and again: choose daily, weekly, monthly or an interval.")
	}
	if sc.Kind == schedule.KindInterval {
		if sc.EveryMinutes < minIntervalMinutes {
			return sc, apperr.Invalid("schedule", "A backup runs at most once an hour.")
		}
		if sc.Anchor == nil {
			a := now.UTC()
			sc.Anchor = &a
		}
	}
	return sc.Clean(now)
}

// nextRun is the first run after the instant, in the zone.
func nextRun(sc schedule.Schedule, zone string, after time.Time) *time.Time {
	loc, err := time.LoadLocation(zone)
	if err != nil {
		loc = time.UTC
	}
	t, ok := sc.Next(loc, after)
	if !ok {
		return nil
	}
	return &t
}

// SetPolicy sets a computer's backup policy: tier 3 when it includes the key (step-up and the CA's name typed), tier 2
// otherwise (the CA's name typed). The key choice is forced: a request without it is refused.
func (s *Service) SetPolicy(ctx context.Context, c access.Caller, deviceID uuid.UUID, in PolicyInput) (*Policy, error) {
	d, err := s.loadDevice(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if err := need(c, rbac.PermCAManage, d.Org, d.Site); err != nil {
		return nil, err
	}
	f := apperr.Fields{}
	name := strings.TrimSpace(in.CAName)
	f.Check(name != "" && len([]rune(name)) <= 128, "caName", "Give the CA's name.")
	f.Check(in.IncludeKey != nil, "includeKey", "Choose whether the backup includes the CA's key.")
	keep := in.KeepCount
	if keep == 0 {
		keep = DefaultKeep
	}
	f.Check(keep >= MinKeep && keep <= MaxKeep, "keepCount", "Keep between 1 and 90 backups.")
	local := DefaultLocalCopies
	if in.LocalCopies != nil {
		local = *in.LocalCopies
	}
	f.Check(local >= 0 && local <= MaxLocalCopies, "localCopies", "Keep between 0 and 3 copies on the CA.")
	f.Check(strings.EqualFold(strings.TrimSpace(in.Confirm), name), "confirm", "Type the CA's name to confirm.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	now := s.now()
	sc, err := cleanSchedule(in.Schedule, now)
	if err != nil {
		return nil, err
	}
	if *in.IncludeKey {
		if err := s.needStepUp(ctx); err != nil {
			return nil, err
		}
		// A key-bearing backup needs the organization's key to seal the password to; the keystore says when it must be
		// opened once first.
		if _, err := s.ks.OrgCredentialKey(ctx, d.Org); err != nil {
			return nil, err
		}
	}
	raw, err := json.Marshal(sc)
	if err != nil {
		return nil, err
	}
	var next *time.Time
	if in.Enabled {
		next = nextRun(sc, d.Zone, now)
	}
	var out *Policy
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		p, err := scanPolicy(tx.QueryRow(ctx, `INSERT INTO ca_backup_policies (device_id, organization_id, site_id, ca_name, enabled, schedule, include_key, keep_count, local_copies, next_run_at, updated_by, updated_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)
			ON CONFLICT (device_id) DO UPDATE SET ca_name = excluded.ca_name, enabled = excluded.enabled, schedule = excluded.schedule,
				include_key = excluded.include_key, keep_count = excluded.keep_count, local_copies = excluded.local_copies,
				next_run_at = excluded.next_run_at, updated_by = excluded.updated_by, updated_at = excluded.updated_at
			RETURNING `+policyColumns, d.ID, d.Org, d.Site, name, in.Enabled, raw, *in.IncludeKey, keep, local, next, c.Actor.Label, now))
		if err != nil {
			return err
		}
		out = p
		return s.auditEvent(ctx, tx, c.Actor, AuditPolicySet, audit.Success, d.Org, d.Site, &d.ID, "device", d.ID, map[string]any{
			"enabled": in.Enabled, "includeKey": *in.IncludeKey, "keepCount": keep, "localCopies": local, "schedule": sc.Kind})
	})
	return out, err
}

// GetPolicy reads a computer's policy with what the page shows beside it. Policy is nil while none is set.
func (s *Service) GetPolicy(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*PolicyView, error) {
	d, err := s.loadDevice(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermCAView, rbac.Site(d.Org, d.Site)) {
		return nil, apperr.NotFound()
	}
	v := &PolicyView{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		p, err := scanPolicy(tx.QueryRow(ctx, `SELECT `+policyColumns+` FROM ca_backup_policies WHERE device_id = $1`, deviceID))
		switch {
		case errors.Is(err, pgx.ErrNoRows):
		case err != nil:
			return err
		default:
			v.Policy = p
		}
		if err := tx.QueryRow(ctx, `SELECT coalesce(sum(size), 0), max(backup_time) FILTER (WHERE status = 'ready')
			FROM ca_backups WHERE device_id = $1 AND status IN ('ready', 'received')`, deviceID).Scan(&v.ServerBytes, &v.LastBackup); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if v.Policy != nil {
		v.Overdue = s.overdue(v.Policy, d.Zone, v.LastBackup, s.now())
	}
	return v, nil
}

// overdue says a policy that is on has gone OverdueFactor runs without a backup. A policy set a moment ago is not overdue
// before its first run.
func (s *Service) overdue(p *Policy, zone string, last *time.Time, now time.Time) bool {
	if !p.Enabled {
		return false
	}
	var sc schedule.Schedule
	if json.Unmarshal(p.Schedule, &sc) != nil {
		return false
	}
	// The period: from the next run to the one after it.
	n1 := nextRun(sc, zone, now)
	if n1 == nil {
		return false
	}
	n2 := nextRun(sc, zone, *n1)
	if n2 == nil {
		return false
	}
	limit := OverdueFactor * n2.Sub(*n1)
	since := p.UpdatedAt
	if last != nil && last.After(since) {
		since = *last
	}
	return now.Sub(since) > limit
}
