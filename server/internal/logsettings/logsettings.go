// Package logsettings holds the log settings that only the server uses
// (ADR-0060, "Settings and who"): how long an organization's logs are kept,
// whether they are stored or only forwarded, and the daily quotas. Each is set
// for the platform and may be set for an organization, which then differs from
// the platform; a column left null inherits.
package logsettings

import (
	"context"
	"errors"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// Modes.
const (
	ModeStore   = "store"
	ModeForward = "forward"
)

// Values is one row: what is set at a scope. A nil field inherits.
type Values struct {
	RetentionDays          *int    `json:"retentionDays"`
	Mode                   *string `json:"mode"`
	DeviceDailyBytes       *int64  `json:"deviceDailyBytes"`
	OrganizationDailyBytes *int64  `json:"organizationDailyBytes"`
	// MaxSizeBytes is the whole store's size cap (the platform's row only);
	// SharePercent an organization's share of the usable space, past which it
	// is refused first when the store is nearly full.
	MaxSizeBytes *int64 `json:"maxSizeBytes"`
	SharePercent *int   `json:"sharePercent"`
}

// Effective is what is in effect: every field set.
type Effective struct {
	RetentionDays          int    `json:"retentionDays"`
	Mode                   string `json:"mode"`
	DeviceDailyBytes       int64  `json:"deviceDailyBytes"`
	OrganizationDailyBytes int64  `json:"organizationDailyBytes"` // 0: none
	MaxSizeBytes           int64  `json:"maxSizeBytes"`           // 0: none
	SharePercent           int    `json:"sharePercent"`           // 0: twice its part of all devices
}

// Settings is a scope's own values and what is in effect there.
type Settings struct {
	Set       Values     `json:"set"`
	Effective Effective  `json:"effective"`
	UpdatedAt *time.Time `json:"updatedAt,omitempty"`
}

// Service reads and writes the settings.
type Service struct {
	db    *database.DB
	audit *audit.Logger
}

// New returns a Service.
func New(db *database.DB, auditLog *audit.Logger) *Service { return &Service{db: db, audit: auditLog} }

func builtin() Effective {
	return Effective{RetentionDays: logstore.DefaultRetentionDays, Mode: ModeStore, DeviceDailyBytes: logstore.DailyBytes}
}

func resolve(base Effective, v Values) Effective {
	if v.RetentionDays != nil {
		base.RetentionDays = *v.RetentionDays
	}
	if v.Mode != nil {
		base.Mode = *v.Mode
	}
	if v.DeviceDailyBytes != nil {
		base.DeviceDailyBytes = *v.DeviceDailyBytes
	}
	if v.OrganizationDailyBytes != nil {
		base.OrganizationDailyBytes = *v.OrganizationDailyBytes
	}
	if v.MaxSizeBytes != nil {
		base.MaxSizeBytes = *v.MaxSizeBytes
	}
	if v.SharePercent != nil {
		base.SharePercent = *v.SharePercent
	}
	return base
}

func load(ctx context.Context, tx pgx.Tx, org *uuid.UUID) (Values, *time.Time, error) {
	var v Values
	var at time.Time
	err := tx.QueryRow(ctx, `SELECT retention_days, mode, device_daily_bytes, organization_daily_bytes, max_size_bytes, share_percent, updated_at
		FROM log_settings WHERE organization_id IS NOT DISTINCT FROM $1`, org).Scan(&v.RetentionDays, &v.Mode, &v.DeviceDailyBytes, &v.OrganizationDailyBytes,
		&v.MaxSizeBytes, &v.SharePercent, &at)
	if errors.Is(err, pgx.ErrNoRows) {
		return v, nil, nil
	}
	return v, &at, err
}

// Platform returns the platform's settings.
func (s *Service) Platform(ctx context.Context) (Settings, error) {
	var out Settings
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		v, at, err := load(ctx, tx, nil)
		out = Settings{Set: v, Effective: resolve(builtin(), v), UpdatedAt: at}
		return err
	})
	return out, err
}

// Organization returns an organization's settings: its own values, and what
// is in effect after the platform's.
func (s *Service) Organization(ctx context.Context, org uuid.UUID) (Settings, error) {
	var out Settings
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		p, _, err := load(ctx, tx, nil)
		if err != nil {
			return err
		}
		v, at, err := load(ctx, tx, &org)
		out = Settings{Set: v, Effective: resolve(resolve(builtin(), p), v), UpdatedAt: at}
		return err
	})
	return out, err
}

// IngestPolicy implements logstore.PolicySource.
func (s *Service) IngestPolicy(ctx context.Context, org uuid.UUID) (logstore.IngestPolicy, error) {
	st, err := s.Organization(ctx, org)
	if err != nil {
		return logstore.IngestPolicy{}, err
	}
	e := st.Effective
	return logstore.IngestPolicy{RetentionDays: e.RetentionDays, Forward: e.Mode == ModeForward,
		DeviceDailyBytes: e.DeviceDailyBytes, OrganizationDailyBytes: e.OrganizationDailyBytes}, nil
}

func check(v Values) error {
	f := apperr.Fields{}
	if v.RetentionDays != nil {
		f.Check(slices.Contains(logstore.RetentionDays, *v.RetentionDays), "retentionDays", "must be 7, 14, 30, 60, 90, 180 or 365")
	}
	if v.Mode != nil {
		f.Check(*v.Mode == ModeStore || *v.Mode == ModeForward, "mode", "must be store or forward")
	}
	for name, b := range map[string]*int64{"deviceDailyBytes": v.DeviceDailyBytes, "organizationDailyBytes": v.OrganizationDailyBytes} {
		if b != nil {
			f.Check(*b >= 1<<20 && *b <= 1<<40, name, "must be from 1 MiB to 1 TiB a day")
		}
	}
	if v.MaxSizeBytes != nil {
		f.Check(*v.MaxSizeBytes >= 1<<30 && *v.MaxSizeBytes <= 1<<50, "maxSizeBytes", "must be from 1 GiB to 1 PiB")
	}
	if v.SharePercent != nil {
		f.Check(*v.SharePercent >= 1 && *v.SharePercent <= 100, "sharePercent", "must be from 1 to 100 percent")
	}
	return f.Err()
}

// Put sets a scope's values: org nil is the platform's. A field left out
// inherits again.
func (s *Service) Put(ctx context.Context, actor audit.Actor, org *uuid.UUID, v Values) (Settings, error) {
	if err := check(v); err != nil {
		return Settings{}, err
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		old, _, err := load(ctx, tx, org)
		if err != nil {
			return err
		}
		var by *uuid.UUID
		if actor.ID != uuid.Nil {
			by = &actor.ID
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO log_settings (organization_id, retention_days, mode, device_daily_bytes, organization_daily_bytes, max_size_bytes, share_percent, updated_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
			ON CONFLICT (organization_id) DO UPDATE SET retention_days = $2, mode = $3, device_daily_bytes = $4,
				organization_daily_bytes = $5, max_size_bytes = $6, share_percent = $7, updated_at = now(), updated_by = $8`,
			org, v.RetentionDays, v.Mode, v.DeviceDailyBytes, v.OrganizationDailyBytes, v.MaxSizeBytes, v.SharePercent, by); err != nil {
			return err
		}
		var orgID uuid.UUID
		if org != nil {
			orgID = *org
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: actor, Action: "logs.settings_update", TargetType: "log_settings",
			TargetID: orgID.String(), OrganizationID: orgID, Outcome: audit.Success,
			Details: map[string]any{"old": old, "new": v, "platform": org == nil}})
	})
	if err != nil {
		return Settings{}, err
	}
	if org == nil {
		return s.Platform(ctx)
	}
	return s.Organization(ctx, *org)
}

// MaxSize is the platform's size cap for the store, 0 for none
// (logstore.SpaceSource).
func (s *Service) MaxSize(ctx context.Context) (int64, error) {
	p, err := s.Platform(ctx)
	return p.Effective.MaxSizeBytes, err
}

// Share is the fraction of the store's usable space an organization may hold
// before it is refused first (logstore.SpaceSource): what its settings say, else
// twice its part of all devices, at most all of it.
func (s *Service) Share(ctx context.Context, org uuid.UUID) (float64, error) {
	st, err := s.Organization(ctx, org)
	if err != nil {
		return 0, err
	}
	if st.Effective.SharePercent > 0 {
		return float64(st.Effective.SharePercent) / 100, nil
	}
	var mine, all int64
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FILTER (WHERE organization_id = $1), count(*) FROM devices`, org).Scan(&mine, &all)
	})
	if err != nil || all == 0 {
		return 1, err
	}
	return min(1, float64(logstore.ShareMultiplier*mine)/float64(all)), nil
}
