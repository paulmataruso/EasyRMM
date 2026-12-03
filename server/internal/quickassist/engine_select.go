package quickassist

import (
	"context"
	"encoding/json"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Setting keys of the platform's default engine for each system (ADR-0095).
const (
	SettingEngineWindows = "quickassist.engine_default_windows"
	SettingEngineLinux   = "quickassist.engine_default_linux"
)

// EngineDefaults are the engines used when neither the link nor the
// organization chooses one. They ship as MeshAgent.
type EngineDefaults struct {
	Windows string `json:"windows"`
	Linux   string `json:"linux"`
}

// EngineDefaultsPatch changes some of the defaults.
type EngineDefaultsPatch struct {
	Windows *string `json:"windows"`
	Linux   *string `json:"linux"`
}

func validEngine(id string) bool { return id == EngineMesh || id == EngineDirect }

func engineKey(platform string) string {
	switch platform {
	case "windows":
		return SettingEngineWindows
	case "linux":
		return SettingEngineLinux
	}
	return ""
}

// engineDefaultsTx reads the platform defaults; a missing or unusable value is
// MeshAgent.
func engineDefaultsTx(ctx context.Context, tx pgx.Tx) (EngineDefaults, error) {
	out := EngineDefaults{Windows: EngineMesh, Linux: EngineMesh}
	rows, err := tx.Query(ctx, `SELECT key, value FROM settings WHERE key = ANY($1)`, []string{SettingEngineWindows, SettingEngineLinux})
	if err != nil {
		return out, err
	}
	defer rows.Close()
	for rows.Next() {
		var k string
		var raw []byte
		if err := rows.Scan(&k, &raw); err != nil {
			return out, err
		}
		var v string
		if json.Unmarshal(raw, &v) != nil || !validEngine(v) {
			continue
		}
		if k == SettingEngineWindows {
			out.Windows = v
		} else {
			out.Linux = v
		}
	}
	return out, rows.Err()
}

// EngineDefaults reads the platform defaults.
func (s *Service) EngineDefaults(ctx context.Context) (EngineDefaults, error) {
	var out EngineDefaults
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		out, err = engineDefaultsTx(ctx, tx)
		return err
	})
	return out, err
}

// SetEngineDefaults changes the platform defaults. It needs the platform-wide
// settings permission and is audited. An engine the server cannot give for that
// system is refused here rather than falling back at every session.
func (s *Service) SetEngineDefaults(ctx context.Context, c access.Caller, p EngineDefaultsPatch) (EngineDefaults, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return EngineDefaults{}, err
	}
	changes := map[string]string{}
	for platform, v := range map[string]*string{"windows": p.Windows, "linux": p.Linux} {
		if v == nil {
			continue
		}
		if !validEngine(*v) {
			return EngineDefaults{}, apperr.Invalid(platform, "Use meshagent or direct.")
		}
		if ok, why := s.engineByID(*v).Available(ctx, uuid.Nil, platform); !ok {
			return EngineDefaults{}, apperr.Invalid(platform, why+".")
		}
		changes[platform] = *v
	}
	var by *uuid.UUID
	if c.Principal != nil {
		by = &c.Principal.UserID
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		for platform, v := range changes {
			raw, _ := json.Marshal(v)
			if _, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_by) VALUES ($1, $2, $3)
				ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now(), updated_by = EXCLUDED.updated_by`,
				engineKey(platform), raw, by); err != nil {
				return err
			}
		}
		if len(changes) == 0 {
			return nil
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionEngineSelect, Outcome: audit.Success,
			TargetType: "setting", TargetID: "quickassist.engine_default", Details: map[string]any{"defaults": changes}})
	})
	if err != nil {
		return EngineDefaults{}, err
	}
	return s.EngineDefaults(ctx)
}

// OrgEngine is the organization's own choice of engine: "" when it uses the
// platform default.
func (s *Service) OrgEngine(ctx context.Context, c access.Caller, org uuid.UUID) (string, error) {
	if err := c.Require(rbac.PermQAView, rbac.Org(org)); err != nil {
		return "", err
	}
	var e *string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT engine FROM quick_assist_orgs WHERE organization_id = $1`, org).Scan(&e)
	})
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return "", err
	}
	if e == nil {
		return "", nil
	}
	return *e, nil
}

// SetOrgEngine sets the organization's engine; "" returns it to the platform
// default. It needs quickassist.engine.select at the organization.
func (s *Service) SetOrgEngine(ctx context.Context, c access.Caller, org uuid.UUID, engine string) error {
	if err := c.Require(rbac.PermQAEngine, rbac.Org(org)); err != nil {
		return err
	}
	if engine != "" && !validEngine(engine) {
		return apperr.Invalid("engine", "Use meshagent, direct, or leave it empty for the default.")
	}
	var val *string
	if engine != "" {
		val = &engine
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var one int
		if err := tx.QueryRow(ctx, `SELECT 1 FROM organizations WHERE id = $1`, org).Scan(&one); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return apperr.NotFound()
			}
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO quick_assist_orgs (organization_id, engine) VALUES ($1, $2)
			ON CONFLICT (organization_id) DO UPDATE SET engine = EXCLUDED.engine`, org, val); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionEngineSelect, OrganizationID: org, Outcome: audit.Success,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"engine": engine}})
	})
}

// resolveEngine is the engine a new session uses and, when the one chosen is not
// available, the reason it is not that one. The narrowest choice wins: the
// link's, then the organization's, then the platform default for the computer's
// system. An engine that cannot serve the computer falls back to MeshAgent with
// the reason, which the session row shows.
func (s *Service) resolveEngine(ctx context.Context, tx pgx.Tx, link *string, org uuid.UUID, platform string) (engine, note string, err error) {
	choice := ""
	if link != nil {
		choice = *link
	}
	if choice == "" {
		var e *string
		if err := tx.QueryRow(ctx, `SELECT engine FROM quick_assist_orgs WHERE organization_id = $1`, org).Scan(&e); err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return "", "", err
		}
		if e != nil {
			choice = *e
		}
	}
	if choice == "" {
		d, err := engineDefaultsTx(ctx, tx)
		if err != nil {
			return "", "", err
		}
		switch platform {
		case "windows":
			choice = d.Windows
		case "linux":
			choice = d.Linux
		}
	}
	if !validEngine(choice) {
		choice = EngineMesh
	}
	if ok, why := s.engineByID(choice).Available(ctx, org, platform); !ok {
		return EngineMesh, clean(why, 200), nil
	}
	return choice, "", nil
}
