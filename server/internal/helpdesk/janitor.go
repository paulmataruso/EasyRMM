package helpdesk

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
)

// Run tidies until ctx ends: unanswered questions, screenshots past their
// days, old closed requests.
func (s *Service) Run(ctx context.Context) {
	t := time.NewTicker(30 * time.Second)
	defer t.Stop()
	for {
		if err := s.Tidy(ctx); err != nil && ctx.Err() == nil {
			s.log.Error("helpdesk: tidying failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

type tidied struct {
	Request, Org, Site, Device uuid.UUID
}

// Tidy is one pass of Run. It does nothing for an organization outside the
// development scope.
func (s *Service) Tidy(ctx context.Context) error {
	now := s.now()
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		// Questions nobody answered.
		rows, err := tx.Query(ctx, `SELECT DISTINCT r.id, r.organization_id, r.site_id, r.device_id FROM help_connects c
			JOIN help_requests r ON r.id = c.request_id WHERE c.answer IS NULL AND c.expires_at <= $1`, now)
		if err != nil {
			return err
		}
		silent, err := pgx.CollectRows(rows, pgx.RowToStructByPos[tidied])
		if err != nil {
			return err
		}
		for _, x := range silent {
			if !devscope.Allowed(x.Org) {
				continue
			}
			if _, err := tx.Exec(ctx, `UPDATE help_connects SET answer = 'timeout', answered_at = $2 WHERE request_id = $1 AND answer IS NULL AND expires_at <= $2`,
				x.Request, now); err != nil {
				return err
			}
			if err := s.record(ctx, tx, x, ActionConnectTimeout, "connect_timeout"); err != nil {
				return err
			}
		}
		// Screenshots past the organization's days.
		rows, err = tx.Query(ctx, `SELECT DISTINCT r.id, r.organization_id, r.site_id, r.device_id FROM help_screenshots p
			JOIN help_requests r ON r.id = p.request_id LEFT JOIN help_settings h ON h.organization_id = r.organization_id
			WHERE p.created_at < $1::timestamptz - make_interval(days => coalesce(h.screenshot_days, $2))`, now, DefaultScreenshotDays)
		if err != nil {
			return err
		}
		old, err := pgx.CollectRows(rows, pgx.RowToStructByPos[tidied])
		if err != nil {
			return err
		}
		for _, x := range old {
			if !devscope.Allowed(x.Org) {
				continue
			}
			if _, err := tx.Exec(ctx, `DELETE FROM help_screenshots WHERE request_id = $1`, x.Request); err != nil {
				return err
			}
			if err := s.record(ctx, tx, x, ActionScreenshotExpire, "screenshot_expired"); err != nil {
				return err
			}
		}
		// Closed requests after a year, and the notices of requests that are
		// gone (with their device or with this).
		rows, err = tx.Query(ctx, `SELECT DISTINCT organization_id FROM help_requests WHERE state = 'closed' AND closed_at < $1`, now.Add(-ClosedKept))
		if err != nil {
			return err
		}
		orgs, err := pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
		if err != nil {
			return err
		}
		for _, org := range orgs {
			if !devscope.Allowed(org) {
				continue
			}
			if _, err := tx.Exec(ctx, `DELETE FROM help_requests WHERE organization_id = $1 AND state = 'closed' AND closed_at < $2`, org, now.Add(-ClosedKept)); err != nil {
				return err
			}
		}
		_, err = tx.Exec(ctx, `UPDATE notices n SET resolved_at = now() WHERE n.kind = $1 AND n.resolved_at IS NULL
			AND NOT EXISTS (SELECT 1 FROM help_requests r WHERE r.id::text = n.subject)`, NoticeKind)
		return err
	})
}

func (s *Service) record(ctx context.Context, tx pgx.Tx, x tidied, action, event string) error {
	if _, err := tx.Exec(ctx, `UPDATE help_requests SET updated_at = clock_timestamp() WHERE id = $1`, x.Request); err != nil {
		return err
	}
	if err := addEvent(ctx, tx, x.Request, x.Org, x.Site, nil, "", event, ""); err != nil {
		return err
	}
	return s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("helpdesk"), Action: action, Outcome: audit.Success,
		OrganizationID: x.Org, SiteID: x.Site, DeviceID: x.Device, TargetType: "help_request", TargetID: x.Request.String()})
}
