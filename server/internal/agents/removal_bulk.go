package agents

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
)

// MaxBulkRemoval is the most devices one bulk removal takes.
const MaxBulkRemoval = 200

// BulkRemovalResult is what a bulk removal did to one device.
type BulkRemovalResult struct {
	ID   uuid.UUID `json:"id"`
	Name string    `json:"name,omitempty"`
	OK   bool      `json:"ok"`
	// Status is RemovalAsked or RemovalDone when OK.
	Status  string `json:"status,omitempty"`
	Code    string `json:"code,omitempty"`
	Message string `json:"message,omitempty"`
}

// BulkRemovalOutcome is what a bulk removal did.
type BulkRemovalOutcome struct {
	// Asked devices were told to uninstall their agents and are deleted
	// when each confirms; Removed devices are gone; Failed were left as
	// they were.
	Asked   int                 `json:"asked"`
	Removed int                 `json:"removed"`
	Failed  int                 `json:"failed"`
	Results []BulkRemovalResult `json:"results"`
}

// BulkRemoval removes several devices, each as RequestRemoval (or, with
// force, ForceRemove) would: every device is checked for the caller's
// scope and right to retire it on its own, so one that may not be removed is
// listed with the reason and the others still are. One audit record names the
// request and its counts, beside each device's own (ADR-0050).
func (s *Service) BulkRemoval(ctx context.Context, c access.Caller, ids []uuid.UUID, force bool) (*BulkRemovalOutcome, error) {
	seen := make(map[uuid.UUID]bool, len(ids))
	var list []uuid.UUID
	for _, id := range ids {
		if !seen[id] {
			seen[id] = true
			list = append(list, id)
		}
	}
	switch {
	case len(list) == 0:
		return nil, apperr.Invalid("deviceIds", "Choose at least one device.")
	case len(list) > MaxBulkRemoval:
		return nil, apperr.Invalid("deviceIds", "Remove at most 200 devices at once.")
	}
	out := &BulkRemovalOutcome{Results: make([]BulkRemovalResult, 0, len(list))}
	for _, id := range list {
		res := BulkRemovalResult{ID: id}
		d, err := s.retirable(ctx, c, id)
		if err == nil {
			res.Name = d.Name
			if force {
				if err = s.ForceRemove(ctx, c, id); err == nil {
					res.Status = RemovalDone
				}
			} else {
				res.Status, err = s.RequestRemoval(ctx, c, id)
			}
		}
		switch {
		case err == nil:
			res.OK = true
			if res.Status == RemovalAsked {
				out.Asked++
			} else {
				out.Removed++
			}
		default:
			ae, ok := apperr.As(err)
			if !ok {
				// Not a user-facing outcome: the whole request fails, the
				// devices done so far stay done and are audited.
				_ = s.auditBulk(ctx, c, force, len(list), out)
				return nil, err
			}
			res.Code, res.Message = ae.Code, ae.Message
			out.Failed++
		}
		out.Results = append(out.Results, res)
	}
	return out, s.auditBulk(ctx, c, force, len(list), out)
}

func (s *Service) auditBulk(ctx context.Context, c access.Caller, force bool, chosen int, out *BulkRemovalOutcome) error {
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: "device.bulk_removal", Outcome: audit.Success, TargetType: "device",
			Details: map[string]any{"chosen": chosen, "forced": force, "asked": out.Asked, "removed": out.Removed, "failed": out.Failed},
		})
	})
}
