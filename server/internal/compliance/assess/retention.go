package assess

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Retention says what the purge would remove, or removed.
type Retention struct {
	Years int `json:"years"`
	// Cutoff is the start of the kept period: records older than it may go.
	Cutoff time.Time `json:"cutoff"`
	// Results are old results of past scans. The latest result of every control on every computer stays, however old.
	Results int `json:"results"`
	// Evidence are superseded or expired files and links that are not tied to any assessment from inside the period.
	Evidence int `json:"evidence"`
	// Done is true when the records were removed, false for the preview.
	Done bool `json:"done"`
}

// RetentionPreview counts what the retention purge would remove now. It removes nothing. It needs
// compliance.approve in the organization.
func (s *Service) RetentionPreview(ctx context.Context, c access.Caller, org uuid.UUID) (*Retention, error) {
	return s.retention(ctx, c, org, false)
}

// PurgeRetention removes compliance records older than the organization's retention period (ADR-0078,
// section 11), by an administrator's action that is recorded in the audit log with its counts. Only
// superseded or expired evidence and the old results of past scans go; the latest result of each control,
// every assessment, attestation and audit row stay. The only place a record is deleted is here, and the
// database allows it only inside this transaction. It needs compliance.approve and a fresh step-up.
func (s *Service) PurgeRetention(ctx context.Context, c access.Caller, org uuid.UUID) (*Retention, error) {
	if err := need(c, rbac.PermComplianceApprove, org); err != nil {
		return nil, err
	}
	if s.stepUp == nil {
		return nil, apperr.Unavailable("stepup_unavailable", "Step-up confirmation is not available.")
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, err
	}
	return s.retention(ctx, c, org, true)
}

func (s *Service) retention(ctx context.Context, c access.Caller, org uuid.UUID, apply bool) (*Retention, error) {
	if err := need(c, rbac.PermComplianceApprove, org); err != nil {
		return nil, err
	}
	out := &Retention{Years: compliance.DefaultRetentionYears, Done: apply}
	now := s.now()
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT retention_years FROM compliance_org_settings WHERE organization_id = $1`, org).Scan(&out.Years)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		out.Cutoff = now.AddDate(-out.Years, 0, 0)
		if apply {
			// Only this transaction may delete what the triggers keep.
			if _, err := tx.Exec(ctx, `SELECT set_config('easyrmm.compliance_purge', 'on', true)`); err != nil {
				return err
			}
		}
		// Old results: not the latest of their computer and control, so the current result never goes.
		const older = ` FROM compliance_results_history h WHERE h.organization_id = $1 AND h.checked_at < $2
			AND EXISTS (SELECT 1 FROM compliance_results_history n WHERE n.device_id = h.device_id AND n.control_id = h.control_id
				AND (n.checked_at, n.id) > (h.checked_at, h.id))`
		if apply {
			tag, err := tx.Exec(ctx, `DELETE`+older, org, out.Cutoff)
			if err != nil {
				return err
			}
			out.Results = int(tag.RowsAffected())
		} else if err := tx.QueryRow(ctx, `SELECT count(*)`+older, org, out.Cutoff).Scan(&out.Results); err != nil {
			return err
		}
		ids, err := purgeableEvidence(ctx, tx, org, out.Cutoff, now)
		if err != nil {
			return err
		}
		out.Evidence = len(ids)
		if apply && len(ids) > 0 {
			if _, err := tx.Exec(ctx, `DELETE FROM compliance_evidence WHERE organization_id = $1 AND id = ANY ($2)`, org, ids); err != nil {
				return err
			}
		}
		if !apply {
			return nil
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "compliance.retention_purge", OrganizationID: org, TargetType: "organization", TargetID: org.String(),
			Outcome: audit.Success, Details: map[string]any{"years": out.Years, "cutoff": out.Cutoff.UTC().Format(time.RFC3339), "results": out.Results, "evidence": out.Evidence, "stepUp": true}})
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// purgeableEvidence lists the evidence that may go: collected before the cutoff, superseded or expired, and tied
// to no assessment created inside the kept period. A file that a kept one was superseded by stays too, so no
// record points at something that is gone.
func purgeableEvidence(ctx context.Context, tx pgx.Tx, org uuid.UUID, cutoff, now time.Time) ([]uuid.UUID, error) {
	rows, err := tx.Query(ctx, `SELECT e.id, e.superseded_by,
			e.collected_at < $2 AND (e.superseded_by IS NOT NULL OR (e.expires_at IS NOT NULL AND e.expires_at < $3))
			AND NOT EXISTS (SELECT 1 FROM compliance_evidence_links l JOIN compliance_assessments a ON a.id = l.assessment_id
				WHERE l.evidence_id = e.id AND a.created_at >= $2)
		FROM compliance_evidence e WHERE e.organization_id = $1`, org, cutoff, now)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	may := map[uuid.UUID]bool{}
	next := map[uuid.UUID]*uuid.UUID{}
	for rows.Next() {
		var id uuid.UUID
		var by *uuid.UUID
		var ok bool
		if err := rows.Scan(&id, &by, &ok); err != nil {
			return nil, err
		}
		may[id], next[id] = ok, by
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	// An item that stays keeps what it was superseded by.
	for changed := true; changed; {
		changed = false
		for id, by := range next {
			if !may[id] && by != nil && may[*by] {
				may[*by], changed = false, true
			}
		}
	}
	var out []uuid.UUID
	for id, ok := range may {
		if ok {
			out = append(out, id)
		}
	}
	return out, nil
}
