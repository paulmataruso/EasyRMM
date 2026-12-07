package software

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// PackageSearchSetting is the one instance setting for the server's outbound
// lookups: package IDs in the public Chocolatey catalog (ADR-0106) and
// Microsoft's Office release feed (ADR-0105). Absent means on.
const PackageSearchSetting = "software.package_search"

// PackageSearchEnabled reports whether server-side package lookups are on.
func (s *Service) PackageSearchEnabled(ctx context.Context) (bool, error) {
	on := true
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var v bool
		err := tx.QueryRow(ctx, `SELECT (value #>> '{}')::boolean FROM settings WHERE key = $1`, PackageSearchSetting).Scan(&v)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		on = v
		return err
	})
	return on, err
}

// SetPackageSearchEnabled turns server-side package lookups on or off. It
// needs settings.manage on the whole platform, and is audited.
func (s *Service) SetPackageSearchEnabled(ctx context.Context, c access.Caller, on bool) error {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var by any
		if c.Actor.ID != [16]byte{} {
			by = c.Actor.ID
		}
		if _, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_by) VALUES ($1, to_jsonb($2::boolean), $3)
			ON CONFLICT (key) DO UPDATE SET value = excluded.value, updated_at = now(), updated_by = excluded.updated_by`,
			PackageSearchSetting, on, by); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "settings.package_search_update",
			TargetType: "setting", TargetID: PackageSearchSetting, Outcome: audit.Success, Details: map[string]any{"enabled": on}})
	})
}
