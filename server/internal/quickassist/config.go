package quickassist

import (
	"context"
	"encoding/json"
	"errors"
	"regexp"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// SettingSession holds the Quick Assist session behavior (ADR-0145) that is
// not branding: today, whether the six-digit code is issued by the technician
// (the caller types it) instead of shown by the caller (the technician types
// it). It is one JSON row in settings, like the branding and the portal.
const SettingSession = "quickassist.session"

// DefaultBanner is the Direct engine overlay bar's text when the administrator
// has set none (ADR-0145). It reproduces the text the bar showed before the
// template was configurable. The variables are resolved on the controlled
// computer, where their values live: %technician% (who is controlling),
// %user% (its signed-in user), %computer% (its hostname) and %company% (the
// brand title).
const DefaultBanner = "%technician% is controlling this computer"

// MaxBanner bounds the overlay bar's template.
const MaxBanner = 120

// Theme names the runner app's color scheme (ADR-0145); dark is the default.
const (
	ThemeDark  = "dark"
	ThemeLight = "light"
)

// accentPattern is a CSS hex color, #rgb or #rrggbb; empty means the built-in
// EasyRMM accent.
var accentPattern = regexp.MustCompile(`^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})$`)

type sessionRecord struct {
	CodeFromTech bool      `json:"codeFromTech"`
	UpdatedAt    time.Time `json:"updatedAt"`
}

func loadSessionSetting(ctx context.Context, tx pgx.Tx) (sessionRecord, error) {
	var raw []byte
	err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, SettingSession).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return sessionRecord{}, nil
	}
	if err != nil {
		return sessionRecord{}, err
	}
	var r sessionRecord
	if json.Unmarshal(raw, &r) != nil {
		return sessionRecord{}, nil //nolint:nilerr // unreadable: the default (off)
	}
	return r, nil
}

// SessionOptions is the session behavior the console shows and writes.
type SessionOptions struct {
	CodeFromTech bool `json:"codeFromTech"`
}

// SessionOptionsPatch is the change a PUT carries.
type SessionOptionsPatch struct {
	CodeFromTech bool `json:"codeFromTech"`
}

// GetSessionOptions is the session behavior the console shows. It needs the
// platform-wide settings permission.
func (s *Service) GetSessionOptions(ctx context.Context, c access.Caller) (SessionOptions, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return SessionOptions{}, err
	}
	var out SessionOptions
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadSessionSetting(ctx, tx)
		out = SessionOptions{CodeFromTech: r.CodeFromTech}
		return err
	})
	return out, err
}

// SetSessionOptions changes the session behavior as one audited change.
func (s *Service) SetSessionOptions(ctx context.Context, c access.Caller, p SessionOptionsPatch) (SessionOptions, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return SessionOptions{}, err
	}
	var by *uuid.UUID
	if c.Principal != nil {
		by = &c.Principal.UserID
	}
	var out SessionOptions
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		old, err := loadSessionSetting(ctx, tx)
		if err != nil {
			return err
		}
		next := sessionRecord{CodeFromTech: p.CodeFromTech, UpdatedAt: time.Now().UTC()}
		raw, _ := json.Marshal(next)
		if _, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_by) VALUES ($1, $2, $3)
			ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now(), updated_by = EXCLUDED.updated_by`,
			SettingSession, raw, by); err != nil {
			return err
		}
		out = SessionOptions{CodeFromTech: next.CodeFromTech}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "quickassist.session.update", Outcome: audit.Success,
			TargetType: "setting", TargetID: SettingSession, Details: map[string]any{
				"codeFromTech": map[string]bool{"old": old.CodeFromTech, "new": next.CodeFromTech},
			}})
	})
	return out, err
}

// RunnerConfig is the small, non-secret configuration the runner fetches
// before the user consents (ADR-0145): the theme and accent it paints its
// window with, the overlay bar's template, and whether the technician issues
// the code. It is served unauthenticated, like the public landing page's
// brand; a runner that cannot fetch it keeps the safe defaults (dark theme,
// the default banner, and the caller showing the code).
type RunnerConfig struct {
	Theme        string `json:"theme"`
	Accent       string `json:"accent"`
	Banner       string `json:"banner"`
	CodeFromTech bool   `json:"codeFromTech"`
}

// RunnerConfig reads the session configuration for a runner. It checks no
// permission.
func (s *Service) RunnerConfig(ctx context.Context) (RunnerConfig, error) {
	out := RunnerConfig{Theme: ThemeDark, Banner: DefaultBanner}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		b, err := loadBrand(ctx, tx)
		if err != nil {
			return err
		}
		if b.Theme == ThemeLight {
			out.Theme = ThemeLight
		}
		if b.Accent != "" {
			out.Accent = b.Accent
		}
		if b.Banner != "" {
			out.Banner = b.Banner
		}
		r, err := loadSessionSetting(ctx, tx)
		if err != nil {
			return err
		}
		out.CodeFromTech = r.CodeFromTech
		return nil
	})
	return out, err
}

// codeFromTechNow reads whether new sessions use the tech-issued code mode. It
// is the snapshot stored on a session at enrolment.
func codeFromTechNow(ctx context.Context, tx pgx.Tx) (bool, error) {
	r, err := loadSessionSetting(ctx, tx)
	return r.CodeFromTech, err
}
