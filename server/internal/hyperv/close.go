package hyperv

import (
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// CloseAction is the winmod action a close goes through when the host answers.
const CloseAction = "hyperv.op_close"

// CloseOffline closes the record of an operation whose host cannot be reached, or was rebuilt (decided in review: the
// host cannot take op_close, and a person must not be stuck behind a hold that nothing can end). It is the same act as
// op_close, with the same permission, typed confirmation and step-up (the caller's), and it touches nothing on the host:
// at the host's next contact the server sends the op_close housekeeping for the entry by itself.
//
// confirm is the action's confirmation, "hyperv.op_close:<VM name>", where the VM name is the record's (its kind when it
// has none). epoch is the record's, as the person saw it.
func (s *Service) CloseOffline(ctx context.Context, c access.Caller, id uuid.UUID, confirm string, epoch int, stepUp func() error) (*Record, error) {
	var out *Record
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		r, err := loadForUpdate(ctx, tx, id)
		if err != nil {
			return err
		}
		if r == nil || !c.Can(rbac.PermHyperVView, rbac.Site(r.OrganizationID, r.SiteID)) {
			return apperr.NotFound()
		}
		if err := c.Require(rbac.PermHyperVDestroy, rbac.Site(r.OrganizationID, r.SiteID)); err != nil {
			return err
		}
		subject := r.Kind
		if r.VMName != nil && *r.VMName != "" {
			subject = *r.VMName
		}
		want := CloseAction + ":" + subject
		if !strings.EqualFold(strings.TrimSpace(confirm), want) {
			return apperr.Invalid("confirm", "Confirm the action by sending exactly: "+want)
		}
		if !r.Open || r.State == StateRecorded {
			return apperr.Conflict("not_closable", "This operation is not open, or was never sent.")
		}
		if r.Epoch != epoch {
			return apperr.Conflict("stale_request", "This operation changed since you looked at it. Read it again before you act.")
		}
		var online bool
		if err := tx.QueryRow(ctx, `SELECT coalesce(agent_last_seen_at > $2::timestamptz, false) FROM devices WHERE id = $1`, r.DeviceID, s.now().Add(-OnlineWithin)).Scan(&online); err != nil {
			return err
		}
		if online {
			return apperr.Conflict("host_online", "The host is answering. Close the operation the normal way, so that the host's own entry is marked.")
		}
		if stepUp == nil {
			return apperr.Conflict("step_up_required", "This action needs step-up authentication.")
		}
		if err := stepUp(); err != nil {
			return err
		}
		if err := s.settle(ctx, tx, r, StateAbandoned, "close", map[string]any{"host": "not reached", "epoch": epoch}); err != nil {
			return err
		}
		// The host's own entry is marked at its next contact (opwatch.sendHousekeepingCloses).
		if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET close_pending = true WHERE id = $1`, id); err != nil {
			return err
		}
		if err := s.auditOp(ctx, tx, c.Actor, "hyperv.operation_close", r, map[string]any{"host": "offline", "housekeepingPending": true}); err != nil {
			return err
		}
		out, err = scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1`, id))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return out, err
}
