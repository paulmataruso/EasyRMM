package relay

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The platform settings' keys (the settings table).
const (
	SettingIdleMinutes = "hyperv.relay.idle_minutes"
	SettingMaxHours    = "hyperv.relay.max_hours"
	SettingBridgeRange = "hyperv.relay.bridge_range"
	// SettingRdgwEnabled is the platform switch of the Remote Desktop app path (ADR-0107); on by default.
	SettingRdgwEnabled = "rdgw.enabled"
)

// DefaultBridgeRange is the range of ports the one-shot listener picks from on the guacd bridge network's gateway address.
const DefaultBridgeRange = "45000-45999"

// Audit actions of the settings.
const (
	AuditSettingsChanged  = "hyperv.relay_settings_changed"
	AuditClipboardChanged = "hyperv.guest_rdp_clipboard_changed"
)

// Settings are the platform's choices for sessions.
type Settings struct {
	IdleMinutes int    `json:"idleMinutes"`
	MaxHours    int    `json:"maxHours"`
	BridgeRange string `json:"bridgeRange"`
}

// portRange parses "lo-hi".
func portRange(s string) (lo, hi int, err error) {
	a, b, ok := strings.Cut(s, "-")
	if !ok {
		return 0, 0, errors.New("a range is two ports with a dash")
	}
	if lo, err = strconv.Atoi(a); err != nil {
		return 0, 0, err
	}
	if hi, err = strconv.Atoi(b); err != nil {
		return 0, 0, err
	}
	if lo < 1024 || hi > 65535 || hi < lo || hi-lo < 15 {
		return 0, 0, errors.New("use ports from 1024 to 65535 and at least 16 of them")
	}
	return lo, hi, nil
}

func (s *Service) readSetting(ctx context.Context, tx pgx.Tx, key string, into any) (bool, error) {
	var raw []byte
	err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, key).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return json.Unmarshal(raw, into) == nil, nil
}

// Settings returns the platform's settings with the defaults where none is set or a stored one is out of range.
func (s *Service) Settings(ctx context.Context) (Settings, error) {
	out := Settings{IdleMinutes: hvaccess.LimitIdleMinutesDefault, MaxHours: hvaccess.LimitMaxHoursDefault, BridgeRange: DefaultBridgeRange}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var n int
		if ok, err := s.readSetting(ctx, tx, SettingIdleMinutes, &n); err != nil {
			return err
		} else if ok && n >= hvaccess.LimitIdleMinutesMin && n <= hvaccess.LimitIdleMinutesMax {
			out.IdleMinutes = n
		}
		if ok, err := s.readSetting(ctx, tx, SettingMaxHours, &n); err != nil {
			return err
		} else if ok && n >= hvaccess.LimitMaxHoursMin && n <= hvaccess.LimitMaxHoursMax {
			out.MaxHours = n
		}
		var r string
		if ok, err := s.readSetting(ctx, tx, SettingBridgeRange, &r); err != nil {
			return err
		} else if _, _, perr := portRange(r); ok && perr == nil {
			out.BridgeRange = r
		}
		return nil
	})
	return out, err
}

// SetSettings changes the platform's settings. It needs settings.manage platform-wide, and the caller has passed step-up.
func (s *Service) SetSettings(ctx context.Context, c access.Caller, in Settings) (Settings, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return Settings{}, err
	}
	f := apperr.Fields{}
	f.Check(in.IdleMinutes >= hvaccess.LimitIdleMinutesMin && in.IdleMinutes <= hvaccess.LimitIdleMinutesMax, "idleMinutes",
		fmt.Sprintf("Use %d to %d minutes.", hvaccess.LimitIdleMinutesMin, hvaccess.LimitIdleMinutesMax))
	f.Check(in.MaxHours >= hvaccess.LimitMaxHoursMin && in.MaxHours <= hvaccess.LimitMaxHoursMax, "maxHours",
		fmt.Sprintf("Use %d to %d hours.", hvaccess.LimitMaxHoursMin, hvaccess.LimitMaxHoursMax))
	_, _, rerr := portRange(in.BridgeRange)
	f.Check(rerr == nil, "bridgeRange", "Use two ports with a dash, from 1024 to 65535, at least 16 of them.")
	if err := f.Err(); err != nil {
		return Settings{}, err
	}
	var by *uuid.UUID
	if c.Principal != nil {
		by = &c.Principal.UserID
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		for k, v := range map[string]any{SettingIdleMinutes: in.IdleMinutes, SettingMaxHours: in.MaxHours, SettingBridgeRange: in.BridgeRange} {
			raw, _ := json.Marshal(v)
			if _, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_at, updated_by) VALUES ($1, $2, now(), $3)
				ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now(), updated_by = EXCLUDED.updated_by`, k, raw, by); err != nil {
				return err
			}
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: AuditSettingsChanged, TargetType: "settings", TargetID: "hyperv.relay",
			Outcome: audit.Success, Details: map[string]any{"idleMinutes": in.IdleMinutes, "maxHours": in.MaxHours, "bridgeRange": in.BridgeRange}})
	})
	return in, err
}

// GuestClipboard says whether the organization lets a guest RDP session use the clipboard. The default is off; the
// console never has one.
func (s *Service) GuestClipboard(ctx context.Context, org uuid.UUID) (bool, error) {
	on := false
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT guest_rdp_clipboard FROM hyperv_org_settings WHERE organization_id = $1`, org).Scan(&on)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	return on, err
}

// GuestClipboardFor is GuestClipboard for a person who may see the organization.
func (s *Service) GuestClipboardFor(ctx context.Context, c access.Caller, org uuid.UUID) (bool, error) {
	if !c.CanInOrg(rbac.PermOrgView, org) {
		return false, apperr.NotFound()
	}
	return s.GuestClipboard(ctx, org)
}

// SetGuestClipboard turns the guest RDP clipboard on or off for an organization. It needs org.manage there, and the caller
// has passed step-up.
func (s *Service) SetGuestClipboard(ctx context.Context, c access.Caller, org uuid.UUID, on bool) error {
	if !c.CanInOrg(rbac.PermOrgView, org) {
		return apperr.NotFound()
	}
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return err
	}
	var by *uuid.UUID
	if c.Principal != nil {
		by = &c.Principal.UserID
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO hyperv_org_settings (organization_id, guest_rdp_clipboard, updated_by, updated_at) VALUES ($1, $2, $3, now())
			ON CONFLICT (organization_id) DO UPDATE SET guest_rdp_clipboard = EXCLUDED.guest_rdp_clipboard, updated_by = EXCLUDED.updated_by, updated_at = now()`,
			org, on, by); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: AuditClipboardChanged, OrganizationID: org, TargetType: "organization", TargetID: org.String(),
			Outcome: audit.Success, Details: map[string]any{"guestRdpClipboard": on}})
	})
}

// timings are the settings as durations.
type timings struct {
	idle, max time.Duration
}

func (s *Service) timings(ctx context.Context) timings {
	st, err := s.Settings(ctx)
	if err != nil {
		st = Settings{IdleMinutes: hvaccess.LimitIdleMinutesDefault, MaxHours: hvaccess.LimitMaxHoursDefault, BridgeRange: DefaultBridgeRange}
	}
	return timings{idle: time.Duration(st.IdleMinutes) * time.Minute, max: time.Duration(st.MaxHours) * time.Hour}
}
