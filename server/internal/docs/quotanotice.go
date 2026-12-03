package docs

import (
	"context"
	"fmt"
	"log/slog"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/mailer"
)

// Notices at 80% and 100% of storage (ADR-0066, "Storage"): when an
// organization's documentation reaches 80% of its quota, and again at 100%,
// the organization's administrators and the Super Administrators are told
// through ADR-0053's sender; when the deployment's total reaches 80% and
// 100% of its limit, the Super Administrators are. Each level is told once,
// and again only after usage has fallen below it and come back. The meters
// and the message when a store is refused are in the console as before.

// Quota levels, in percent.
const (
	QuotaWarn = 80
	QuotaFull = 100
)

// Notifier is ADR-0053's sender, as far as quota notices need it.
type Notifier interface {
	Available(ctx context.Context) bool
	SendAccountMail(ctx context.Context, to string, msg mailer.Message, by mailer.AccountMail) error
}

// SetNotifier gives the service the mail sender. Without one the check
// still keeps its record and sends nothing.
func (s *Service) SetNotifier(n Notifier) { s.notifier = n }

// quotaLevel is the level of notice a usage has reached: 100, 80 or 0.
func quotaLevel(used, quota int64) int {
	switch {
	case quota <= 0 && used > 0, quota > 0 && used >= quota:
		return QuotaFull
	case quota > 0 && used*100 >= quota*QuotaWarn:
		return QuotaWarn
	}
	return 0
}

type quotaRow struct {
	org         *uuid.UUID
	name        string
	used, limit int64
}

// CheckQuotaNotices looks at every organization's usage and at the
// deployment's, sends the notices that are due and forgets the levels that
// usage has fallen below. It is run by the server's daily maintenance and,
// for one organization, after a store that may have crossed a level
// (noticeAfterWrite).
func (s *Service) CheckQuotaNotices(ctx context.Context) error {
	return s.checkNotices(ctx, nil)
}

// noticeAfterWrite checks one organization and the deployment after a
// write. A failure is logged and never fails the write.
func (s *Service) noticeAfterWrite(ctx context.Context, org uuid.UUID) {
	if err := s.checkNotices(context.WithoutCancel(ctx), &org); err != nil {
		slog.Warn("documentation: checking the storage notices failed", "error", err)
	}
}

func (s *Service) checkNotices(ctx context.Context, only *uuid.UUID) error {
	var rows []quotaRow
	sent := map[string]map[int]bool{}
	key := func(o *uuid.UUID) string {
		if o == nil {
			return "deployment"
		}
		return o.String()
	}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		q := `SELECT u.organization_id, o.name, u.used_bytes, u.quota_bytes FROM doc_storage_usage u JOIN organizations o ON o.id = u.organization_id`
		var args []any
		if only != nil {
			q += ` WHERE u.organization_id = $1`
			args = append(args, *only)
		}
		r, err := tx.Query(ctx, q, args...)
		if err != nil {
			return err
		}
		for r.Next() {
			var x quotaRow
			var id uuid.UUID
			if err := r.Scan(&id, &x.name, &x.used, &x.limit); err != nil {
				r.Close()
				return err
			}
			x.org = &id
			rows = append(rows, x)
		}
		r.Close()
		if err := r.Err(); err != nil {
			return err
		}
		var used int64
		if err := tx.QueryRow(ctx, `SELECT used_bytes FROM doc_storage_total`).Scan(&used); err != nil {
			return err
		}
		limit, err := storageLimit(ctx, tx)
		if err != nil {
			return err
		}
		rows = append(rows, quotaRow{name: "this server", used: used, limit: limit})
		n, err := tx.Query(ctx, `SELECT organization_id, level FROM doc_quota_notices`)
		if err != nil {
			return err
		}
		defer n.Close()
		for n.Next() {
			var o *uuid.UUID
			var l int
			if err := n.Scan(&o, &l); err != nil {
				return err
			}
			if sent[key(o)] == nil {
				sent[key(o)] = map[int]bool{}
			}
			sent[key(o)][l] = true
		}
		return n.Err()
	})
	if err != nil {
		return err
	}
	for _, x := range rows {
		level := quotaLevel(x.used, x.limit)
		have := sent[key(x.org)]
		// A level usage has fallen below is forgotten, so it is told again.
		for _, l := range []int{QuotaWarn, QuotaFull} {
			if have[l] && level < l {
				if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
					_, err := tx.Exec(ctx, `DELETE FROM doc_quota_notices WHERE organization_id IS NOT DISTINCT FROM $1 AND level = $2`, x.org, l)
					return err
				}); err != nil {
					return err
				}
			}
		}
		if level == 0 || have[level] {
			continue
		}
		fresh := false
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			// The row is the claim: whoever inserts it sends the notice.
			for _, l := range []int{QuotaWarn, QuotaFull} {
				if l > level {
					continue
				}
				tag, err := tx.Exec(ctx, `INSERT INTO doc_quota_notices (organization_id, level) VALUES ($1, $2) ON CONFLICT DO NOTHING`, x.org, l)
				if err != nil {
					return err
				}
				if l == level && tag.RowsAffected() == 1 {
					fresh = true
				}
			}
			return nil
		}); err != nil {
			return err
		}
		if fresh {
			s.sendQuotaNotice(ctx, x, level)
		}
	}
	return nil
}

func formatBytes(n int64) string {
	const unit = 1024
	if n < unit {
		return fmt.Sprintf("%d bytes", n)
	}
	div, exp := int64(unit), 0
	for m := n / unit; m >= unit; m /= unit {
		div *= unit
		exp++
	}
	return fmt.Sprintf("%.1f %ciB", float64(n)/float64(div), "KMGTPE"[exp])
}

// sendQuotaNotice mails the people who can act on it: the organization's
// administrators and the Super Administrators, or the latter alone for the
// deployment's limit.
func (s *Service) sendQuotaNotice(ctx context.Context, x quotaRow, level int) {
	if s.notifier == nil || !s.notifier.Available(ctx) {
		return
	}
	org := uuid.Nil
	if x.org != nil {
		org = *x.org
	}
	to, err := s.noticeRecipients(ctx, org)
	if err != nil {
		slog.Warn("documentation: listing the people to tell about storage failed", "error", err)
		return
	}
	what := "The documentation of " + x.name
	if x.org == nil {
		what = "The documentation stored on this server"
	}
	var subject, text, act string
	if level >= QuotaFull {
		subject = what + " is full"
		text = fmt.Sprintf("%s has used %s of %s. Nothing more can be stored until space is freed or the limit is raised.", what, formatBytes(x.used), formatBytes(x.limit))
	} else {
		subject = what + " is 80% full"
		text = fmt.Sprintf("%s has used %s of %s.", what, formatBytes(x.used), formatBytes(x.limit))
	}
	act = "Delete files and pages that are no longer needed, empty the trash, or ask a Super Administrator to raise the limit."
	msg, err := mailer.Letter{Subject: subject, Before: []string{text, act}}.Message()
	if err != nil {
		return
	}
	for _, r := range to {
		cctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		if err := s.notifier.SendAccountMail(cctx, r.email, msg, mailer.AccountMail{Account: r.id, Organization: org}); err != nil {
			slog.Warn("documentation: mailing a storage notice failed", "error", err)
		}
		cancel()
	}
}

type recipient struct {
	id    uuid.UUID
	email string
}

// noticeRecipients are every active Super Administrator and, for an
// organization, its active Organization Administrators.
func (s *Service) noticeRecipients(ctx context.Context, org uuid.UUID) ([]recipient, error) {
	var out []recipient
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT DISTINCT u.id, u.email FROM users u JOIN role_assignments a ON a.user_id = u.id
			WHERE u.status = 'active' AND (a.role = 'super_admin' OR (a.role = 'org_admin' AND a.organization_id = $1))`, org)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var r recipient
			if err := rows.Scan(&r.id, &r.email); err != nil {
				return err
			}
			out = append(out, r)
		}
		return rows.Err()
	})
	return out, err
}
