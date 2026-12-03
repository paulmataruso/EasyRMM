package sso

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// SAML at each console name (ADR-0061, decided in review: the ADR named
// OpenID Connect only). An identity provider takes an assertion consumer URL
// only when an administrator registered it there, so a SAML sign-in starts at a
// name only once a sign-in completed there, as for OpenID Connect.

// SAMLNameStatus is one SAML provider's state at one console name.
type SAMLNameStatus struct {
	Origin string `json:"origin"`
	// EntityID and ACSURL are exactly what to register at the provider.
	EntityID    string     `json:"entityId"`
	ACSURL      string     `json:"acsUrl"`
	Confirmed   bool       `json:"confirmed"`
	ConfirmedAt *time.Time `json:"confirmedAt,omitempty"`
}

func (s *Service) confirmSAML(ctx context.Context, provider uuid.UUID, origin, via string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO saml_confirmed_names (provider_id, origin, via) VALUES ($1, $2, $3)
			ON CONFLICT (provider_id, origin) DO UPDATE SET confirmed_at = now(), via = excluded.via`, provider, origin, via)
		return err
	})
}

// SAMLAllowed says whether a sign-in through the SAML provider may start at
// origin: the name is confirmed for it, or the provider has none confirmed and
// origin is the primary.
func (s *Service) SAMLAllowed(ctx context.Context, provider uuid.UUID, origin string) (bool, error) {
	var any, here bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) > 0, coalesce(bool_or(origin = $2), false)
			FROM saml_confirmed_names WHERE provider_id = $1`, provider, origin).Scan(&any, &here)
	})
	if err != nil {
		return false, err
	}
	return here || (!any && origin == s.Primary()), nil
}

// SAMLStartAt is the console origin a sign-in through the SAML provider should
// start at when the browser is at origin: origin itself when allowed, otherwise
// the primary, otherwise any confirmed name.
func (s *Service) SAMLStartAt(ctx context.Context, provider uuid.UUID, origin string) (string, error) {
	if ok, err := s.SAMLAllowed(ctx, provider, origin); err != nil || ok {
		return origin, err
	}
	primary := s.Primary()
	if ok, err := s.SAMLAllowed(ctx, provider, primary); err != nil || ok {
		return primary, err
	}
	var any string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT origin FROM saml_confirmed_names WHERE provider_id = $1 ORDER BY confirmed_at DESC LIMIT 1`, provider).Scan(&any)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return primary, nil
	}
	return any, err
}

// SAMLNames lists each SAML provider's state at each of the console origins.
func (s *Service) SAMLNames(ctx context.Context, origins []string) (map[uuid.UUID][]SAMLNameStatus, error) {
	out := map[uuid.UUID][]SAMLNameStatus{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT p.id, c.origin, c.confirmed_at FROM saml_providers p
			LEFT JOIN saml_confirmed_names c ON c.provider_id = p.id`)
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
				st := SAMLNameStatus{Origin: o, EntityID: samlURLAt(o, SAMLMetadataPath), ACSURL: samlURLAt(o, SAMLACSPath)}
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
