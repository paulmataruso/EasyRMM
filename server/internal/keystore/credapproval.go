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
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Second-person approval of a credential export (ADR-0081, offboarding:
// "behind step-up, audit and approval"). It applies where the organization has
// the two-person rule on, the one that governs recovery-key reads; the people
// who approve are those who approve those reads. A request is good for a day
// to be decided; an approval is good for an hour, once, for the person who
// asked.
const (
	ActionExportRequest = "credential.export_request"
	ActionExportApprove = "credential.export_approve"
	ActionExportDeny    = "credential.export_deny"

	exportRequestTTL  = 24 * time.Hour
	exportApprovalTTL = time.Hour
)

// ExportRequest is a request to export an organization's credentials.
type ExportRequest struct {
	ID        uuid.UUID  `json:"id"`
	Requester string     `json:"requester"`
	Reason    string     `json:"reason"`
	State     string     `json:"state"`
	Approver  string     `json:"approver,omitempty"`
	CreatedAt time.Time  `json:"createdAt"`
	ExpiresAt time.Time  `json:"expiresAt"`
	DecidedAt *time.Time `json:"decidedAt,omitempty"`
	// Mine: the caller asked. CanDecide: the caller may approve or deny it.
	Mine      bool `json:"mine"`
	CanDecide bool `json:"canDecide"`
	// Usable: approved, not yet used, within its hour, and the caller's.
	Usable bool `json:"usable"`
}

// ExportNeedsApproval says whether an export of the organization's
// credentials needs a second person's approval.
func (s *Service) ExportNeedsApproval(ctx context.Context, c access.Caller, org uuid.UUID) (bool, error) {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return false, err
	}
	return s.twoPerson(ctx, org)
}

// RequestCredentialExport asks for a second person's approval to export.
func (s *Service) RequestCredentialExport(ctx context.Context, c access.Caller, org uuid.UUID, reason string) (*ExportRequest, error) {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	if c.IsSystem() || c.Principal == nil || s.stepUp == nil {
		return nil, apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, err
	}
	reason = docs.CleanLine(reason)
	if reason == "" || len([]rune(reason)) > CredReasonMax {
		return nil, apperr.Invalid("reason", "Say why you need the export, in at most 200 characters.")
	}
	on, err := s.twoPerson(ctx, org)
	if err != nil {
		return nil, err
	}
	if !on {
		return nil, apperr.Conflict("approval_not_needed", "This organization's exports need no approval.")
	}
	id := uuid.New()
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO credential_export_requests (id, organization_id, requested_by, requested_label, reason, expires_at)
			VALUES ($1, $2, $3, $4, $5, $6)`, id, org, c.Principal.UserID, c.Actor.Label, reason, s.now().Add(exportRequestTTL)); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionExportRequest, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"request": id.String(), "reason": reason}})
	})
	if err != nil {
		return nil, err
	}
	s.notifyAdmins(context.WithoutCancel(ctx), org, "A credential export needs approval", c.Actor.Label+" asked to export the credentials of an organization. Open its Credentials tab to approve or deny.")
	return s.loadExportRequest(ctx, c, id)
}

func (s *Service) loadExportRequest(ctx context.Context, c access.Caller, id uuid.UUID) (*ExportRequest, error) {
	rs, org, err := s.exportRequests(ctx, c, `r.id = $1`, id)
	if err != nil {
		return nil, err
	}
	if len(rs) == 0 {
		return nil, apperr.NotFound()
	}
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	return &rs[0], nil
}

func (s *Service) exportRequests(ctx context.Context, c access.Caller, where string, arg any) ([]ExportRequest, uuid.UUID, error) {
	var out []ExportRequest
	var org uuid.UUID
	now := s.now()
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT r.id, r.organization_id, r.requested_by, r.requested_label, r.reason, r.state, r.decided_label, r.created_at, r.expires_at, r.decided_at
			FROM credential_export_requests r WHERE `+where+` ORDER BY r.created_at DESC LIMIT 50`, arg)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var x ExportRequest
			var by uuid.UUID
			if err := rows.Scan(&x.ID, &org, &by, &x.Requester, &x.Reason, &x.State, &x.Approver, &x.CreatedAt, &x.ExpiresAt, &x.DecidedAt); err != nil {
				return err
			}
			if c.Principal != nil {
				x.Mine = by == c.Principal.UserID
				x.CanDecide = !x.Mine && x.State == "pending" && x.ExpiresAt.After(now) && c.Can(rbac.PermRecoveryKeyApprove, rbac.Org(org))
				x.Usable = x.Mine && x.State == "approved" && x.DecidedAt != nil && now.Sub(*x.DecidedAt) < exportApprovalTTL
			}
			if x.State == "pending" && !x.ExpiresAt.After(now) {
				x.State = "expired"
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	return out, org, err
}

// CredentialExportRequests lists an organization's recent requests.
func (s *Service) CredentialExportRequests(ctx context.Context, c access.Caller, org uuid.UUID) ([]ExportRequest, error) {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	rs, _, err := s.exportRequests(ctx, c, `r.organization_id = $1`, org)
	if rs == nil {
		rs = []ExportRequest{}
	}
	return rs, err
}

// DecideCredentialExport approves or denies a request. Someone else than the
// requester decides, with a step-up, and only a person who may approve the
// organization's recovery-key reads.
func (s *Service) DecideCredentialExport(ctx context.Context, c access.Caller, id uuid.UUID, approve bool) (*ExportRequest, error) {
	if c.IsSystem() || c.Principal == nil || s.stepUp == nil {
		return nil, apperr.Forbidden()
	}
	var org, by uuid.UUID
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, requested_by FROM credential_export_requests WHERE id = $1`, id).Scan(&org, &by)
	}); errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	} else if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermRecoveryKeyApprove, rbac.Org(org)) {
		return nil, apperr.Forbidden()
	}
	if by == c.Principal.UserID {
		return nil, apperr.Conflict("own_request", "A second person has to decide your request, not you.")
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, err
	}
	state, action := "denied", ActionExportDeny
	if approve {
		state, action = "approved", ActionExportApprove
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE credential_export_requests SET state = $2, decided_by = $3, decided_label = $4, decided_at = now()
			WHERE id = $1 AND state = 'pending' AND expires_at > $5 AND requested_by <> $3`, id, state, c.Principal.UserID, c.Actor.Label, s.now())
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return apperr.Conflict("request_closed", "That request was already decided or has expired.")
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"request": id.String()}})
	})
	if err != nil {
		return nil, err
	}
	return s.loadExportRequest(ctx, c, id)
}

// useExportApproval spends an approval in the export's own transaction: it
// must be the caller's, approved within the hour and not used.
func (s *Service) useExportApproval(ctx context.Context, tx pgx.Tx, c access.Caller, org, request uuid.UUID) error {
	tag, err := tx.Exec(ctx, `UPDATE credential_export_requests SET state = 'used'
		WHERE id = $1 AND organization_id = $2 AND requested_by = $3 AND state = 'approved' AND decided_at > $4`,
		request, org, c.Principal.UserID, s.now().Add(-exportApprovalTTL))
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return apperr.Conflict("approval_required", "A second administrator has to approve this export first, and an approval is good for an hour and one export.")
	}
	return nil
}
