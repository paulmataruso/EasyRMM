package relay

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The platform settings of the Remote Desktop app gateway (the settings table).
const (
	SettingGatewayEnabled      = "rdgw.enabled"
	SettingGatewayTokenSeconds = "rdgw.token_seconds" //nolint:gosec // a settings key, not a credential
)

// Audit actions of the native settings.
const (
	AuditNativeSettingsChanged    = "rdgw.settings_changed"
	AuditNativeOrgSettingsChanged = "remote.rdp_native_settings_changed"
)

// NativeSettings are the platform's choices for the Remote Desktop app gateway.
type NativeSettings struct {
	// Enabled turns the gateway off for the whole server; it is armed only while a token is outstanding anyway.
	Enabled bool `json:"enabled"`
	// TokenSeconds is how long a downloaded file's token lasts.
	TokenSeconds int `json:"tokenSeconds"`
}

// NativeSettings returns the platform's settings with the defaults where none is set or a stored one is out of range.
func (s *Service) NativeSettings(ctx context.Context) (NativeSettings, error) {
	out := NativeSettings{Enabled: hvaccess.NativeDefaultRdgwEnabled, TokenSeconds: hvaccess.NativeLimitTokenSecondsDefault}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var on bool
		if ok, err := s.readSetting(ctx, tx, SettingGatewayEnabled, &on); err != nil {
			return err
		} else if ok {
			out.Enabled = on
		}
		var n int
		if ok, err := s.readSetting(ctx, tx, SettingGatewayTokenSeconds, &n); err != nil {
			return err
		} else if ok && n >= hvaccess.NativeLimitTokenSecondsMin && n <= hvaccess.NativeLimitTokenSecondsMax {
			out.TokenSeconds = n
		}
		return nil
	})
	return out, err
}

// SetNativeSettings changes the platform's settings. It needs settings.manage platform-wide, and the caller has passed step-up.
func (s *Service) SetNativeSettings(ctx context.Context, c access.Caller, in NativeSettings) (NativeSettings, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return NativeSettings{}, err
	}
	f := apperr.Fields{}
	f.Check(in.TokenSeconds >= hvaccess.NativeLimitTokenSecondsMin && in.TokenSeconds <= hvaccess.NativeLimitTokenSecondsMax, "tokenSeconds",
		fmt.Sprintf("Use %d to %d seconds.", hvaccess.NativeLimitTokenSecondsMin, hvaccess.NativeLimitTokenSecondsMax))
	if err := f.Err(); err != nil {
		return NativeSettings{}, err
	}
	var by *uuid.UUID
	if c.Principal != nil {
		by = &c.Principal.UserID
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		for k, v := range map[string]any{SettingGatewayEnabled: in.Enabled, SettingGatewayTokenSeconds: in.TokenSeconds} {
			raw, _ := json.Marshal(v)
			if _, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_at, updated_by) VALUES ($1, $2, now(), $3)
				ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now(), updated_by = EXCLUDED.updated_by`, k, raw, by); err != nil {
				return err
			}
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: AuditNativeSettingsChanged, TargetType: "settings", TargetID: "rdgw",
			Outcome: audit.Success, Details: map[string]any{"enabled": in.Enabled, "tokenSeconds": in.TokenSeconds}})
	})
	if err == nil {
		s.native.armed.reset()
	}
	return in, err
}

// OrgNative are an organization's three choices for the Remote Desktop app.
type OrgNative struct {
	// Enabled lets the organization's operators download a file at all.
	Enabled bool `json:"nativeEnabled"`
	// SameAddress asks that the file is opened from the address it was downloaded from.
	SameAddress bool `json:"nativeSameAddress"`
	// ConsolePassword lets a console file come with a one-time password for a temporary host account.
	ConsolePassword bool `json:"nativeConsolePassword"`
}

// OrgNative returns an organization's choices, the defaults when it has made none.
func (s *Service) OrgNative(ctx context.Context, org uuid.UUID) (OrgNative, error) {
	out := OrgNative{Enabled: hvaccess.NativeDefaultNativeEnabled, SameAddress: hvaccess.NativeDefaultNativeSameAddress, ConsolePassword: hvaccess.NativeDefaultNativeConsolePassword}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT native_enabled, native_same_address, native_console_password FROM rdp_org_settings WHERE organization_id = $1`,
			org).Scan(&out.Enabled, &out.SameAddress, &out.ConsolePassword)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	return out, err
}

// OrgNativeFor is OrgNative for a person who may see the organization.
func (s *Service) OrgNativeFor(ctx context.Context, c access.Caller, org uuid.UUID) (OrgNative, error) {
	if !c.CanInOrg(rbac.PermOrgView, org) {
		return OrgNative{}, apperr.NotFound()
	}
	return s.OrgNative(ctx, org)
}

// SetOrgNative changes an organization's choices. It needs org.manage there, and the caller has passed step-up.
func (s *Service) SetOrgNative(ctx context.Context, c access.Caller, org uuid.UUID, in OrgNative) error {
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
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO rdp_org_settings (organization_id, native_enabled, native_same_address, native_console_password, updated_by, updated_at)
			VALUES ($1, $2, $3, $4, $5, now())
			ON CONFLICT (organization_id) DO UPDATE SET native_enabled = EXCLUDED.native_enabled, native_same_address = EXCLUDED.native_same_address,
				native_console_password = EXCLUDED.native_console_password, updated_by = EXCLUDED.updated_by, updated_at = now()`,
			org, in.Enabled, in.SameAddress, in.ConsolePassword, by); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: AuditNativeOrgSettingsChanged, OrganizationID: org, TargetType: "organization", TargetID: org.String(),
			Outcome: audit.Success, Details: map[string]any{"nativeEnabled": in.Enabled, "nativeSameAddress": in.SameAddress, "nativeConsolePassword": in.ConsolePassword}})
	})
	if err == nil {
		s.native.armed.reset()
	}
	return err
}
