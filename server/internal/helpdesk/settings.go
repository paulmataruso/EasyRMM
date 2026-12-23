package helpdesk

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Settings is an organization's Get help, and how many of its computers can
// offer it.
type Settings struct {
	Enabled        bool    `json:"enabled"`
	Label          string  `json:"label"`
	IncludeServers bool    `json:"includeServers"`
	ScreenshotDays int     `json:"screenshotDays"`
	Devices        Devices `json:"devices"`
}

// Devices counts an organization's computers by whether they can offer Get
// help: unsupported is another platform, unavailable a Windows computer
// without a linked EasyPatch agent or with an EasyRMM agent too old.
type Devices struct {
	Ready       int `json:"ready"`
	Unavailable int `json:"unavailable"`
	Unsupported int `json:"unsupported"`
}

// SiteSettings is a site's override.
type SiteSettings struct {
	// Mode is inherit, on or off.
	Mode  string `json:"mode"`
	Label string `json:"label"`
	// Effective is whether the site's computers offer Get help.
	Effective bool `json:"effective"`
}

// effective is what a site's computers get.
type effective struct {
	enabled        bool
	label          string
	includeServers bool
	screenshotDays int
}

func readEffective(ctx context.Context, tx pgx.Tx, org, site uuid.UUID) (effective, error) {
	e := effective{label: DefaultLabel, screenshotDays: DefaultScreenshotDays}
	var label string
	err := tx.QueryRow(ctx, `SELECT enabled, label, include_servers, screenshot_days FROM help_settings WHERE organization_id = $1`, org).
		Scan(&e.enabled, &label, &e.includeServers, &e.screenshotDays)
	if err != nil && !noRows(err) {
		return e, err
	}
	if label != "" {
		e.label = label
	}
	var mode, siteLabel string
	err = tx.QueryRow(ctx, `SELECT mode, label FROM help_site_settings WHERE site_id = $1 AND organization_id = $2`, site, org).Scan(&mode, &siteLabel)
	if err != nil && !noRows(err) {
		return e, err
	}
	switch mode {
	case "on":
		e.enabled = true
	case "off":
		e.enabled = false
	}
	if siteLabel != "" {
		e.label = siteLabel
	}
	return e, nil
}

func cleanLabel(label string) (string, error) {
	label = clean(label, false)
	if len([]rune(label)) > MaxLabel {
		return "", apperr.Invalid("label", "Use at most 30 characters.")
	}
	return label, nil
}

// GetSettings returns an organization's settings; an organization that never
// set anything has Get help off.
func (s *Service) GetSettings(ctx context.Context, c access.Caller, org uuid.UUID) (*Settings, error) {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	out := &Settings{ScreenshotDays: DefaultScreenshotDays}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := orgExists(ctx, tx, org); err != nil {
			return err
		}
		err := tx.QueryRow(ctx, `SELECT enabled, label, include_servers, screenshot_days FROM help_settings WHERE organization_id = $1`, org).
			Scan(&out.Enabled, &out.Label, &out.IncludeServers, &out.ScreenshotDays)
		if err != nil && !noRows(err) {
			return err
		}
		return tx.QueryRow(ctx, `SELECT
				count(*) FILTER (WHERE d.platform = 'windows' AND pa.state = 'linked' AND `+hasHelp+`),
				count(*) FILTER (WHERE d.platform = 'windows' AND NOT (pa.state = 'linked' AND `+hasHelp+`)),
				count(*) FILTER (WHERE d.platform <> 'windows')
			FROM devices d `+devices.PatchingAgentJoin+`
			WHERE d.organization_id = $1 AND d.enrolled_at IS NOT NULL AND NOT d.quick_assist`, org).
			Scan(&out.Devices.Ready, &out.Devices.Unavailable, &out.Devices.Unsupported)
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// hasHelp is true when the device's EasyRMM agent said with its last job
// poll that it carries Get help (agentproto.CapHelp).
const hasHelp = `coalesce('` + agentproto.CapHelp + `' = ANY (d.agent_accepts), false)`

func orgExists(ctx context.Context, tx pgx.Tx, org uuid.UUID) error {
	var one int
	err := tx.QueryRow(ctx, `SELECT 1 FROM organizations WHERE id = $1`, org).Scan(&one)
	if noRows(err) {
		return apperr.NotFound()
	}
	return err
}

// SettingsInput is a change to an organization's settings.
type SettingsInput struct {
	Enabled        bool   `json:"enabled"`
	Label          string `json:"label"`
	IncludeServers bool   `json:"includeServers"`
	ScreenshotDays int    `json:"screenshotDays"`
}

// SetSettings replaces an organization's settings.
func (s *Service) SetSettings(ctx context.Context, c access.Caller, org uuid.UUID, in SettingsInput) (*Settings, error) {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	label, err := cleanLabel(in.Label)
	if err != nil {
		return nil, err
	}
	if in.ScreenshotDays < 1 || in.ScreenshotDays > MaxScreenshotDays {
		return nil, apperr.Invalid("screenshotDays", "Keep screenshots from 1 to 365 days.")
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := orgExists(ctx, tx, org); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO help_settings (organization_id, enabled, label, include_servers, screenshot_days, updated_by)
			VALUES ($1, $2, $3, $4, $5, $6)
			ON CONFLICT (organization_id) DO UPDATE SET enabled = $2, label = $3, include_servers = $4, screenshot_days = $5, updated_by = $6, updated_at = now()`,
			org, in.Enabled, label, in.IncludeServers, in.ScreenshotDays, userID(c)); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionSettings, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"enabled": in.Enabled, "label": label,
				"includeServers": in.IncludeServers, "screenshotDays": in.ScreenshotDays}})
	})
	if err != nil {
		return nil, err
	}
	s.pokeAll(ctx, `organization_id = $1`, org)
	return s.GetSettings(ctx, c, org)
}

// pokeAll wakes the Windows agents the change concerns. The next heartbeat
// carries it anyway, so a failure is only logged.
func (s *Service) pokeAll(ctx context.Context, where string, arg uuid.UUID) {
	if s.wake == nil {
		return
	}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id FROM devices WHERE platform = 'windows' AND enrolled_at IS NOT NULL AND `+where, arg)
		if err != nil {
			return err
		}
		ids, err := pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
		if err != nil {
			return err
		}
		for _, id := range ids {
			s.poke(id)
		}
		return nil
	})
	if err != nil {
		s.log.Warn("helpdesk: waking agents failed", "error", err)
	}
}

func siteOrg(ctx context.Context, tx pgx.Tx, site uuid.UUID) (uuid.UUID, error) {
	var org uuid.UUID
	err := tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, site).Scan(&org)
	if noRows(err) {
		return org, apperr.NotFound()
	}
	return org, err
}

// GetSiteSettings returns a site's override.
func (s *Service) GetSiteSettings(ctx context.Context, c access.Caller, site uuid.UUID) (*SiteSettings, error) {
	out := &SiteSettings{Mode: "inherit"}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		org, err := siteOrg(ctx, tx, site)
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermSiteManage, rbac.Site(org, site)) {
			return apperr.NotFound()
		}
		err = tx.QueryRow(ctx, `SELECT mode, label FROM help_site_settings WHERE site_id = $1`, site).Scan(&out.Mode, &out.Label)
		if err != nil && !noRows(err) {
			return err
		}
		e, err := readEffective(ctx, tx, org, site)
		out.Effective = e.enabled
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// SetSiteSettings replaces a site's override.
func (s *Service) SetSiteSettings(ctx context.Context, c access.Caller, site uuid.UUID, mode, label string) (*SiteSettings, error) {
	if mode != "inherit" && mode != "on" && mode != "off" {
		return nil, apperr.Invalid("mode", "Use inherit, on or off.")
	}
	label, err := cleanLabel(label)
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		org, err := siteOrg(ctx, tx, site)
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermSiteManage, rbac.Site(org, site)) {
			return apperr.NotFound()
		}
		if _, err := tx.Exec(ctx, `INSERT INTO help_site_settings (site_id, organization_id, mode, label, updated_by) VALUES ($1, $2, $3, $4, $5)
			ON CONFLICT (site_id) DO UPDATE SET mode = $3, label = $4, updated_by = $5, updated_at = now()`, site, org, mode, label, userID(c)); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionSettings, Outcome: audit.Success, OrganizationID: org, SiteID: site,
			TargetType: "site", TargetID: site.String(), Details: map[string]any{"mode": mode, "label": label}})
	})
	if err != nil {
		return nil, err
	}
	s.pokeAll(ctx, `site_id = $1`, site)
	return s.GetSiteSettings(ctx, c, site)
}
