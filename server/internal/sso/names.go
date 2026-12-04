package sso

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Which console names each provider has accepted (ADR-0061, slice 6). A
// provider accepts a sign-in's return to a redirect URI only when an
// administrator registered it there, which EasyRMM cannot see: a sign-in that
// completed at a name is the proof.

// NameStatus is one provider's state at one console name.
type NameStatus struct {
	Origin string `json:"origin"`
	// RedirectURI is exactly what to register at the provider.
	RedirectURI string     `json:"redirectUri"`
	Confirmed   bool       `json:"confirmed"`
	ConfirmedAt *time.Time `json:"confirmedAt,omitempty"`
}

func (s *Service) confirm(ctx context.Context, provider uuid.UUID, origin, via string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO sso_confirmed_names (provider_id, origin, via) VALUES ($1, $2, $3)
			ON CONFLICT (provider_id, origin) DO UPDATE SET confirmed_at = now(), via = excluded.via`, provider, origin, via)
		return err
	})
}

// SeedConfirmed confirms, for each provider that has no confirmed name yet, the
// console name its redirect URI was registered for until now: origin. It runs
// at start, so providers set up before this existed keep working at the name
// they always did.
func (s *Service) SeedConfirmed(ctx context.Context, origin string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO sso_confirmed_names (provider_id, origin, via)
			SELECT p.id, $1, 'seed' FROM identity_providers p
			WHERE NOT EXISTS (SELECT 1 FROM sso_confirmed_names c WHERE c.provider_id = p.id)`, origin)
		if err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO saml_confirmed_names (provider_id, origin, via)
			SELECT p.id, $1, 'seed' FROM saml_providers p
			WHERE NOT EXISTS (SELECT 1 FROM saml_confirmed_names c WHERE c.provider_id = p.id)`, origin)
		return err
	})
}

// ConfirmDeployment confirms origin for the provider the deployment manages
// (Authentik), when it exists. Its redirect URIs are not registered by hand:
// authentik-setup registers one for each console name the server writes, so
// each of those names is one the provider takes.
func (s *Service) ConfirmDeployment(ctx context.Context, origin string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO sso_confirmed_names (provider_id, origin, via)
			SELECT id, $2, 'seed' FROM identity_providers WHERE id = $1
			ON CONFLICT (provider_id, origin) DO NOTHING`, DeploymentProviderID, origin)
		return err
	})
}

// Allowed says whether a sign-in through the provider may start at origin: the
// name is confirmed for it, or the provider has none confirmed and origin is
// the primary (a provider just set up is registered there).
func (s *Service) Allowed(ctx context.Context, provider uuid.UUID, origin string) (bool, error) {
	var any, here bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) > 0, coalesce(bool_or(origin = $2), false)
			FROM sso_confirmed_names WHERE provider_id = $1`, provider, origin).Scan(&any, &here)
	})
	if err != nil {
		return false, err
	}
	return here || (!any && origin == s.Primary()), nil
}

// StartAt is the console origin a sign-in through the provider should start
// at when the browser is at origin: origin itself when Allowed, otherwise the
// primary, otherwise any confirmed name.
func (s *Service) StartAt(ctx context.Context, provider uuid.UUID, origin string) (string, error) {
	if ok, err := s.Allowed(ctx, provider, origin); err != nil || ok {
		return origin, err
	}
	primary := s.Primary()
	if ok, err := s.Allowed(ctx, provider, primary); err != nil || ok {
		return primary, err
	}
	var any string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT origin FROM sso_confirmed_names WHERE provider_id = $1 ORDER BY confirmed_at DESC LIMIT 1`, provider).Scan(&any)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return primary, nil
	}
	return any, err
}

// Names lists, for each enabled and disabled OpenID Connect provider, its
// state at each of the console origins.
func (s *Service) Names(ctx context.Context, origins []string) (map[uuid.UUID][]NameStatus, error) {
	out := map[uuid.UUID][]NameStatus{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT p.id, c.origin, c.confirmed_at FROM identity_providers p
			LEFT JOIN sso_confirmed_names c ON c.provider_id = p.id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		got := map[uuid.UUID]map[string]time.Time{}
		for rows.Next() {
			var id uuid.UUID
			var origin *string
			var at *time.Time
			if err := rows.Scan(&id, &origin, &at); err != nil {
				return err
			}
			if got[id] == nil {
				got[id] = map[string]time.Time{}
			}
			if origin != nil && at != nil {
				got[id][*origin] = *at
			}
		}
		if err := rows.Err(); err != nil {
			return err
		}
		for id, confirmed := range got {
			for _, o := range origins {
				st := NameStatus{Origin: o, RedirectURI: RedirectURIAt(o)}
				if at, ok := confirmed[o]; ok {
					a := at
					st.Confirmed, st.ConfirmedAt = true, &a
				}
				out[id] = append(out[id], st)
			}
		}
		return nil
	})
	return out, err
}

// UnconfirmedAt lists the enabled providers with no confirmed sign-in at
// origin: what step 4 waits for before the old name sends browsers away.
func (s *Service) UnconfirmedAt(ctx context.Context, origin string) ([]string, error) {
	var out []string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT name FROM (
				SELECT p.name FROM identity_providers p
				WHERE p.enabled AND NOT EXISTS (SELECT 1 FROM sso_confirmed_names c WHERE c.provider_id = p.id AND c.origin = $1)
				UNION ALL
				SELECT p.name FROM saml_providers p
				WHERE p.enabled AND NOT EXISTS (SELECT 1 FROM saml_confirmed_names c WHERE c.provider_id = p.id AND c.origin = $1)
			) u ORDER BY lower(name)`, origin)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var n string
			if err := rows.Scan(&n); err != nil {
				return err
			}
			out = append(out, n)
		}
		return rows.Err()
	})
	return out, err
}
