package keystore

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ActionOrgKeyDestroyed is the audit action of destroying a retired escrow key.
const ActionOrgKeyDestroyed = "keystore.org_key_destroyed"

// destroyedWrapped replaces a destroyed key's wrapped private half: the column
// must hold a "ks1." form, and this one opens nothing.
const destroyedWrapped = "ks1.destroyed"

// RetiredKey is a retired escrow key an organization still keeps, and whether
// it may be destroyed yet. No key material.
type RetiredKey struct {
	ID      uuid.UUID `json:"id"`
	Version int       `json:"version"`
	// RetiredAt is when rotation retired it; DrainedAt when the last record
	// sealed to it had moved.
	RetiredAt *time.Time `json:"retiredAt,omitempty"`
	DrainedAt *time.Time `json:"drainedAt,omitempty"`
	// Records is how many records still need the key (kept, not yet moved).
	Records int `json:"records"`
	// DestroyableAfter ends the retention: DestroyRetention after the key was
	// drained.
	DestroyableAfter *time.Time `json:"destroyableAfter,omitempty"`
	Destroyable      bool       `json:"destroyable"`
}

// retiredKeys lists the organization's retired escrow keys, oldest first.
func (s *Service) retiredKeys(ctx context.Context, org uuid.UUID) ([]RetiredKey, error) {
	out := []RetiredKey{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT k.id, k.version, k.retired_at, k.drained_at,
				(SELECT count(*) FROM recovery_key_escrows e WHERE e.org_key_id = k.id AND e.state IN ('verified', 'conflict', 'pending', 'stale'))
			FROM keystore_org_keys k
			WHERE k.organization_id = $1 AND k.purpose = 'escrow' AND k.state = 'retired' ORDER BY k.version`, org)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var r RetiredKey
			if err := rows.Scan(&r.ID, &r.Version, &r.RetiredAt, &r.DrainedAt, &r.Records); err != nil {
				return err
			}
			out = append(out, r)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	now := s.now()
	for i := range out {
		if out[i].DrainedAt != nil {
			after := out[i].DrainedAt.Add(DestroyRetention)
			out[i].DestroyableAfter = &after
			out[i].Destroyable = out[i].Records == 0 && !now.Before(after)
		}
	}
	return out, nil
}

// DestroyRetiredKey destroys a retired escrow key of an organization for good:
// its wrapped private half is overwritten, so nothing can open a record that
// was sealed to it, and a backup that holds it opens nothing either. It is
// refused unless the key is retired, every record has moved off it (it is
// drained) and DestroyRetention has passed since, so no record and no recent
// backup still needs it. It is a person's act (organization manager, with a
// step-up), audited, and refused for an organization outside the dev scope.
func (s *Service) DestroyRetiredKey(ctx context.Context, c access.Caller, org, keyID uuid.UUID) error {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return err
	}
	if c.Principal == nil || s.stepUp == nil {
		return apperr.Forbidden()
	}
	if !devscope.Allowed(org) {
		return apperr.NotFound()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var state string
		var drained *time.Time
		err := tx.QueryRow(ctx, `SELECT state, drained_at FROM keystore_org_keys
			WHERE id = $1 AND organization_id = $2 AND purpose = 'escrow' FOR UPDATE`, keyID, org).Scan(&state, &drained)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if state != "retired" {
			return apperr.Conflict("keystore_key_not_retired", "Only a retired escrow key can be destroyed; the one in use cannot.")
		}
		var records int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM recovery_key_escrows
			WHERE org_key_id = $1 AND state IN ('verified', 'conflict', 'pending', 'stale')`, keyID).Scan(&records); err != nil {
			return err
		}
		if records > 0 || drained == nil {
			return apperr.Conflict("keystore_key_in_use", "Recovery keys are still sealed to this key. They move to the new one by themselves; try again when none is left.")
		}
		if s.now().Before(drained.Add(DestroyRetention)) {
			return apperr.Conflict("keystore_key_retained", "This key is kept for 30 days after its last record moved, because a backup may still need it.")
		}
		if _, err := tx.Exec(ctx, `UPDATE recovery_key_escrows SET state = 'destroyed', updated_at = now()
			WHERE org_key_id = $1 AND state = 'superseded'`, keyID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE keystore_org_keys SET state = 'destroyed', wrapped_private = $2 WHERE id = $1`, keyID, destroyedWrapped); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: ActionOrgKeyDestroyed, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"keyId": keyID.String()},
		})
	})
}
