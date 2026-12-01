package agents

import (
	"context"
	"errors"
	"fmt"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Ways of settling a removed device that may have left MeshAgent behind
// (ADR-0071). A person asserts one of the first two; the server records the
// third itself.
const (
	// SettledRemoved: the operator says the remote access was removed from the computer.
	SettledRemoved = "removed"
	// SettledDismissed: the operator accepts the warning without having removed it.
	SettledDismissed = "dismissed"
	// SettledEnrolledAgain: a device was enrolled with the same MeshAgent node, so the
	// remote access is a managed device's again, not a removed device's.
	SettledEnrolledAgain = "enrolled_again"
)

// SettleLeftBehind records that the caller settled the listed removed devices
// by how (SettledRemoved or SettledDismissed), who and when, and audits each.
// A device the caller may not remove devices from, or that is not listed, is
// not found and nothing is settled; one already settled is left as it is.
func (s *Service) SettleLeftBehind(ctx context.Context, c access.Caller, ids []uuid.UUID, how string) error {
	if how != SettledRemoved && how != SettledDismissed {
		return apperr.Invalid("how", "Say whether the remote access was removed or the warning dismissed.")
	}
	if len(ids) == 0 || len(ids) > LeftBehindMaxList {
		return apperr.Invalid("deviceIds", fmt.Sprintf("Name between 1 and %d devices.", LeftBehindMaxList))
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		for _, id := range ids {
			var (
				name      string
				org, site uuid.UUID
				done      bool
			)
			err := tx.QueryRow(ctx, `SELECT name, organization_id, site_id, mesh_settled_at IS NOT NULL OR cleaned_at IS NOT NULL
				FROM retired_devices WHERE device_id = $1 AND mesh_may_remain AND expires_at > now() FOR UPDATE`, id).Scan(&name, &org, &site, &done)
			if errors.Is(err, pgx.ErrNoRows) || (err == nil && !c.Can(rbac.PermDeviceRetire, rbac.Site(org, site))) {
				return apperr.NotFound()
			}
			if err != nil {
				return err
			}
			if done {
				continue
			}
			if _, err := tx.Exec(ctx, `UPDATE retired_devices SET mesh_settled_at = $2, mesh_settled_how = $3, mesh_settled_by = $4, mesh_settled_label = $5
				WHERE device_id = $1`, id, s.now(), how, c.Actor.ID, c.Actor.Label); err != nil {
				return err
			}
			if err := s.audit.Write(ctx, tx, audit.Event{
				Actor: c.Actor, Action: "device.left_behind_settled", Outcome: audit.Success,
				OrganizationID: org, SiteID: site, DeviceID: id, TargetType: "device", TargetID: id.String(),
				Details: map[string]any{"device": name, "how": how},
			}); err != nil {
				return err
			}
		}
		return nil
	})
}

// settleEnrolledAgain settles the listed devices of the site whose MeshAgent
// node a device holds again: the computer was enrolled anew, so its remote
// access is a managed device's and the warning about a removed device has
// nothing left to say (keepNode). That is all the server can know. A node that
// MeshCentral no longer has proves nothing about the computer, because EasyRMM
// removes the node of a removed Windows device itself, without uninstalling
// the agent (ADR-0071).
func (s *Service) settleEnrolledAgain(ctx context.Context, tx pgx.Tx, node string, site uuid.UUID) error {
	rows, err := tx.Query(ctx, `UPDATE retired_devices SET mesh_settled_at = $3, mesh_settled_how = $4
		WHERE mesh_node_id = $1 AND site_id = $2 AND mesh_may_remain AND cleaned_at IS NULL AND mesh_settled_at IS NULL
		RETURNING device_id, name, organization_id`, node, site, s.now(), SettledEnrolledAgain)
	if err != nil {
		return err
	}
	type settled struct {
		id, org uuid.UUID
		name    string
	}
	var all []settled
	for rows.Next() {
		var g settled
		if err := rows.Scan(&g.id, &g.name, &g.org); err != nil {
			rows.Close()
			return err
		}
		all = append(all, g)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	for _, g := range all {
		if err := s.audit.Write(ctx, tx, audit.Event{
			Actor: audit.SystemActor("removal"), Action: "device.left_behind_settled", Outcome: audit.Success,
			OrganizationID: g.org, SiteID: site, DeviceID: g.id, TargetType: "device", TargetID: g.id.String(),
			Details: map[string]any{"device": g.name, "how": SettledEnrolledAgain},
		}); err != nil {
			return err
		}
	}
	return nil
}
