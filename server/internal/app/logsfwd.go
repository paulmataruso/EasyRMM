package app

import (
	"context"
	"log/slog"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/notify"
)

// destinationNotices raises the console's alerts for a syslog destination that
// stops receiving (ADR-0060, "A failing destination"): a platform notice for
// the platform's destinations, and one in the organization for its own.
type destinationNotices struct{ n *notify.Service }

func (d destinationNotices) Raise(ctx context.Context, org *uuid.UUID, kind, subject, title, detail string) error {
	return d.n.RaiseNotice(ctx, org, kind, subject, title, detail)
}

func (d destinationNotices) Resolve(ctx context.Context, org *uuid.UUID, kind, subject string) error {
	return d.n.ResolveNotice(ctx, org, kind, subject)
}

// quotaReports turns a device or organization passing its daily limit of
// collected logs into the event logs.quota_reached (ADR-0060): an audit row
// and a notice in the organization, once a day for each organization however
// many batches are refused.
type quotaReports struct {
	db    *database.DB
	audit *audit.Logger
	n     *notify.Service
	log   *slog.Logger
}

func (q quotaReports) QuotaReached(ctx context.Context, org uuid.UUID, scope string) {
	fresh := false
	err := q.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		fresh = false
		var seen bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM audit_log WHERE action = 'logs.quota_reached' AND organization_id = $1
			AND occurred_at > now() - interval '24 hours')`, org).Scan(&seen); err != nil || seen {
			return err
		}
		fresh = true
		return q.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("log store"), Action: "logs.quota_reached", Outcome: audit.Failure,
			TargetType: "organization", TargetID: org.String(), OrganizationID: org, Details: map[string]any{"limit": scope}})
	})
	if err != nil {
		q.log.Warn("log store: recording a limit passed failed", "error", err)
		return
	}
	if !fresh {
		return
	}
	detail := "A computer passed its daily limit of collected logs. What it sent past the limit was refused and is not kept; the rest is stored."
	if scope == "organization" {
		detail = "The organization's computers together passed their daily limit of collected logs. What they sent past the limit was refused and is not kept."
	}
	if err := q.n.RaiseNotice(ctx, &org, "logs_quota_reached", org.String(), "A daily limit of collected logs was reached", detail); err != nil {
		q.log.Warn("log store: raising the limit notice failed", "error", err)
	}
}
